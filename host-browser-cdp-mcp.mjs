#!/usr/bin/env node
/**
 * In-sandbox stdio MCP wrapper for official chrome-devtools-mcp -> host vanilla Chrome CDP.
 *
 * Runs inside the Docker Sandbox (Node 24+, zero external dependencies) so the
 * Windows host needs ONLY vanilla Chrome running with --remote-debugging-port
 * and --user-data-dir (no Python, uv, or Node.js on the host for browsing).
 *
 * Responsibilities:
 *  1. Starts a local 127.0.0.1:<ephemeral> TCP/HTTP/WebSocket CDP shim that
 *     forwards to host.docker.internal:<hostCdpPort>, rewriting the Host header
 *     to 127.0.0.1:<hostCdpPort> (required by Chrome CDP) and rewriting
 *     webSocketDebuggerUrl values to point back to the local shim.
 *  2. Spawns `npx -y chrome-devtools-mcp@latest --browserUrl http://127.0.0.1:<ephemeral>`
 *     over stdio.
 *  3. Intercepts MCP JSON-RPC tools/call messages to enforce configurable random
 *     per-origin (shared across tabs, falling back to pageId) click/navigation delays.
 *  4. Waits by default (with a configurable predefined timeout) for client-side JS,
 *     async resources, and streaming widgets (e.g. Google AI Overview / SPAs) to settle
 *     after navigations and page-mutating interactions before returning to the agent.
 */

import { spawn } from "node:child_process";
import crypto from "node:crypto";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import readline from "node:readline";
import { pathToFileURL } from "node:url";

const CLICK_TOOLS = new Set(["click", "click_at"]);
const NAV_TOOLS = new Set(["navigate_page", "new_page"]);
const RATE_LIMITED_TOOLS = new Set([...CLICK_TOOLS, ...NAV_TOOLS]);
const JS_SETTLE_TOOLS = new Set(["navigate_page", "new_page", "click", "click_at", "press_key", "fill_form"]);
const PAGE_LINE_RE = /^\s*(\d+):\s+(.+?)\s*$/;
const ALLOWED_CDP_HOSTS = new Set(["host.docker.internal", "127.0.0.1", "localhost", "::1"]);
const ALLOWED_HTTP_METHODS = new Set(["GET", "PUT", "POST", "HEAD"]);
const ALLOWED_WS_UPGRADE_HEADERS = new Set([
  "upgrade",
  "connection",
  "sec-websocket-key",
  "sec-websocket-version",
  "sec-websocket-extensions",
  "sec-websocket-protocol",
  "origin",
  "user-agent",
]);
const PACKAGE_SPEC_RE = /^chrome-devtools-mcp(?:@[A-Za-z0-9][A-Za-z0-9._+-]*)?$/;
const HEADER_NAME_RE = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;

function normalizedAllowedPathname(rawPath) {
  if (typeof rawPath !== "string" || !rawPath.startsWith("/")) return null;
  // deno-lint-ignore no-control-regex -- rejecting control chars in a path is the point
  if (/[\r\n\x00-\x1f\x7f\s\\]/.test(rawPath)) return null;
  const pathname = rawPath.split("?", 1)[0];
  if (path.posix.normalize(pathname) !== pathname) return null;
  return pathname;
}

export function isAllowedCdpHttpPath(rawPath) {
  const pathname = normalizedAllowedPathname(rawPath);
  return Boolean(pathname) && (pathname === "/json" || pathname.startsWith("/json/"));
}

export function isAllowedCdpWsPath(rawPath) {
  const pathname = normalizedAllowedPathname(rawPath);
  return Boolean(pathname) && pathname.startsWith("/devtools/");
}

function sanitizeHeaderValue(val) {
  const s = Array.isArray(val) ? val.join(", ") : String(val);
  // deno-lint-ignore no-control-regex -- rejecting control chars in a header is the point
  if (/[\r\n\x00]/.test(s)) return null;
  return s;
}

