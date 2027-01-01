#!/usr/bin/env node
/**
 * In-sandbox HTTP/WebSocket proxy for @agegr/pi-web (zero dependencies).
 * Diverts chat-attached PDFs (`POST /api/files/<cwd>?type=upload&conflict=skip`)
 * into `/tmp/pi-native-pdf/<cwd-hash>/...` (0700) so they never touch `cwd`/git,
 * while delegating auth/CSRF/root/conflict checks to upstream `pi-web`.
 * Set PI_WEB_PDF_PROXY=0 to run pi-web directly.
 */

import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const MAX_UPLOAD = 0x6400000; // 100 MiB
const MAX_BODY = 0x7400000; // 116 MiB multipart envelope
const PROXY_HDR = "x-my-pi-pdf-proxy";
const AUTH_HDRS = [
  "host", "origin", "referer", "cookie", "authorization",
  "sec-fetch-site", "sec-fetch-mode", "sec-fetch-dest",
  "x-forwarded-proto", "x-forwarded-host", "x-forwarded-for", "user-agent",
];

export const getPdfStageRoot = () =>
  process.env.PI_NATIVE_PDF_STAGE_DIR?.trim()
    ? path.resolve(process.env.PI_NATIVE_PDF_STAGE_DIR.trim())
    : path.join(os.tmpdir(), "pi-native-pdf");

export const getCwdStageDir = (cwd, root = getPdfStageRoot()) =>
  path.join(root, crypto.createHash("sha256").update(path.resolve(String(cwd || process.cwd()))).digest("hex").slice(0, 16));

export const isPdfPath = (p) => typeof p === "string" && p.toLowerCase().endsWith(".pdf");

const isInside = (base, target) => {
  const rel = path.relative(path.resolve(base), path.resolve(target));
  return Boolean(rel) && rel !== ".." && !rel.startsWith(`..${path.sep}`) && !path.isAbsolute(rel);
};

export function sanitizeRelativeUploadPath(raw) {
  if (typeof raw !== "string") return null;
  const s = raw.replace(/\\/g, "/").replace(/^\/+|\/+$/g, "");
  if (!s || s.includes("\0") || /^[a-zA-Z]:/.test(s)) return null;
  const parts = s.split("/");
  return parts.every((p) => p && p !== "." && p !== "..") ? parts.join("/") : null;
}

