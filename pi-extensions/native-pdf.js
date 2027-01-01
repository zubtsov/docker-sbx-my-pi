/**
 * Pi extension: Native Multimodal PDF Support
 *
 * When the active model supports native PDF input (e.g. Meta muse-ember-1.1 / muse-*,
 * OpenAI Responses/Completions models, Anthropic Claude, Google Gemini), this extension:
 *  1. Detects PDF files attached via @path/to/file.pdf or @"path with spaces.pdf"
 *     (such as files uploaded/dropped in @agegr/pi-web) and attaches them directly in
 *     the provider's native document/file wire format via `before_provider_request`.
 *  2. Intercepts `read` tool results targeting `.pdf` files so the model receives the
 *     native PDF attachment instead of garbled raw binary UTF-8 bytes or falling back
 *     to Python extraction scripts.
 *
 * Set PI_NATIVE_PDF=0 to disable, or PI_NATIVE_PDF_MAX_MB=<n> (default 32) to adjust
 * the maximum attached PDF size.
 */

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const NATIVE_PDF_APIS = new Set([
  "openai-responses",
  "azure-openai-responses",
  "openai-codex-responses",
  "anthropic-messages",
  "google-generative-ai",
  "google-vertex",
  "openai-completions",
]);

const DEFAULT_MAX_MB = 32;
const DEFAULT_MAX_COUNT = 8;
const DEFAULT_MAX_TOTAL_MB = 64;
const MAX_CACHE_ENTRIES = 16;
const MAX_CACHE_TOTAL_BYTES = 96 * 1024 * 1024;
const PDF_HEADER = Buffer.from("%PDF-", "ascii");
const NATIVE_PDF_MARKER_RE = /\[native-pdf:\s*([^\]]+)\]/g;
const TRUSTED_READ_MARKER_RE =
  /^\[native-pdf:\s*([^\r\n\]]+)\]\r?\nPDF "[^"\r\n]+" \(\d+ KB\) is attached natively to your model input\./;