export function parseArgs(argv) {
  const cfg = {
    hostCdpHost: process.env.HOST_BROWSER_CDP_HOST || "host.docker.internal",
    hostCdpPort: Number(process.env.HOST_BROWSER_CDP_PORT || process.env.HOST_BROWSER_PORT || 9222),
    clickDelayMin: Number(process.env.HOST_BROWSER_CLICK_DELAY_MIN ?? 1.0),
    clickDelayMax: Number(process.env.HOST_BROWSER_CLICK_DELAY_MAX ?? 2.0),
    jsWaitTimeout: Number(process.env.HOST_BROWSER_JS_WAIT_TIMEOUT ?? 5.0),
    jsWaitQuiet: Number(process.env.HOST_BROWSER_JS_WAIT_QUIET ?? 0.8),
    packageSpec: process.env.CHROME_DEVTOOLS_MCP_PACKAGE || "chrome-devtools-mcp@latest",
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`Missing value for ${a}`);
      return argv[++i];
    };
    if (a === "--host-cdp-host") cfg.hostCdpHost = next();
    else if (a === "--host-cdp-port") cfg.hostCdpPort = Number(next());
    else if (a === "--click-delay-min") cfg.clickDelayMin = Number(next());
    else if (a === "--click-delay-max") cfg.clickDelayMax = Number(next());
    else if (a === "--js-wait-timeout") cfg.jsWaitTimeout = Number(next());
    else if (a === "--js-wait-quiet") cfg.jsWaitQuiet = Number(next());
    else if (a === "--package") cfg.packageSpec = next();
  }
  cfg.hostCdpHost = String(cfg.hostCdpHost || "").trim().toLowerCase();
  if (!ALLOWED_CDP_HOSTS.has(cfg.hostCdpHost)) {
    throw new Error(`Invalid --host-cdp-host: ${cfg.hostCdpHost} (allowed: ${[...ALLOWED_CDP_HOSTS].join(", ")})`);
  }
  cfg.packageSpec = String(cfg.packageSpec || "").trim();
  if (!PACKAGE_SPEC_RE.test(cfg.packageSpec)) {
    throw new Error(`Invalid --package: ${cfg.packageSpec}`);
  }
  if (!Number.isInteger(cfg.hostCdpPort) || cfg.hostCdpPort < 1 || cfg.hostCdpPort > 65535) {
    throw new Error(`Invalid --host-cdp-port: ${cfg.hostCdpPort}`);
  }
  if (!Number.isFinite(cfg.clickDelayMin) || cfg.clickDelayMin < 0) {
    throw new Error(`Invalid --click-delay-min: ${cfg.clickDelayMin}`);
  }
  if (!Number.isFinite(cfg.clickDelayMax) || cfg.clickDelayMax < cfg.clickDelayMin) {
    throw new Error(`Invalid --click-delay-max: ${cfg.clickDelayMax}`);
  }
  if (!Number.isFinite(cfg.jsWaitTimeout) || cfg.jsWaitTimeout < 0) {
    throw new Error(`Invalid --js-wait-timeout: ${cfg.jsWaitTimeout}`);
  }
  if (!Number.isFinite(cfg.jsWaitQuiet) || cfg.jsWaitQuiet < 0) {
    throw new Error(`Invalid --js-wait-quiet: ${cfg.jsWaitQuiet}`);
  }
  return cfg;
}

function siteKeyFromUrl(rawUrl, pageId = null) {
  const s = String(rawUrl || "").trim();
  if (s) {
    try {
      const u = new URL(s);
      if ((u.protocol === "http:" || u.protocol === "https:") && u.hostname) {
        return u.origin.toLowerCase();
      }
    } catch { /* best effort */ }
  }
  return pageId != null ? `page:${pageId}` : null;
}