export function decodeApiFilesPath(pathname) {
  if (typeof pathname !== "string" || !pathname.startsWith("/api/files/")) return null;
  const segs = pathname.slice("/api/files/".length).split("/").filter(Boolean);
  if (!segs.length) return null;
  let joined;
  try { joined = segs.map(decodeURIComponent).join("/").replace(/\\/g, "/"); } catch { return null; }
  if (joined.includes("\0")) return null;
  if (/^[a-zA-Z]:$/.test(joined)) return `${joined}/`;
  if (/^[a-zA-Z]:/.test(joined) && !/^[a-zA-Z]:\//.test(joined)) return null;
  let prefix = "/";
  let rest = joined;
  if (/^[a-zA-Z]:\//.test(joined)) {
    prefix = joined.slice(0, 3);
    rest = joined.slice(3);
  } else if (joined.startsWith("//")) {
    prefix = "//";
    rest = joined.slice(2);
  } else if (joined.startsWith("/")) {
    rest = joined.replace(/^\/+/, "");
  }
  if (!rest) return prefix === "//" ? null : prefix;
  const parts = rest.split("/");
  for (const part of parts) {
    if (!part || part === "." || part === "..") return null;
  }
  return prefix + parts.join("/");
}

function mkdirSecure(dir) {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  try { fs.chmodSync(dir, 0o700); } catch { /* best effort */ }
}

export function stagePdfBuffer(cwd, relPath, buf, stageRoot = getPdfStageRoot()) {
  const safeRel = sanitizeRelativeUploadPath(relPath);
  if (!safeRel || !isPdfPath(safeRel)) throw new Error("Invalid PDF upload path");
  mkdirSecure(stageRoot);
  const bucket = getCwdStageDir(cwd, stageRoot);
  mkdirSecure(bucket);
  const target = path.resolve(bucket, safeRel);
  if (!isInside(bucket, target)) throw new Error("Path escapes staging directory");
  const parent = path.dirname(target);
  mkdirSecure(parent);
  const realBucket = fs.realpathSync(bucket);
  const realParent = fs.realpathSync(parent);
  if (realParent !== realBucket && !isInside(realBucket, realParent)) throw new Error("Invalid staging parent");
  if (fs.existsSync(target) && (fs.lstatSync(target).isSymbolicLink() || fs.lstatSync(target).isDirectory())) {
    throw new Error("Invalid existing staging entry");
  }
  const tmp = `${target}.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`;
  try {
    fs.writeFileSync(tmp, buf, { mode: 0o600 });
    fs.renameSync(tmp, target);
  } catch (err) {
    try { fs.unlinkSync(tmp); } catch { /* best effort */ }
    throw err;
  }
  return target;
}

export function findStagedPdfForVirtualPath(virtualAbsPath, stageRoot = getPdfStageRoot()) {
  if (!isPdfPath(virtualAbsPath) || !fs.existsSync(stageRoot)) return null;
  const norm = path.resolve(virtualAbsPath);
  for (let dir = path.dirname(norm), depth = 0; depth < 12; depth++) {
    const safeRel = sanitizeRelativeUploadPath(path.relative(dir, norm));
    if (safeRel) {
      const bucket = getCwdStageDir(dir, stageRoot);
      const candidate = path.resolve(bucket, safeRel);
      if (isInside(bucket, candidate)) {
        try {
          const stat = fs.statSync(candidate);
          if (stat.isFile()) {
            const real = fs.realpathSync(candidate);
            if (isInside(fs.realpathSync(bucket), real)) return { absPath: real, stat };
          }
        } catch { /* best effort */ }
      }
    }
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  return null;
}

const sendJson = (res, status, obj) => {
  const body = Buffer.from(JSON.stringify(obj), "utf8");
  res.writeHead(status, { "content-type": "application/json; charset=utf-8", "content-length": String(body.length), "cache-control": "no-store", [PROXY_HDR]: "1" });
  res.end(body);
};

const copyAuthHeaders = (hdrs) => Object.fromEntries(AUTH_HDRS.filter((k) => hdrs[k] !== undefined).map((k) => [k, hdrs[k]]));

function readBody(req, maxBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };
    req.on("data", (c) => {
      if (settled) return;
      total += c.length;
      if (total > maxBytes) {
        const err = Object.assign(new Error("Uploads must total 100MB or less"), {
          statusCode: 413,
        });
        req.resume();
        fail(err);
      } else {
        chunks.push(c);
      }
    });
    req.on("end", () => {
      if (settled) return;
      settled = true;
      resolve(Buffer.concat(chunks));
    });
    req.on("error", fail);
    req.on("aborted", () => fail(Object.assign(new Error("Upload aborted"), { statusCode: 400 })));
  });
}

function callUpstream(host, port, { method, reqPath, headers, body }) {
  return new Promise((resolve, reject) => {
    const h = { ...headers };
    delete h["transfer-encoding"];
    if (body !== undefined) h["content-length"] = String(body.length);
    const req = http.request({ host, port, method, path: reqPath, headers: h }, (res) => {
      const chunks = [];
      res.on("data", (c) => chunks.push(c));
      res.on("end", () => resolve({ statusCode: res.statusCode || 502, headers: res.headers, body: Buffer.concat(chunks) }));
    });
    req.on("error", reject);
    if (body?.length) req.write(body);
    req.end();
  });
}

function streamUpstream(req, res, host, port) {
  const pReq = http.request({ host, port, method: req.method, path: req.url, headers: { ...req.headers } }, (pRes) => {
    res.writeHead(pRes.statusCode || 502, { ...pRes.headers, [PROXY_HDR]: "1" });
    pRes.pipe(res);
  });
  pReq.on("error", (err) => (!res.headersSent ? sendJson(res, 502, { error: `Upstream pi-web unavailable: ${err.message}` }) : res.destroy()));
  req.on("aborted", () => pReq.destroy());
  req.pipe(pReq);
}