const QUOTED_MENTION_RE = /(?:^|[\s([{"'])@"([^"\r\n]+\.pdf)"/gi;
const UNQUOTED_MENTION_RE = /(?:^|[\s([{"'])@([^\s"'()[\]{},;<>]+\.pdf)(?=$|[\s)\]}.,;:!?])/gi;
const SYSTEM_NOTE =
  "Native PDF support is active: PDF files referenced via @path.pdf or opened with read are attached directly to your model input. Inspect them natively without running Python or shell PDF parsers.";

// Bounded LRU cache keyed by absolute path -> { mtimeMs, size, base64, filename }.
const pdfCache = new Map();
let pdfCacheTotalBytes = 0;

export function getMaxPdfBytes() {
  const raw = Number(process.env.PI_NATIVE_PDF_MAX_MB ?? DEFAULT_MAX_MB);
  const mb = Number.isFinite(raw) && raw > 0 ? raw : DEFAULT_MAX_MB;
  return Math.floor(mb * 1024 * 1024);
}

export function getMaxPdfCount() {
  const raw = Number(process.env.PI_NATIVE_PDF_MAX_COUNT ?? DEFAULT_MAX_COUNT);
  return Number.isInteger(raw) && raw > 0 ? raw : DEFAULT_MAX_COUNT;
}

export function getMaxTotalPdfBytes() {
  const raw = Number(process.env.PI_NATIVE_PDF_MAX_TOTAL_MB ?? DEFAULT_MAX_TOTAL_MB);
  const mb = Number.isFinite(raw) && raw > 0 ? raw : DEFAULT_MAX_TOTAL_MB;
  return Math.floor(mb * 1024 * 1024);
}

export function supportsNativePdf(model) {
  if (process.env.PI_NATIVE_PDF === "0") return false;
  if (!model || typeof model !== "object") return false;
  if (!NATIVE_PDF_APIS.has(model.api)) return false;
  return Array.isArray(model.input) && model.input.includes("image");
}

export function extractPdfMentions(text) {
  if (typeof text !== "string" || !text.toLowerCase().includes(".pdf")) return [];
  const found = [];
  const seen = new Set();
  const add = (raw) => {
    const cleaned = String(raw || "").trim();
    if (!cleaned || seen.has(cleaned)) return;
    seen.add(cleaned);
    found.push(cleaned);
  };
  for (const m of text.matchAll(QUOTED_MENTION_RE)) add(m[1]);
  for (const m of text.matchAll(UNQUOTED_MENTION_RE)) add(m[1]);
  return found;
}

export function extractMarkerPaths(text) {
  if (typeof text !== "string" || !text.includes("[native-pdf:")) return [];
  const found = [];
  const seen = new Set();
  for (const m of text.matchAll(NATIVE_PDF_MARKER_RE)) {
    const p = m[1].trim();
    if (p && !seen.has(p)) {
      seen.add(p);
      found.push(p);
    }
  }
  return found;
}

export function getPdfStageRoot() {
  const configured = String(process.env.PI_NATIVE_PDF_STAGE_DIR || "").trim();
  return configured ? path.resolve(configured) : path.join(os.tmpdir(), "pi-native-pdf");
}

export function getCwdStageBucket(cwd) {
  return crypto
    .createHash("sha256")
    .update(path.resolve(String(cwd || process.cwd())))
    .digest("hex")
    .slice(0, 16);
}

function isOutsideRelative(rel) {
  return !rel || rel === ".." || rel.startsWith(`..${path.sep}`) || path.isAbsolute(rel);
}

function isPathInsideDir(baseDir, targetPath) {
  const rel = path.relative(path.resolve(baseDir), path.resolve(targetPath));
  return !isOutsideRelative(rel);
}

export function resolveCandidatePath(rawPath, cwd) {
  let p = String(rawPath || "").trim();
  if (!p) return null;
  if (p.startsWith("@")) p = p.slice(1);
  if (p.startsWith("~/") || p === "~") {
    p = path.join(os.homedir(), p.slice(1));
  }
  return path.isAbsolute(p) ? path.normalize(p) : path.resolve(cwd || process.cwd(), p);
}

export function resolveStagedPdfPath(rawPath, cwd, stageRoot = getPdfStageRoot()) {
  const absPath = resolveCandidatePath(rawPath, cwd);
  if (!absPath || !absPath.toLowerCase().endsWith(".pdf")) return null;
  const baseCwd = path.resolve(cwd || process.cwd());
  const rel = path.relative(baseCwd, absPath);
  if (isOutsideRelative(rel)) return null;
  const bucketDir = path.join(stageRoot, getCwdStageBucket(baseCwd));
  const stagedAbs = path.resolve(bucketDir, rel);
  if (!isPathInsideDir(bucketDir, stagedAbs)) return null;
  return stagedAbs;
}

function loadPdfFromExactPath(absPath, maxBytes, enforceParentDir = null) {
  if (!absPath || !absPath.toLowerCase().endsWith(".pdf")) return null;
  let stat;
  try {
    stat = fs.statSync(absPath);
  } catch {
    return null;
  }
  if (!stat.isFile() || stat.size <= 0 || stat.size > maxBytes) return null;

  let resolvedPath = absPath;
  if (enforceParentDir) {
    try {
      const realBase = fs.realpathSync(enforceParentDir);
      const realTarget = fs.realpathSync(absPath);
      if (!isPathInsideDir(realBase, realTarget)) return null;
      resolvedPath = realTarget;
    } catch {
      return null;
    }
  }

  const cached = pdfCache.get(resolvedPath);
  if (cached && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) {
    pdfCache.delete(resolvedPath);
    pdfCache.set(resolvedPath, cached);
    return cached;
  }

  let buf;
  try {
    buf = fs.readFileSync(resolvedPath);
  } catch {
    return null;
  }
  if (buf.length < PDF_HEADER.length || !buf.subarray(0, PDF_HEADER.length).equals(PDF_HEADER)) {
    return null;
  }

  const entry = {
    absPath: resolvedPath,
    filename: path.basename(resolvedPath),
    size: stat.size,
    mtimeMs: stat.mtimeMs,
    base64: buf.toString("base64"),
  };
  const previous = pdfCache.get(resolvedPath);
  if (previous) pdfCacheTotalBytes -= previous.base64.length;
  pdfCache.set(resolvedPath, entry);
  pdfCacheTotalBytes += entry.base64.length;
  while (pdfCache.size > MAX_CACHE_ENTRIES || pdfCacheTotalBytes > MAX_CACHE_TOTAL_BYTES) {
    const oldestKey = pdfCache.keys().next().value;
    if (oldestKey === undefined) break;
    const oldest = pdfCache.get(oldestKey);
    pdfCache.delete(oldestKey);
    if (oldest) pdfCacheTotalBytes -= oldest.base64.length;
  }
  return entry;
}

function statLoadablePdfPath(absPath, maxBytes, enforceParentDir = null) {
  if (!absPath || !absPath.toLowerCase().endsWith(".pdf")) return null;
  let stat;
  try {
    stat = fs.statSync(absPath);
  } catch {
    return null;
  }
  if (!stat.isFile() || stat.size <= 0 || stat.size > maxBytes) return null;
  let resolvedPath = absPath;
  if (enforceParentDir) {
    try {
      const realBase = fs.realpathSync(enforceParentDir);
      const realTarget = fs.realpathSync(absPath);
      if (!isPathInsideDir(realBase, realTarget)) return null;
      resolvedPath = realTarget;
    } catch {
      return null;
    }
  }
  let fd = null;
  try {
    fd = fs.openSync(resolvedPath, "r");
    const header = Buffer.alloc(PDF_HEADER.length);
    const read = fs.readSync(fd, header, 0, PDF_HEADER.length, 0);
    if (read !== PDF_HEADER.length || !header.equals(PDF_HEADER)) return null;
  } catch {
    return null;
  } finally {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch { /* best effort */ }
    }
  }
  return { absPath: resolvedPath, size: stat.size };
}

function preparePdfCandidate(rawPath, cwd, maxBytes = getMaxPdfBytes()) {
  const absPath = resolveCandidatePath(rawPath, cwd);
  const direct = statLoadablePdfPath(absPath, maxBytes);
  if (direct) return direct;
  const stageRoot = getPdfStageRoot();
  const stagedPath = resolveStagedPdfPath(rawPath, cwd, stageRoot);
  if (!stagedPath) return null;
  const bucketDir = path.join(stageRoot, getCwdStageBucket(cwd || process.cwd()));
  return statLoadablePdfPath(stagedPath, maxBytes, bucketDir);
}

export function loadPdfFile(rawPath, cwd, maxBytes = getMaxPdfBytes()) {
  const candidate = preparePdfCandidate(rawPath, cwd, maxBytes);
  if (!candidate) return null;
  return loadPdfFromExactPath(candidate.absPath, maxBytes);
}

function loadPdfForAttachment(rawPath, cwd, tracker) {
  const maxBytes = getMaxPdfBytes();
  const candidate = preparePdfCandidate(rawPath, cwd, maxBytes);
  if (!candidate) return null;
  if (tracker && !tracker.reserve(candidate)) return null;
  const pdf = loadPdfFromExactPath(candidate.absPath, maxBytes);
  if (!pdf && tracker) tracker.release(candidate.absPath);
  return pdf;
}

function makeProviderPdfBlock(api, pdf) {
  if (
    api === "openai-responses" ||
    api === "azure-openai-responses" ||
    api === "openai-codex-responses"
  ) {
    return {
      type: "input_file",
      filename: pdf.filename,
      file_data: `data:application/pdf;base64,${pdf.base64}`,
    };
  }
  if (api === "anthropic-messages") {
    return {
      type: "document",
      source: {
        type: "base64",
        media_type: "application/pdf",
        data: pdf.base64,
      },
    };
  }
  if (api === "google-generative-ai" || api === "google-vertex") {
    return {
      inlineData: {
        mimeType: "application/pdf",
        data: pdf.base64,
      },
    };
  }
  if (api === "openai-completions") {
    return {
      type: "file",
      file: {
        filename: pdf.filename,
        file_data: `data:application/pdf;base64,${pdf.base64}`,
      },
    };
  }
  return null;
}

function parseToolArgsObject(rawArgs) {
  if (rawArgs && typeof rawArgs === "object") return rawArgs;
  if (typeof rawArgs === "string") {
    try {
      const parsed = JSON.parse(rawArgs);
      return parsed && typeof parsed === "object" ? parsed : null;
    } catch {
      return null;
    }
  }
  return null;
}

function resolveReadPdfPaths(rawArgs, cwd) {
  const args = parseToolArgsObject(rawArgs);
  const rawPath = args?.path;
  if (typeof rawPath !== "string" || !rawPath.toLowerCase().endsWith(".pdf")) return null;
  const allowed = new Set();
  const direct = resolveCandidatePath(rawPath, cwd);
  if (direct) allowed.add(direct);
  const staged = resolveStagedPdfPath(rawPath, cwd);
  if (staged) {
    allowed.add(staged);
    try {
      allowed.add(fs.realpathSync(staged));
    } catch { /* best effort */ }
  }
  return allowed.size > 0 ? allowed : null;
}

function extractTrustedReadMarkerPath(text, expectedAbsPaths, cwd) {
  if (typeof text !== "string" || !expectedAbsPaths || expectedAbsPaths.size === 0) return null;
  const m = TRUSTED_READ_MARKER_RE.exec(text);
  if (!m) return null;
  const markedAbs = resolveCandidatePath(m[1], cwd);
  if (!markedAbs || !expectedAbsPaths.has(markedAbs)) return null;
  return markedAbs;
}

function collectResponseStrings(value, out = []) {
  if (typeof value === "string") {
    out.push(value);
  } else if (Array.isArray(value)) {
    for (const item of value) collectResponseStrings(item, out);
  } else if (value && typeof value === "object") {
    for (const v of Object.values(value)) collectResponseStrings(v, out);
  }
  return out;
}

function collectPdfsFromText(
  text,
  cwd,
  { mentions = true, markers = false, tracker = null } = {}
) {
  const rawCandidates = [];
  if (mentions) rawCandidates.push(...extractPdfMentions(text));
  if (markers) rawCandidates.push(...extractMarkerPaths(text));
  const pdfs = [];
  const seen = new Set();
  const maxBytes = getMaxPdfBytes();
  for (const raw of rawCandidates) {
    const candidate = preparePdfCandidate(raw, cwd, maxBytes);
    if (!candidate || seen.has(candidate.absPath)) continue;
    seen.add(candidate.absPath);
    if (tracker && !tracker.reserve(candidate)) continue;
    const pdf = loadPdfFromExactPath(candidate.absPath, maxBytes);
    if (pdf) {
      pdfs.push(pdf);
    } else if (tracker) {
      tracker.release(candidate.absPath);
    }
  }
  return pdfs;
}

function hasPdfBlock(items, _api, pdf) {
  if (!Array.isArray(items)) return false;
  const dataUrl = `data:application/pdf;base64,${pdf.base64}`;
  return items.some((b) => {
    if (!b || typeof b !== "object") return false;
    if (b.type === "input_file" && b.file_data === dataUrl) return true;
    if (b.type === "file" && b.file?.file_data === dataUrl) return true;
    if (b.type === "document" && b.source?.media_type === "application/pdf" && b.source?.data === pdf.base64) return true;
    if (b.inlineData?.mimeType === "application/pdf" && b.inlineData?.data === pdf.base64) return true;
    return false;
  });
}

function base64DecodedLength(value) {
  const text = String(value || "");
  if (!text) return 0;
  const padding = text.endsWith("==") ? 2 : text.endsWith("=") ? 1 : 0;
  return Math.max(0, Math.floor((text.length * 3) / 4) - padding);
}

function scanExistingPdfBlocks(value) {
  const dataUrlPrefix = "data:application/pdf;base64,";
  let count = 0;
  let bytes = 0;
  const visit = (node) => {
    if (Array.isArray(node)) {
      for (const item of node) visit(item);
      return;
    }
    if (!node || typeof node !== "object") return;
    if (
      (node.type === "input_file" || node.type === "file") &&
      typeof (node.type === "file" ? node.file?.file_data : node.file_data) === "string"
    ) {
      const data = node.type === "file" ? node.file.file_data : node.file_data;
      if (data.startsWith(dataUrlPrefix)) {
        count += 1;
        bytes += base64DecodedLength(data.slice(dataUrlPrefix.length));
        return;
      }
    }
    if (
      node.type === "document" &&
      node.source?.media_type === "application/pdf" &&
      typeof node.source.data === "string"
    ) {
      count += 1;
      bytes += base64DecodedLength(node.source.data);
      return;
    }
    if (node.inlineData?.mimeType === "application/pdf" && typeof node.inlineData.data === "string") {
      count += 1;
      bytes += base64DecodedLength(node.inlineData.data);
      return;
    }
    for (const child of Object.values(node)) visit(child);
  };
  visit(value);
  return { count, bytes };
}

function createAttachmentTracker(payload = null) {
  const maxCount = getMaxPdfCount();
  const maxTotalBytes = getMaxTotalPdfBytes();
  const existing = scanExistingPdfBlocks(payload);
  const maxReservationCount = maxCount + existing.count;
  const maxReservationBytes = maxTotalBytes + existing.bytes;
  const seen = new Set();
  const reservations = new Map();
  let count = 0;
  let totalBytes = 0;
  let reservedBytes = 0;
  return {
    has(pdf) {
      return Boolean(pdf) && seen.has(pdf.base64);
    },
    markExisting(pdf) {
      if (pdf) seen.add(pdf.base64);
    },
    reserve(candidate) {
      if (!candidate) return false;
      if (reservations.has(candidate.absPath)) return true;
      if (count + reservations.size >= maxReservationCount) return false;
      if (totalBytes + reservedBytes + candidate.size > maxReservationBytes) return false;
      reservations.set(candidate.absPath, candidate.size);
      reservedBytes += candidate.size;
      return true;
    },
    release(absPath) {
      if (!reservations.has(absPath)) return;
      reservedBytes -= reservations.get(absPath) || 0;
      reservations.delete(absPath);
    },
    tryAttach(pdf, items, api) {
      if (!pdf) return false;
      this.release(pdf.absPath);
      if (seen.has(pdf.base64)) return false;
      if (hasPdfBlock(items, api, pdf)) {
        seen.add(pdf.base64);
        return false;
      }
      if (count >= maxCount || totalBytes + pdf.size > maxTotalBytes) return false;
      count += 1;
      totalBytes += pdf.size;
      seen.add(pdf.base64);
      return true;
    },
  };
}

export function attachPdfsToPayload(payload, api, cwd) {
  if (!payload || typeof payload !== "object") return undefined;
  const attachments = createAttachmentTracker(payload);

  // 1. OpenAI Responses API (Meta muse-ember-1.1 / muse-*, OpenAI Responses, Azure Responses)
  if (
    (api === "openai-responses" ||
      api === "azure-openai-responses" ||
      api === "openai-codex-responses") &&
    Array.isArray(payload.input)
  ) {
    const readPdfCalls = new Map();
    for (const item of payload.input) {
      if (item?.type === "function_call" && item.name === "read" && item.call_id) {
        const expected = resolveReadPdfPaths(item.arguments, cwd);
        if (expected) readPdfCalls.set(item.call_id, expected);
      }
    }

    let changed = false;
    const nextInput = payload.input.map((item) => {
      if (!item || typeof item !== "object") return item;

      if (item.role === "user") {
        const text =
          typeof item.content === "string"
            ? item.content
            : Array.isArray(item.content)
              ? item.content
                  .filter((c) => c?.type === "input_text" && typeof c.text === "string")
                  .map((c) => c.text)
                  .join("\n")
              : "";
        const pdfs = collectPdfsFromText(text, cwd, { mentions: true, markers: false, tracker: attachments });
        if (!pdfs.length) return item;
        const baseContent =
          typeof item.content === "string"
            ? [{ type: "input_text", text: item.content }]
            : Array.isArray(item.content)
              ? [...item.content]
              : [];
        let itemChanged = false;
        for (const pdf of pdfs) {
          if (!attachments.tryAttach(pdf, baseContent, api)) continue;
          baseContent.push(makeProviderPdfBlock(api, pdf));
          itemChanged = true;
        }
        if (!itemChanged) return item;
        changed = true;
        return { ...item, content: baseContent };
      }

      if (item.type === "function_call_output") {
        const expectedAbs = item.call_id ? readPdfCalls.get(item.call_id) : null;
        if (!expectedAbs) return item;
        const text =
          typeof item.output === "string"
            ? item.output
            : Array.isArray(item.output)
              ? item.output
                  .filter((c) => c?.type === "input_text" && typeof c.text === "string")
                  .map((c) => c.text)
                  .join("\n")
              : "";
        const markedAbs = extractTrustedReadMarkerPath(text, expectedAbs, cwd);
        const pdf = markedAbs ? loadPdfForAttachment(markedAbs, cwd, attachments) : null;
        if (!pdf) return item;
        const baseOutput =
          typeof item.output === "string"
            ? [{ type: "input_text", text: item.output }]
            : Array.isArray(item.output)
              ? [...item.output]
              : [];
        if (!attachments.tryAttach(pdf, baseOutput, api)) return item;
        baseOutput.push(makeProviderPdfBlock(api, pdf));
        changed = true;
        return { ...item, output: baseOutput };
      }

      return item;
    });
    return changed ? { ...payload, input: nextInput } : undefined;
  }

  // 2. Anthropic Messages API
  if (api === "anthropic-messages" && Array.isArray(payload.messages)) {
    const readPdfCalls = new Map();
    for (const msg of payload.messages) {
      if (msg?.role !== "assistant" || !Array.isArray(msg.content)) continue;
      for (const block of msg.content) {
        if (block?.type === "tool_use" && block.name === "read" && block.id) {
          const expected = resolveReadPdfPaths(block.input, cwd);
          if (expected) readPdfCalls.set(block.id, expected);
        }
      }
    }

    let changed = false;
    const nextMessages = payload.messages.map((msg) => {
      if (!msg || msg.role !== "user") return msg;
      if (typeof msg.content === "string") {
        const pdfs = collectPdfsFromText(msg.content, cwd, { mentions: true, markers: false, tracker: attachments }).filter((p) =>
          attachments.tryAttach(p, null, api)
        );
        if (!pdfs.length) return msg;
        changed = true;
        return {
          ...msg,
          content: [{ type: "text", text: msg.content }, ...pdfs.map((p) => makeProviderPdfBlock(api, p))],
        };
      }
      if (!Array.isArray(msg.content)) return msg;

      let msgChanged = false;
      const extraUserDocs = [];
      const nextContent = msg.content.map((block) => {
        if (!block || typeof block !== "object") return block;
        if (block.type === "text" && typeof block.text === "string") {
          for (const pdf of collectPdfsFromText(block.text, cwd, { mentions: true, markers: false, tracker: attachments })) {
            extraUserDocs.push(pdf);
          }
          return block;
        }
        if (block.type === "tool_result") {
          const expectedAbs = block.tool_use_id ? readPdfCalls.get(block.tool_use_id) : null;
          if (!expectedAbs) return block;
          const text =
            typeof block.content === "string"
              ? block.content
              : Array.isArray(block.content)
                ? block.content
                    .filter((c) => c?.type === "text" && typeof c.text === "string")
                    .map((c) => c.text)
                    .join("\n")
                : "";
          const markedAbs = extractTrustedReadMarkerPath(text, expectedAbs, cwd);
          const pdf = markedAbs ? loadPdfForAttachment(markedAbs, cwd, attachments) : null;
          if (!pdf) return block;
          const base =
            typeof block.content === "string"
              ? [{ type: "text", text: block.content }]
              : Array.isArray(block.content)
                ? [...block.content]
                : [];
          if (attachments.tryAttach(pdf, base, api)) {
            base.push(makeProviderPdfBlock(api, pdf));
            msgChanged = true;
            return { ...block, content: base };
          }
        }
        return block;
      });

      if (extraUserDocs.length) {
        for (const pdf of extraUserDocs) {
          if (!attachments.tryAttach(pdf, nextContent, api)) continue;
          nextContent.push(makeProviderPdfBlock(api, pdf));
          msgChanged = true;
        }
      }
      if (!msgChanged) return msg;
      changed = true;
      return { ...msg, content: nextContent };
    });
    return changed ? { ...payload, messages: nextMessages } : undefined;
  }

  // 3. Google Generative AI / Vertex
  if ((api === "google-generative-ai" || api === "google-vertex") && Array.isArray(payload.contents)) {
    const readPdfCallsById = new Map();
    const readPdfPaths = new Set();
    for (const turn of payload.contents) {
      if (!turn || turn.role !== "model" || !Array.isArray(turn.parts)) continue;
      for (const part of turn.parts) {
        const fc = part?.functionCall;
        if (fc?.name === "read") {
          const expected = resolveReadPdfPaths(fc.args, cwd);
          if (expected) {
            for (const p of expected) readPdfPaths.add(p);
            if (fc.id) readPdfCallsById.set(fc.id, expected);
          }
        }
      }
    }

    let changed = false;
    const nextContents = payload.contents.map((turn) => {
      if (!turn || !Array.isArray(turn.parts)) return turn;
      const pdfs = [];
      const seen = new Set();
      for (const part of turn.parts) {
        if (turn.role === "user" && typeof part?.text === "string") {
          for (const pdf of collectPdfsFromText(part.text, cwd, { mentions: true, markers: false, tracker: attachments })) {
            if (!seen.has(pdf.absPath)) {
              seen.add(pdf.absPath);
              pdfs.push(pdf);
            }
          }
        } else if (part?.functionResponse?.name === "read" && part.functionResponse.response) {
          const fr = part.functionResponse;
          const expectedById = fr.id ? readPdfCallsById.get(fr.id) : null;
          for (const str of collectResponseStrings(fr.response)) {
            const m = TRUSTED_READ_MARKER_RE.exec(str);
            if (!m) continue;
            const markedAbs = resolveCandidatePath(m[1], cwd);
            if (!markedAbs) continue;
            if (expectedById ? !expectedById.has(markedAbs) : !readPdfPaths.has(markedAbs)) continue;
            const pdf = loadPdfForAttachment(markedAbs, cwd, attachments);
            if (pdf && !seen.has(pdf.absPath)) {
              seen.add(pdf.absPath);
              pdfs.push(pdf);
            }
          }
        }
      }
      const toAdd = pdfs.filter((pdf) => attachments.tryAttach(pdf, turn.parts, api));
      if (!toAdd.length) return turn;
      changed = true;
      return { ...turn, parts: [...turn.parts, ...toAdd.map((p) => makeProviderPdfBlock(api, p))] };
    });
    return changed ? { ...payload, contents: nextContents } : undefined;
  }

  // 4. OpenAI Chat Completions
  if (api === "openai-completions" && Array.isArray(payload.messages)) {
    const readPdfCalls = new Map();
    for (const msg of payload.messages) {
      if (msg?.role !== "assistant" || !Array.isArray(msg.tool_calls)) continue;
      for (const tc of msg.tool_calls) {
        if (tc?.function?.name === "read" && tc.id) {
          const expected = resolveReadPdfPaths(tc.function.arguments, cwd);
          if (expected) readPdfCalls.set(tc.id, expected);
        }
      }
    }

    let changed = false;
    const nextMessages = [];
    const pendingToolPdfs = [];
    const flushToolPdfs = () => {
      if (!pendingToolPdfs.length) return;
      nextMessages.push(...pendingToolPdfs);
      pendingToolPdfs.length = 0;
    };
    for (const msg of payload.messages) {
      if (!msg || typeof msg !== "object") {
        flushToolPdfs();
        nextMessages.push(msg);
        continue;
      }
      if (msg.role === "tool") {
        nextMessages.push(msg);
        if (typeof msg.content === "string") {
          const expectedAbs = msg.tool_call_id ? readPdfCalls.get(msg.tool_call_id) : null;
          if (expectedAbs) {
            const markedAbs = extractTrustedReadMarkerPath(msg.content, expectedAbs, cwd);
            const pdf = markedAbs ? loadPdfForAttachment(markedAbs, cwd, attachments) : null;
            if (pdf && attachments.tryAttach(pdf, null, api)) {
              changed = true;
              pendingToolPdfs.push({
                role: "user",
                content: [
                  { type: "text", text: `Attached PDF from read tool: ${pdf.filename}` },
                  makeProviderPdfBlock(api, pdf),
                ],
              });
            }
          }
        }
        continue;
      }
      flushToolPdfs();
      if (msg.role === "user") {
        const text =
          typeof msg.content === "string"
            ? msg.content
            : Array.isArray(msg.content)
              ? msg.content
                  .filter((c) => c?.type === "text" && typeof c.text === "string")
                  .map((c) => c.text)
                  .join("\n")
              : "";
        const pdfs = collectPdfsFromText(text, cwd, { mentions: true, markers: false, tracker: attachments });
        if (!pdfs.length) {
          nextMessages.push(msg);
          continue;
        }
        const base =
          typeof msg.content === "string"
            ? [{ type: "text", text: msg.content }]
            : Array.isArray(msg.content)
              ? [...msg.content]
              : [];
        let msgChanged = false;
        for (const pdf of pdfs) {
          if (!attachments.tryAttach(pdf, base, api)) continue;
          base.push(makeProviderPdfBlock(api, pdf));
          msgChanged = true;
        }
        if (msgChanged) {
          changed = true;
          nextMessages.push({ ...msg, content: base });
        } else {
          nextMessages.push(msg);
        }
        continue;
      }
      nextMessages.push(msg);
    }
    flushToolPdfs();
    return changed ? { ...payload, messages: nextMessages } : undefined;
  }

  return undefined;
}

export function syncNativePdfSection(options, model) {
  if (!options || typeof options !== "object") return false;
  if (options.forceSystemPrompt !== undefined) return false;
  if (!options.sections || typeof options.sections !== "object") {
    options.sections = {};
  }
  if (supportsNativePdf(model)) {
    if (options.sections.native_pdf !== SYSTEM_NOTE) {
      options.sections.native_pdf = SYSTEM_NOTE;
      return true;
    }
    return false;
  }
  if (options.sections.native_pdf !== undefined) {
    delete options.sections.native_pdf;
    return true;
  }
  return false;
}

export default function nativePdfExtension(pi) {
  pi.on("before_agent_start", (event, ctx) => {
    syncNativePdfSection(event.systemPromptOptions, ctx.model);
    return undefined;
  });

  pi.on("tool_result", (event, ctx) => {
    if (event.toolName !== "read") return undefined;
    if (!supportsNativePdf(ctx.model)) return undefined;
    const rawPath = event.input?.path;
    if (typeof rawPath !== "string" || !rawPath.toLowerCase().endsWith(".pdf")) return undefined;

    if (event.isError) {
      // Only recover ENOENT for staged PDFs that were intentionally diverted out of cwd.
      const directPath = resolveCandidatePath(rawPath, ctx.cwd);
      if (directPath && fs.existsSync(directPath)) return undefined;
      const stageRoot = getPdfStageRoot();
      const stagedPath = resolveStagedPdfPath(rawPath, ctx.cwd, stageRoot);
      if (!stagedPath) return undefined;
      const bucketDir = path.join(stageRoot, getCwdStageBucket(ctx.cwd || process.cwd()));
      const pdf = loadPdfFromExactPath(stagedPath, getMaxPdfBytes(), bucketDir);
      if (!pdf) return undefined;
      const sizeKb = Math.max(1, Math.round(pdf.size / 1024));
      return {
        isError: false,
        content: [
          {
            type: "text",
            text: `[native-pdf: ${pdf.absPath}]\nPDF "${pdf.filename}" (${sizeKb} KB) is attached natively to your model input. Inspect its pages, text, tables, and visuals directly without running Python or shell PDF parsers.`,
          },
        ],
      };
    }

    const pdf = loadPdfFile(rawPath, ctx.cwd);
    if (!pdf) return undefined;
    const sizeKb = Math.max(1, Math.round(pdf.size / 1024));
    return {
      content: [
        {
          type: "text",
          text: `[native-pdf: ${pdf.absPath}]\nPDF "${pdf.filename}" (${sizeKb} KB) is attached natively to your model input. Inspect its pages, text, tables, and visuals directly without running Python or shell PDF parsers.`,
        },
      ],
    };
  });

  pi.on("before_provider_request", (event, ctx) => {
    if (!supportsNativePdf(ctx.model)) return undefined;
    return attachPdfsToPayload(event.payload, ctx.model.api, ctx.cwd);
  });
}