function parsePageLine(line) {
  const m = PAGE_LINE_RE.exec(line);
  if (!m) return null;
  const id = Number(m[1]);
  if (!Number.isInteger(id)) return null;
  let rest = m[2];
  const selected = /(?:^|\s)\[selected\](?=\s|$)/.test(rest);
  rest = rest
    .replace(/\s*\[selected\](?=\s|$)/g, "")
    .replace(/\s+isolatedContext=\S+/g, "")
    .replace(/\s+webauthn=\S+/g, "")
    .trim();
  let url = null;
  const parenUrl = /\(([^()\s]+)\)\s*$/.exec(rest);
  if (parenUrl && /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(parenUrl[1])) {
    url = parenUrl[1];
  } else if (rest && !/\s/.test(rest)) {
    url = rest;
  } else {
    const inlineUrl = /([a-zA-Z][a-zA-Z0-9+.-]*:\/\/\S+)/.exec(rest);
    if (inlineUrl) url = inlineUrl[1];
  }
  return url ? { id, url, selected } : null;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export function shouldWaitForJsSettle(name, args, result, cfg) {
  if (!cfg || !(cfg.jsWaitTimeout > 0)) return false;
  if (!JS_SETTLE_TOOLS.has(name)) return false;
  if (!result || result.isError) return false;
  if (name === "press_key") {
    const key = String(args?.key || "").toLowerCase();
    return key.includes("enter");
  }
  if (name === "new_page" || name === "navigate_page") {
    const rawUrl = String(args?.url || "").trim().toLowerCase();
    if (rawUrl && (rawUrl === "about:blank" || rawUrl.startsWith("chrome://"))) {
      return false;
    }
  }
  return true;
}

export function buildJsSettleFunction(maxWaitMs, quietMs) {
  const safeMax = Math.max(100, Math.round(maxWaitMs));
  const safeQuiet = Math.max(50, Math.min(safeMax, Math.round(quietMs)));
  return `async () => {
  const maxWaitMs = ${safeMax};
  const quietMs = ${safeQuiet};
  const start = Date.now();
  const deadline = start + maxWaitMs;
  const isBusy = () => {
    if (document.readyState !== "complete") return true;
    const nodes = document.querySelectorAll('[aria-busy="true"], [role="progressbar"]');
    for (const el of nodes) {
      const r = el.getBoundingClientRect && el.getBoundingClientRect();
      if (r && r.width > 0 && r.height > 0) return true;
    }
    return false;
  };
  return await new Promise((resolve) => {
    let settled = false;
    let lastActivity = Date.now();
    let lastResCount =
      typeof performance !== "undefined" && typeof performance.getEntriesByType === "function"
        ? performance.getEntriesByType("resource").length
        : 0;
    let obs = null;
    let pollTimer = null;
    let hardTimer = null;
    const finish = (reason) => {
      if (settled) return;
      settled = true;
      try { if (obs) obs.disconnect(); } catch { /* best effort */ }
      if (pollTimer) clearInterval(pollTimer);
      if (hardTimer) clearTimeout(hardTimer);
      resolve({ reason, waitedMs: Date.now() - start });
    };
    const bump = () => { lastActivity = Date.now(); };
    try {
      if (typeof MutationObserver === "function" && document.documentElement) {
        obs = new MutationObserver((records) => {
          for (const rec of records) {
            if (rec.type === "characterData" || (rec.addedNodes && rec.addedNodes.length > 0)) {
              bump();
              return;
            }
          }
        });
        obs.observe(document.documentElement, { childList: true, characterData: true, subtree: true });
      }
    } catch { /* best effort */ }
    try { window.addEventListener("load", bump, { once: true }); } catch { /* best effort */ }
    hardTimer = setTimeout(() => finish("timeout"), maxWaitMs);
    pollTimer = setInterval(() => {
      const now = Date.now();
      if (now >= deadline) return finish("timeout");
      if (typeof performance !== "undefined" && typeof performance.getEntriesByType === "function") {
        const resCount = performance.getEntriesByType("resource").length;
        if (resCount !== lastResCount) {
          lastResCount = resCount;
          bump();
        }
      }
      if (isBusy()) {
        bump();
        return;
      }
      if (now - lastActivity >= quietMs) {
        finish("quiet");
      }
    }, 100);
  });
}`;
}

function isNavigationContextError(msg) {
  const errText =
    (msg?.error?.message || "") +
    " " +
    (Array.isArray(msg?.result?.content)
      ? msg.result.content.map((c) => c?.text || "").join(" ")
      : "");
  return /execution context was destroyed|cannot find context|frame was detached|navigating/i.test(errText);
}

/**
 * Raw TCP HTTP/1.1 helper to talk directly to host.docker.internal:<port>
 * without Node's HTTP_PROXY rewriting or rejecting Host: 127.0.0.1:<port>.
 */
function rawHttpForward(host, port, method, reqPath, extraHeaders = {}) {
  return new Promise((resolve, reject) => {
    const safeMethod = String(method || "GET").toUpperCase();
    if (!ALLOWED_HTTP_METHODS.has(safeMethod)) {
      reject(new Error(`Disallowed CDP HTTP method: ${safeMethod}`));
      return;
    }
    if (!isAllowedCdpHttpPath(reqPath)) {
      reject(new Error(`Disallowed CDP HTTP path: ${reqPath}`));
      return;
    }
    const sock = net.connect({ host, port });
    const headerLines = [
      `${safeMethod} ${reqPath} HTTP/1.1`,
      `Host: 127.0.0.1:${port}`,
      `Connection: close`,
    ];
    for (const [k, v] of Object.entries(extraHeaders)) {
      const lk = k.toLowerCase();
      if (lk === "host" || lk === "connection" || lk === "accept-encoding") continue;
      if (!HEADER_NAME_RE.test(k) || v === undefined) continue;
      const safeVal = sanitizeHeaderValue(v);
      if (safeVal === null) continue;
      headerLines.push(`${k}: ${safeVal}`);
    }
    const reqBuf = Buffer.from(headerLines.join("\r\n") + "\r\n\r\n", "utf8");
    let raw = Buffer.alloc(0);
    let settled = false;

    const finish = (headText, bodyBuf, alreadyDecoded = false) => {
      if (settled) return;
      settled = true;
      sock.destroy();
      const lines = headText.split("\r\n");
      const statusMatch = /^HTTP\/\d+\.\d+\s+(\d+)/.exec(lines[0] || "");
      const statusCode = statusMatch ? Number(statusMatch[1]) : 502;
      const headers = {};
      for (const line of lines.slice(1)) {
        const idx = line.indexOf(":");
        if (idx > 0) {
          headers[line.slice(0, idx).trim().toLowerCase()] = line.slice(idx + 1).trim();
        }
      }
      let body = bodyBuf;
      if (!alreadyDecoded && (headers["transfer-encoding"] || "").toLowerCase().includes("chunked")) {
        body = decodeChunked(body).body;
        delete headers["transfer-encoding"];
      }
      resolve({ statusCode, headers, body });
    };

    const tryComplete = (eof) => {
      const sep = raw.indexOf("\r\n\r\n");
      if (sep === -1) {
        if (eof && !settled) {
          settled = true;
          sock.destroy();
          reject(new Error("Invalid HTTP response from host Chrome CDP"));
        }
        return;
      }
      const headText = raw.subarray(0, sep).toString("utf8");
      const bodyBuf = raw.subarray(sep + 4);
      const clMatch = /^content-length:\s*(\d+)/im.exec(headText);
      if (clMatch) {
        const expected = Number(clMatch[1]);
        if (bodyBuf.length >= expected) {
          finish(headText, bodyBuf.subarray(0, expected));
          return;
        }
      } else if (/^transfer-encoding:\s*.*chunked/im.test(headText)) {
        const chunked = decodeChunked(bodyBuf);
        if (chunked.complete) {
          finish(headText, chunked.body, true);
          return;
        }
        if (eof) {
          finish(headText, chunked.body, true);
        }
        return;
      }
      if (eof) {
        finish(headText, bodyBuf);
      }
    };

    sock.setTimeout(15000);
    sock.on("connect", () => sock.write(reqBuf));
    sock.on("data", (c) => {
      raw = Buffer.concat([raw, c]);
      tryComplete(false);
    });
    sock.on("timeout", () => {
      if (!settled) {
        settled = true;
        sock.destroy();
        reject(new Error(`CDP HTTP timeout connecting to ${host}:${port}${reqPath}`));
      }
    });
    sock.on("error", (err) => {
      if (!settled) {
        settled = true;
        reject(err);
      }
    });
    sock.on("end", () => tryComplete(true));
  });
}

export function decodeChunked(buf) {
  const parts = [];
  let offset = 0;
  while (true) {
    const crlf = buf.indexOf("\r\n", offset);
    if (crlf === -1) return { complete: false, body: Buffer.concat(parts) };
    const sizeHex = buf.subarray(offset, crlf).toString("ascii").split(";")[0].trim();
    const size = parseInt(sizeHex, 16);
    if (!Number.isFinite(size) || size < 0) {
      return { complete: true, body: Buffer.concat(parts) };
    }
    const start = crlf + 2;
    if (size === 0) {
      if (buf.length < start + 2) return { complete: false, body: Buffer.concat(parts) };
      return { complete: true, body: Buffer.concat(parts) };
    }
    if (buf.length < start + size + 2) return { complete: false, body: Buffer.concat(parts) };
    parts.push(buf.subarray(start, start + size));
    offset = start + size + 2;
  }
}

/**
 * Local 127.0.0.1:<ephemeral> shim forwarding CDP HTTP + WebSocket to host Chrome.
 */
function startCdpShim(hostCdpHost, hostCdpPort) {
  return new Promise((resolve, reject) => {
    const server = http.createServer(async (req, res) => {
      const reqMethod = String(req.method || "GET").toUpperCase();
      const reqUrl = req.url || "/";
      if (!ALLOWED_HTTP_METHODS.has(reqMethod) || !isAllowedCdpHttpPath(reqUrl)) {
        const msg = JSON.stringify({ error: "Forbidden CDP request path or method" });
        res.writeHead(403, {
          "content-type": "application/json",
          "content-length": String(Buffer.byteLength(msg)),
        });
        res.end(msg);
        return;
      }
      try {
        const upstream = await rawHttpForward(
          hostCdpHost,
          hostCdpPort,
          reqMethod,
          reqUrl,
          req.headers
        );
        const addr = server.address();
        const localPort = typeof addr === "object" && addr ? addr.port : 0;
        let outBody = upstream.body;
        const ct = (upstream.headers["content-type"] || "").toLowerCase();
        if (ct.includes("json") || (req.url || "").startsWith("/json")) {
          const text = upstream.body
            .toString("utf8")
            .replaceAll(`ws://127.0.0.1:${hostCdpPort}/`, `ws://127.0.0.1:${localPort}/`)
            .replaceAll(`ws://localhost:${hostCdpPort}/`, `ws://127.0.0.1:${localPort}/`)
            .replaceAll(`127.0.0.1:${hostCdpPort}`, `127.0.0.1:${localPort}`);
          outBody = Buffer.from(text, "utf8");
        }
        const outHeaders = { ...upstream.headers, "content-length": String(outBody.length) };
        delete outHeaders["transfer-encoding"];
        delete outHeaders["connection"];
        res.writeHead(upstream.statusCode, outHeaders);
        res.end(outBody);
      } catch (err) {
        const msg = JSON.stringify({
          error: `Cannot reach host Chrome CDP at ${hostCdpHost}:${hostCdpPort}: ${err.message}. Ensure Chrome is running on the host with --remote-debugging-port=${hostCdpPort}.`,
        });
        res.writeHead(502, {
          "content-type": "application/json",
          "content-length": String(Buffer.byteLength(msg)),
        });
        res.end(msg);
      }
    });

    server.on("upgrade", (req, clientSocket, head) => {
      const reqUrl = req.url || "/";
      if (!isAllowedCdpWsPath(reqUrl)) {
        clientSocket.write("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
        clientSocket.destroy();
        return;
      }
      const lines = [`GET ${reqUrl} HTTP/1.1`, `Host: 127.0.0.1:${hostCdpPort}`];
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        const k = req.rawHeaders[i];
        const v = req.rawHeaders[i + 1];
        const lk = k.toLowerCase();
        if (!ALLOWED_WS_UPGRADE_HEADERS.has(lk) || !HEADER_NAME_RE.test(k)) continue;
        const safeVal = sanitizeHeaderValue(v);
        if (safeVal === null) continue;
        lines.push(`${k}: ${safeVal}`);
      }
      const upstream = net.connect({ host: hostCdpHost, port: hostCdpPort }, () => {
        upstream.write(lines.join("\r\n") + "\r\n\r\n");
        if (head && head.length > 0) upstream.write(head);
        upstream.pipe(clientSocket);
        clientSocket.pipe(upstream);
      });
      const cleanup = () => {
        upstream.destroy();
        clientSocket.destroy();
      };
      upstream.on("error", cleanup);
      clientSocket.on("error", cleanup);
    });

    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      resolve({ server, localPort: addr.port });
    });
  });
}