function serveStagedPdf(req, res, { absPath, stat }, reqType) {
  if (reqType === "meta") {
    return sendJson(res, 200, { size: stat.size, mtime: stat.mtime.toISOString(), language: "plaintext", mime: "application/pdf", previewKind: "pdf" });
  }
  const name = path.basename(absPath);
  const ascii = name.replace(/["\\\r\n]|[^\x20-\x7e]/g, "_");
  const hdrs = {
    "content-type": "application/pdf",
    "content-length": String(stat.size),
    "accept-ranges": "none",
    "x-content-type-options": "nosniff",
    "cache-control": "no-store",
    [PROXY_HDR]: "1",
    ...(reqType === "download" ? { "content-disposition": `attachment; filename="${ascii}"; filename*=UTF-8''${encodeURIComponent(name)}` } : {}),
  };
  res.writeHead(200, hdrs);
  if (req.method === "HEAD") return res.end();
  fs.createReadStream(absPath).on("error", () => res.destroy()).pipe(res);
}

async function handleUpload(req, res, url, host, port, stageRoot) {
  const targetDir = decodeApiFilesPath(url.pathname);
  if (!targetDir) return sendJson(res, 400, { error: "Invalid upload path" });
  const contentLength = req.headers["content-length"];
  if (contentLength && /^\d+$/.test(contentLength) && Number(contentLength) > MAX_BODY) {
    return sendJson(res, 413, { error: "Uploads must total 100MB or less" });
  }

  // Authenticate/authorize and run upstream CSRF/root checks before buffering
  // large multipart bodies. pi-web rejects empty upload-check paths, so use a
  // harmless non-empty placeholder.
  const preflight = await callUpstream(host, port, {
    method: "POST",
    reqPath: `${url.pathname}?type=upload-check`,
    headers: { ...copyAuthHeaders(req.headers), "content-type": "application/json" },
    body: Buffer.from(JSON.stringify({ paths: ["my-pi-upload-preflight.pdf"] }), "utf8"),
  });
  if (preflight.statusCode !== 200) {
    res.writeHead(preflight.statusCode, { ...preflight.headers, [PROXY_HDR]: "1" });
    return res.end(preflight.body);
  }

  let rawBody;
  try { rawBody = await readBody(req, MAX_BODY); } catch (err) { return sendJson(res, err.statusCode || 413, { error: err.message }); }

  const forwardRaw = async () => {
    const up = await callUpstream(host, port, { method: req.method, reqPath: req.url, headers: req.headers, body: rawBody });
    res.writeHead(up.statusCode, { ...up.headers, [PROXY_HDR]: "1" });
    res.end(up.body);
  };

  let fd;
  try {
    fd = await new Request("http://127.0.0.1/upload", { method: "POST", headers: { "content-type": req.headers["content-type"] || "" }, body: rawBody }).formData();
  } catch { return sendJson(res, 400, { error: "Invalid multipart upload" }); }

  const files = fd.getAll("files").filter((v) => typeof v !== "string");
  const paths = fd.getAll("paths");
  if (!files.length || (paths.length && (paths.length !== files.length || paths.some((p) => typeof p !== "string")))) {
    return sendJson(res, 400, { error: "Invalid upload request" });
  }
  if (files.reduce((s, f) => s + (f.size || 0), 0) > MAX_UPLOAD) return sendJson(res, 413, { error: "Uploads must total 100MB or less" });

  const items = files.map((file, i) => ({ file, relPath: paths.length ? String(paths[i]) : String(file.name || "") }));
  const pdfs = items.filter((it) => isPdfPath(it.relPath));
  const others = items.filter((it) => !isPdfPath(it.relPath));
  if (!pdfs.length) return forwardRaw();

  // Delegate auth, CSRF, allowed-root, path safety, and workspace conflict checks to upstream pi-web.
  const check = await callUpstream(host, port, {
    method: "POST",
    reqPath: `${url.pathname}?type=upload-check`,
    headers: { ...copyAuthHeaders(req.headers), "content-type": "application/json" },
    body: Buffer.from(JSON.stringify({ paths: pdfs.map((it) => it.relPath) }), "utf8"),
  });
  if (check.statusCode !== 200) {
    res.writeHead(check.statusCode, { ...check.headers, [PROXY_HDR]: "1" });
    return res.end(check.body);
  }
  const conflicts = new Set((() => { try { return JSON.parse(check.body.toString("utf8")).conflicts || []; } catch { return []; } })());

  const uploaded = [], skipped = [], errors = [];
  for (const it of pdfs) {
    if (conflicts.has(it.relPath)) { skipped.push(it.relPath); continue; }
    try {
      stagePdfBuffer(targetDir, it.relPath, Buffer.from(await it.file.arrayBuffer()), stageRoot);
      uploaded.push(it.relPath);
    } catch (err) {
      errors.push({ name: it.relPath, error: err instanceof Error ? err.message : String(err) });
    }
  }

  if (others.length) {
    const sub = new FormData();
    for (const it of others) sub.append("files", it.file, it.file.name);
    for (const it of others) sub.append("paths", it.relPath);
    const resp = new Response(sub);
    const up = await callUpstream(host, port, {
      method: "POST",
      reqPath: req.url,
      headers: { ...copyAuthHeaders(req.headers), "content-type": resp.headers.get("content-type") || "" },
      body: Buffer.from(await resp.arrayBuffer()),
    });
    if (up.statusCode !== 200 && up.statusCode !== 207) {
      res.writeHead(up.statusCode, { ...up.headers, [PROXY_HDR]: "1" });
      return res.end(up.body);
    }
    try {
      const d = JSON.parse(up.body.toString("utf8"));
      if (Array.isArray(d.uploaded)) uploaded.push(...d.uploaded);
      if (Array.isArray(d.skipped)) skipped.push(...d.skipped);
      if (Array.isArray(d.errors)) errors.push(...d.errors);
    } catch { /* best effort */ }
  }

  sendJson(res, errors.length ? 207 : 200, { uploaded, skipped, errors });
}

export function createPdfProxyServer({ upstreamHost = "127.0.0.1", upstreamPort, stageRoot = getPdfStageRoot() }) {
  const server = http.createServer((req, res) => {
    let url;
    try { url = new URL(req.url || "/", "http://127.0.0.1"); } catch { return streamUpstream(req, res, upstreamHost, upstreamPort); }
    const method = (req.method || "GET").toUpperCase();
    const onErr = (err) => (!res.headersSent ? sendJson(res, 500, { error: err?.message || String(err) }) : res.destroy());

    if (
      method === "POST" && url.pathname.startsWith("/api/files/") &&
      (url.searchParams.get("type") ?? "upload") === "upload" &&
      url.searchParams.get("conflict") === "skip" &&
      String(req.headers["content-type"] || "").toLowerCase().includes("multipart/form-data")
    ) {
      return void handleUpload(req, res, url, upstreamHost, upstreamPort, stageRoot).catch(onErr);
    }

    const reqType = url.searchParams.get("type") ?? "list";
    const virtualPath = (method === "GET" || method === "HEAD") && url.pathname.startsWith("/api/files/") &&
      (reqType === "read" || reqType === "download" || reqType === "meta") ? decodeApiFilesPath(url.pathname) : null;
    if (virtualPath && isPdfPath(virtualPath)) {
      const pReq = http.request({ host: upstreamHost, port: upstreamPort, method, path: req.url, headers: { ...req.headers } }, (pRes) => {
        if (pRes.statusCode === 404) {
          const staged = findStagedPdfForVirtualPath(virtualPath, stageRoot);
          if (staged) { pRes.resume(); return serveStagedPdf(req, res, staged, reqType); }
        }
        res.writeHead(pRes.statusCode || 502, { ...pRes.headers, [PROXY_HDR]: "1" });
        pRes.pipe(res);
      });
      pReq.on("error", onErr);
      req.on("aborted", () => pReq.destroy());
      return void pReq.end();
    }

    streamUpstream(req, res, upstreamHost, upstreamPort);
  });

  server.on("upgrade", (req, client, head) => {
    const lines = [`${req.method || "GET"} ${req.url || "/"} HTTP/1.1`];
    for (let i = 0; i < req.rawHeaders.length; i += 2) lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`);
    const up = net.connect({ host: upstreamHost, port: upstreamPort }, () => {
      up.write(lines.join("\r\n") + "\r\n\r\n");
      if (head?.length) up.write(head);
      up.pipe(client);
      client.pipe(up);
    });
    const end = () => { up.destroy(); client.destroy(); };
    up.on("error", end);
    client.on("error", end);
  });
  return server;
}

const pidFile = (port) => path.join(os.tmpdir(), `pi-web-pdf-proxy-${port}.json`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const runQuiet = (bin, args) => new Promise((r) => spawn(bin, args, { stdio: "ignore" }).on("error", () => r(1)).on("exit", (c) => r(c ?? 0)));

async function killPid(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return;
  try { process.kill(pid, "SIGTERM"); } catch { return; }
  for (let i = 0; i < 30; i++) {
    try { process.kill(pid, 0); } catch { return; }
    await sleep(100);
  }
  try { process.kill(pid, "SIGKILL"); } catch { /* best effort */ }
}

function parseArgs(argv) {
  const opts = { command: "start", port: Number(process.env.PORT || 30141), hostname: process.env.PI_WEB_HOSTNAME || "0.0.0.0", piWebBin: "", rest: [] };
  let i = argv[0] === "stop" || argv[0] === "start" ? ((opts.command = argv[0]), 1) : 0;
  for (; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--port" || a === "-p") opts.port = Number(argv[++i]);
    else if (a.startsWith("--port=")) opts.port = Number(a.slice(7));
    else if (a === "--hostname" || a === "-H") opts.hostname = String(argv[++i] || "0.0.0.0");
    else if (a.startsWith("--hostname=")) opts.hostname = a.slice(11);
    else if (a === "--pi-web-bin") opts.piWebBin = String(argv[++i] || "");
    else if (a.startsWith("--pi-web-bin=")) opts.piWebBin = a.slice(13);
    else opts.rest.push(a);
  }
  if (!Number.isInteger(opts.port) || opts.port < 1 || opts.port > 65535) throw new Error(`Invalid port: ${opts.port}`);
  return opts;
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const piWebBin = opts.piWebBin || process.env.PI_WEB_BIN || ["/usr/local/bin/pi-web", path.join(os.homedir(), ".pi-web-voice-pi-web/node_modules/.bin/pi-web")].find((c) => { try { fs.accessSync(c, fs.constants.X_OK); return true; } catch { return false; } }) || "pi-web";

  if (opts.command === "stop") {
    try {
      const rec = JSON.parse(fs.readFileSync(pidFile(opts.port), "utf8"));
      await killPid(rec.pid);
      if (rec.upstreamPort) await runQuiet(piWebBin, ["stop", "--port", String(rec.upstreamPort)]);
      await killPid(rec.upstreamPid);
      fs.unlinkSync(pidFile(opts.port));
    } catch { /* best effort */ }
    await runQuiet(piWebBin, ["stop", "--port", String(opts.port)]);
    return;
  }

  if (process.env.PI_WEB_PDF_PROXY === "0") {
    const child = spawn(piWebBin, ["--port", String(opts.port), "--hostname", opts.hostname, ...opts.rest], { stdio: "inherit", env: process.env });
    child.on("exit", (c, s) => process.exit(c ?? (s ? 1 : 0)));
    process.on("SIGINT", () => child.kill("SIGINT"));
    process.on("SIGTERM", () => child.kill("SIGTERM"));
    return;
  }

  const upstreamPort = await new Promise((resolve, reject) => {
    const s = net.createServer().on("error", reject);
    s.listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => resolve(p)); });
  });
  const child = spawn(piWebBin, ["--port", String(upstreamPort), "--hostname", "127.0.0.1", ...opts.rest], {
    stdio: ["ignore", "inherit", "inherit"],
    env: { ...process.env, PORT: String(upstreamPort), PI_WEB_HOSTNAME: "127.0.0.1" },
  });

  let proxy = null, closing = false, startupComplete = false, spawnError = null;
  const shutdown = (code = 0) => {
    if (closing) return;
    closing = true;
    try { fs.unlinkSync(pidFile(opts.port)); } catch { /* best effort */ }
    try { proxy?.close(); proxy?.closeAllConnections?.(); } catch { /* best effort */ }
    try { if (child.exitCode === null) child.kill("SIGTERM"); } catch { /* best effort */ }
    setTimeout(() => { try { if (child.exitCode === null) child.kill("SIGKILL"); } catch { /* best effort */ } process.exit(code); }, 1500).unref();
  };
  process.on("SIGINT", () => shutdown(0));
  process.on("SIGTERM", () => shutdown(0));
  child.on("error", (err) => { spawnError = err; });
  child.on("exit", (c) => { if (startupComplete && !closing) shutdown(c ?? 0); });

  try {
    const deadline = Date.now() + 30000;
    let ready = false;
    while (Date.now() < deadline) {
      if (spawnError) throw new Error(`Could not start upstream pi-web: ${spawnError.message}`);
      if (child.exitCode !== null) throw new Error(`pi-web exited early (code=${child.exitCode})`);
      const ok = await new Promise((r) => {
        const s = net.connect({ host: "127.0.0.1", port: upstreamPort });
        s.once("connect", () => { s.destroy(); r(true); }).once("error", () => { s.destroy(); r(false); });
      });
      if (ok) { ready = true; break; }
      await sleep(100);
    }
    if (!ready) throw new Error(`Timed out waiting for upstream pi-web on 127.0.0.1:${upstreamPort}`);

    proxy = createPdfProxyServer({ upstreamPort });
    await new Promise((resolve, reject) => proxy.once("error", reject).listen(opts.port, opts.hostname, resolve));
  } catch (err) {
    try { proxy?.close(); proxy?.closeAllConnections?.(); } catch { /* best effort */ }
    try { if (child.exitCode === null) child.kill("SIGKILL"); } catch { /* best effort */ }
    throw err;
  }

  startupComplete = true;
  try { fs.writeFileSync(pidFile(opts.port), JSON.stringify({ pid: process.pid, upstreamPid: child.pid, upstreamPort }) + "\n", { mode: 0o600 }); } catch { /* best effort */ }
  process.stdout.write(`[pi-web-pdf-proxy] http://${opts.hostname}:${opts.port} -> 127.0.0.1:${upstreamPort} (stage: ${getPdfStageRoot()})\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main().catch((err) => { process.stderr.write(`[pi-web-pdf-proxy] Fatal: ${err?.stack || err}\n`); process.exit(1); });
}