export class ClickPacer {
  constructor(minSeconds, maxSeconds) {
    this.minMs = minSeconds * 1000;
    this.maxMs = maxSeconds * 1000;
    this.pageOrigins = new Map();
    this.selectedPageId = null;
    this.lastActionAt = new Map();
  }

  extractPageId(args) {
    if (args && args.pageId != null) {
      const n = Number(args.pageId);
      if (Number.isFinite(n)) return n;
    }
    return this.selectedPageId;
  }

  shouldRateLimit(name, args) {
    if (this.maxMs <= 0) return false;
    if (CLICK_TOOLS.has(name)) return true;
    if (name === "new_page") {
      const u = typeof args?.url === "string" ? args.url.trim() : "";
      return Boolean(u) && u !== "about:blank";
    }
    if (name === "navigate_page") {
      const t = String(args?.type || "").trim().toLowerCase();
      return t !== "back" && t !== "forward";
    }
    return false;
  }

  resolveSiteKey(args) {
    const pid = this.extractPageId(args);
    if (typeof args?.url === "string" && args.url.trim()) {
      return siteKeyFromUrl(args.url, pid);
    }
    if (pid != null) {
      return this.pageOrigins.get(pid) || `page:${pid}`;
    }
    if (this.selectedPageId != null) {
      return this.pageOrigins.get(this.selectedPageId) || `page:${this.selectedPageId}`;
    }
    return "browser:default";
  }

  beforeCall(name, args) {
    const pid = this.extractPageId(args);
    if (name === "select_page" && pid != null) {
      this.selectedPageId = pid;
    } else if (name === "close_page" && pid != null) {
      const origin = this.pageOrigins.get(pid);
      this.pageOrigins.delete(pid);
      if (origin && ![...this.pageOrigins.values()].includes(origin)) {
        this.lastActionAt.delete(origin);
      }
      this.lastActionAt.delete(`page:${pid}`);
      if (this.selectedPageId === pid) this.selectedPageId = null;
    }
  }

  async waitIfNeeded(name, args) {
    if (!this.shouldRateLimit(name, args)) return null;
    const siteKey = this.resolveSiteKey(args);
    if (!siteKey) return null;
    const last = this.lastActionAt.get(siteKey);
    if (last != null) {
      const target = this.minMs + Math.random() * (this.maxMs - this.minMs);
      const remaining = target - (Date.now() - last);
      if (remaining > 0) {
        await sleep(remaining);
      }
    }
    return siteKey;
  }

  updatePagesFromResult(result) {
    const applyPages = (entries) => {
      const seen = new Set();
      for (const entry of entries) {
        const pid = Number(entry?.id);
        if (!Number.isInteger(pid) || typeof entry?.url !== "string") continue;
        seen.add(pid);
        const origin = siteKeyFromUrl(entry.url, pid);
        if (origin) this.pageOrigins.set(pid, origin);
        if (entry.selected) this.selectedPageId = pid;
      }
      for (const oldPid of [...this.pageOrigins.keys()]) {
        if (!seen.has(oldPid)) {
          this.pageOrigins.delete(oldPid);
          this.lastActionAt.delete(`page:${oldPid}`);
        }
      }
    };

    if (Array.isArray(result?.structuredContent?.pages)) {
      applyPages(result.structuredContent.pages);
      return;
    }

    const content = result?.content;
    if (!Array.isArray(content)) return;
    for (const item of content) {
      if (typeof item?.text !== "string" || !item.text.includes("## Pages")) continue;
      let inPages = false;
      let parsedAny = false;
      const entries = [];
      for (const line of item.text.split(/\r?\n/)) {
        const trimmed = line.trim();
        if (trimmed === "## Pages") {
          inPages = true;
          continue;
        }
        if (inPages) {
          if (trimmed.startsWith("## ")) break;
          const parsed = parsePageLine(line);
          if (!parsed) continue;
          parsedAny = true;
          entries.push(parsed);
        }
      }
      if (parsedAny) applyPages(entries);
    }
  }

  afterCall(name, args, siteKey, result) {
    this.updatePagesFromResult(result);
    const pid = this.extractPageId(args);
    if (name === "navigate_page" && pid != null && typeof args?.url === "string" && args.url.trim()) {
      const navOrigin = siteKeyFromUrl(args.url, pid);
      if (navOrigin) this.pageOrigins.set(pid, navOrigin);
    }
    if (this.maxMs <= 0 || !RATE_LIMITED_TOOLS.has(name)) return;
    const now = Date.now();
    if (siteKey) this.lastActionAt.set(siteKey, now);
    if (pid != null) {
      const finalKey = this.pageOrigins.get(pid);
      if (finalKey && (finalKey === siteKey || !finalKey.startsWith("page:"))) {
        this.lastActionAt.set(finalKey, now);
      }
    }
  }
}

async function main() {
  const cfg = parseArgs(process.argv.slice(2));
  const { server: shimServer, localPort } = await startCdpShim(cfg.hostCdpHost, cfg.hostCdpPort);
  const pacer = new ClickPacer(cfg.clickDelayMin, cfg.clickDelayMax);

  const childEnv = {
    ...process.env,
    CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS: "1",
    NO_PROXY: [process.env.NO_PROXY, "127.0.0.1", "localhost", "::1"].filter(Boolean).join(","),
    no_proxy: [process.env.no_proxy, "127.0.0.1", "localhost", "::1"].filter(Boolean).join(","),
  };

  const child = spawn(
    "npx",
    [
      "-y",
      cfg.packageSpec,
      "--browserUrl",
      `http://127.0.0.1:${localPort}`,
      "--no-usage-statistics",
      "--no-performance-crux",
      "--no-category-performance",
      "--no-category-memory",
      "--no-devtools-comments",
    ],
    {
      stdio: ["pipe", "pipe", "inherit"],
      env: childEnv,
    }
  );

  // Track pending user tools/call requests and internal JS-settle probes by JSON-RPC id.
  const pendingCalls = new Map();
  const internalCalls = new Map();
  const ignoredInternalIds = new Set();
  const internalPrefix = `__hb_internal_${crypto.randomBytes(8).toString("hex")}_`;
  let internalSeq = 0;

  function rememberIgnoredInternalId(id) {
    if (ignoredInternalIds.size >= 128) {
      const oldest = ignoredInternalIds.values().next().value;
      ignoredInternalIds.delete(oldest);
    }
    ignoredInternalIds.add(id);
  }

  function sendInternalToolCall(name, args, hardTimeoutMs) {
    return new Promise((resolve) => {
      const id = `${internalPrefix}${++internalSeq}`;
      const timer = setTimeout(() => {
        if (internalCalls.delete(id)) {
          rememberIgnoredInternalId(id);
          resolve(null);
        }
      }, hardTimeoutMs);
      internalCalls.set(id, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
      try {
        child.stdin.write(
          JSON.stringify({
            jsonrpc: "2.0",
            id,
            method: "tools/call",
            params: { name, arguments: args },
          }) + "\n"
        );
      } catch {
        clearTimeout(timer);
        internalCalls.delete(id);
        resolve(null);
      }
    });
  }

  async function waitForPageJsSettle(pageId) {
    const totalMs = Math.round(cfg.jsWaitTimeout * 1000);
    const quietMs = Math.round(cfg.jsWaitQuiet * 1000);
    if (totalMs <= 0 || pageId == null) return;
    const deadline = Date.now() + totalMs;

    for (let attempt = 0; attempt < 3; attempt++) {
      const remaining = deadline - Date.now();
      if (remaining < 100) return;
      const fnSource = buildJsSettleFunction(remaining, Math.min(quietMs, remaining));
      const resp = await sendInternalToolCall(
        "evaluate_script",
        { pageId, function: fnSource },
        remaining + 1500
      );
      if (!resp) return;
      if (isNavigationContextError(resp)) {
        const pause = Math.min(300, Math.max(0, deadline - Date.now()));
        if (pause > 0) await sleep(pause);
        continue;
      }
      return;
    }
  }

  const childRl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  childRl.on("line", (line) => {
    if (!line.trim()) return;
    try {
      const msg = JSON.parse(line);
      if (msg && msg.id !== undefined) {
        if (internalCalls.has(msg.id)) {
          const resolveInternal = internalCalls.get(msg.id);
          internalCalls.delete(msg.id);
          resolveInternal(msg);
          return;
        }
        if (ignoredInternalIds.has(msg.id)) {
          ignoredInternalIds.delete(msg.id);
          return;
        }
        if (pendingCalls.has(msg.id)) {
          const meta = pendingCalls.get(msg.id);
          pendingCalls.delete(msg.id);
          pacer.afterCall(meta.name, meta.args, meta.siteKey, msg.result);
          meta.resolveDone({ line, msg });
          return;
        }
      }
    } catch { /* best effort */ }
    process.stdout.write(line + "\n");
  });

  // Serialize tools/call processing so pacing and post-action JS settle waits never interleave.
  let callChain = Promise.resolve();

  const stdinRl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  stdinRl.on("line", (line) => {
    if (!line.trim()) return;
    let msg;
    try {
      msg = JSON.parse(line);
    } catch {
      child.stdin.write(line + "\n");
      return;
    }

    if (msg && msg.method === "tools/call" && msg.params && typeof msg.params.name === "string") {
      const name = msg.params.name;
      const args = msg.params.arguments || {};
      callChain = callChain.then(async () => {
        let responseSent = false;
        try {
          pacer.beforeCall(name, args);
          const siteKey = await pacer.waitIfNeeded(name, args);
          let resolveDone = () => {};
          const donePromise = new Promise((res) => {
            resolveDone = res;
          });
          if (msg.id !== undefined) {
            pendingCalls.set(msg.id, { name, args, siteKey, resolveDone });
          } else {
            resolveDone(null);
          }
          child.stdin.write(line + "\n");
          const completed = await donePromise;
          if (completed) {
            if (shouldWaitForJsSettle(name, args, completed.msg?.result, cfg)) {
              const targetPageId = pacer.extractPageId(args);
              await waitForPageJsSettle(targetPageId);
            }
            responseSent = true;
            process.stdout.write(completed.line + "\n");
          }
        } catch (err) {
          process.stderr.write(`[host-browser-cdp-mcp] tools/call ${name} failed: ${err?.message || err}\n`);
          if (msg.id !== undefined) {
            pendingCalls.delete(msg.id);
            if (!responseSent) {
              process.stdout.write(
                JSON.stringify({
                  jsonrpc: "2.0",
                  id: msg.id,
                  error: { code: -32603, message: `host-browser wrapper error: ${err?.message || err}` },
                }) + "\n"
              );
            }
          }
        }
      });
    } else {
      child.stdin.write(line + "\n");
    }
  });

  const shutdown = (code = 0) => {
    for (const meta of pendingCalls.values()) meta.resolveDone(null);
    pendingCalls.clear();
    for (const resolveInternal of internalCalls.values()) resolveInternal(null);
    internalCalls.clear();
    try {
      child.kill();
    } catch { /* best effort */ }
    try {
      shimServer.close();
    } catch { /* best effort */ }
    process.exit(code);
  };

  stdinRl.on("close", () => shutdown(0));
  child.on("exit", (code) => shutdown(code ?? 0));
  child.on("error", (err) => {
    process.stderr.write(`[host-browser-cdp-mcp] Failed to start ${cfg.packageSpec}: ${err?.message || err}\n`);
    shutdown(1);
  });
  process.on("SIGINT", () => shutdown(0));
  process.on("SIGTERM", () => shutdown(0));
}

const isDirectRun =
  process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href;
if (isDirectRun) {
  main().catch((err) => {
    process.stderr.write(`[host-browser-cdp-mcp] Fatal: ${err?.stack || err}\n`);
    process.exit(1);
  });
}
