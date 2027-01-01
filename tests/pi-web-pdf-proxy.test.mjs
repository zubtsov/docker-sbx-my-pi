import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  createPdfProxyServer,
  decodeApiFilesPath,
  findStagedPdfForVirtualPath,
  sanitizeRelativeUploadPath,
  stagePdfBuffer,
} from "../pi-web-pdf-proxy.mjs";

function tempDir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-web-pdf-proxy-test-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

async function listen(server) {
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });
  const addr = server.address();
  return typeof addr === "object" && addr ? addr.port : 0;
}

async function close(server) {
  server.closeAllConnections?.();
  await new Promise((resolve) => server.close(() => resolve()));
}

test("path helpers reject traversal and decode API file paths", () => {
  assert.equal(sanitizeRelativeUploadPath("docs/file.pdf"), "docs/file.pdf");
  assert.equal(sanitizeRelativeUploadPath("..report.pdf"), "..report.pdf");
  assert.equal(sanitizeRelativeUploadPath("../file.pdf"), null);
  assert.equal(sanitizeRelativeUploadPath("a/../file.pdf"), null);
  assert.equal(sanitizeRelativeUploadPath("a\\..\\file.pdf"), null);
  assert.equal(decodeApiFilesPath("/api/files/%2Ftmp%2Fws%2Fdoc.pdf"), "/tmp/ws/doc.pdf");
  assert.equal(decodeApiFilesPath("/api/files/C:%2Fwork%2Fdoc.pdf"), "C:/work/doc.pdf");
  assert.equal(decodeApiFilesPath("/api/files/ws/..%2fsecret/x.pdf"), null);
  assert.equal(decodeApiFilesPath("/api/files/%2e%2e%2fsecret%2fx.pdf"), null);
  assert.equal(decodeApiFilesPath("/api/files/a%2f..%2f..%2fx.pdf"), null);
  assert.equal(decodeApiFilesPath("/api/files/ws%5c..%5csecret%5cx.pdf"), null);
  assert.equal(decodeApiFilesPath("/api/files/ws%00/x.pdf"), null);
});

test("stagePdfBuffer keeps files outside the workspace and enforces traversal guards", (t) => {
  const root = tempDir(t);
  const workspace = path.join(root, "workspace");
  const stageRoot = path.join(root, "stage");
  fs.mkdirSync(workspace);
  const staged = stagePdfBuffer(workspace, "docs/chat.pdf", Buffer.from("%PDF-1.4 test"), stageRoot);
  assert.ok(fs.existsSync(staged));
  assert.equal(fs.existsSync(path.join(workspace, "docs", "chat.pdf")), false);
  const found = findStagedPdfForVirtualPath(path.join(workspace, "docs", "chat.pdf"), stageRoot);
  assert.ok(found && found.absPath.toLowerCase().endsWith("chat.pdf"));
  const dotStaged = stagePdfBuffer(workspace, "..report.pdf", Buffer.from("%PDF-1.4 test"), stageRoot);
  assert.ok(fs.existsSync(dotStaged));
  assert.throws(
    () => stagePdfBuffer(workspace, "../escape.pdf", Buffer.from("%PDF-1.4"), stageRoot),
    /Invalid PDF upload path/
  );
});

test("proxy rejects malformed upload paths instead of forwarding multipart bodies", async (t) => {
  const root = tempDir(t);
  const stageRoot = path.join(root, "stage");
  const upstreamRequests = [];
  const upstream = http.createServer((req, res) => {
    upstreamRequests.push({ method: req.method, url: req.url });
    res.writeHead(200, { "content-type": "application/json" });
    res.end("{}");
  });
  const upstreamPort = await listen(upstream);
  const proxy = createPdfProxyServer({ upstreamHost: "127.0.0.1", upstreamPort, stageRoot });
  const proxyPort = await listen(proxy);
  t.after(async () => {
    await close(proxy);
    await close(upstream);
  });
  const form = new FormData();
  form.append("files", new Blob([Buffer.from("%PDF-1.4 secret")], { type: "application/pdf" }), "a.pdf");
  form.append("paths", "a.pdf");
  const res = await fetch(
    `http://127.0.0.1:${proxyPort}/api/files/${encodeURIComponent("../secret")}?type=upload&conflict=skip`,
    { method: "POST", body: form }
  );
  assert.equal(res.status, 400);
  assert.equal(upstreamRequests.length, 0);
});

test("proxy rejects malformed multipart uploads instead of forwarding them", async (t) => {
  const root = tempDir(t);
  const workspace = path.join(root, "workspace");
  const stageRoot = path.join(root, "stage");
  fs.mkdirSync(workspace);
  const upstreamRequests = [];
  const upstream = http.createServer((req, res) => {
    upstreamRequests.push({ method: req.method, url: req.url });
    res.writeHead(200, { "content-type": "application/json" });
    res.end("{}");
  });
  const upstreamPort = await listen(upstream);
  const proxy = createPdfProxyServer({ upstreamHost: "127.0.0.1", upstreamPort, stageRoot });
  const proxyPort = await listen(proxy);
  t.after(async () => {
    await close(proxy);
    await close(upstream);
  });
  const res = await fetch(
    `http://127.0.0.1:${proxyPort}/api/files/${encodeURIComponent(workspace)}?type=upload&conflict=skip`,
    {
      method: "POST",
      headers: { "content-type": "multipart/form-data; boundary=broken" },
      body: "not-multipart",
    }
  );
  assert.equal(res.status, 400);
  assert.equal(
    upstreamRequests.some((r) => r.method === "POST" && !r.url.includes("upload-check")),
    false
  );
});

test("proxy preflight rejects unauthorized uploads with a non-empty upload-check", async (t) => {
  const root = tempDir(t);
  const workspace = path.join(root, "workspace");
  const stageRoot = path.join(root, "stage");
  fs.mkdirSync(workspace);
  const upstreamRequests = [];
  const upstream = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      upstreamRequests.push({
        method: req.method,
        url: req.url,
        body: Buffer.concat(chunks).toString("utf8"),
      });
      const body = JSON.stringify({ error: "Unauthorized" });
      res.writeHead(401, { "content-type": "application/json" });
      res.end(body);
    });
  });
  const upstreamPort = await listen(upstream);
  const proxy = createPdfProxyServer({ upstreamHost: "127.0.0.1", upstreamPort, stageRoot });
  const proxyPort = await listen(proxy);
  t.after(async () => {
    await close(proxy);
    await close(upstream);
  });
  const form = new FormData();
  form.append("files", new Blob([Buffer.from("%PDF-1.4 secret")], { type: "application/pdf" }), "a.pdf");
  form.append("paths", "a.pdf");
  const res = await fetch(
    `http://127.0.0.1:${proxyPort}/api/files/${encodeURIComponent(workspace)}?type=upload&conflict=skip`,
    { method: "POST", body: form }
  );
  assert.equal(res.status, 401);
  assert.equal(upstreamRequests.length, 1);
  assert.match(upstreamRequests[0].url, /type=upload-check/);
  const sent = JSON.parse(upstreamRequests[0].body);
  assert.ok(Array.isArray(sent.paths) && sent.paths.length > 0);
});

test("proxy upload interception stages PDFs and serves meta/read fallbacks after upstream 404", async (t) => {
  const root = tempDir(t);
  const workspace = path.join(root, "workspace");
  const stageRoot = path.join(root, "stage");
  fs.mkdirSync(workspace);
  const upstreamRequests = [];
  const upstream = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      upstreamRequests.push({
        method: req.method,
        url: req.url,
        body: Buffer.concat(chunks).toString("utf8"),
      });
      if (req.method === "POST" && req.url.includes("type=upload-check")) {
        const body = JSON.stringify({ conflicts: [], nonReplaceable: [] });
        res.writeHead(200, {
          "content-type": "application/json",
          "content-length": String(body.length),
        });
        res.end(body);
        return;
      }
      const body = JSON.stringify({ error: "Not found" });
      res.writeHead(404, {
        "content-type": "application/json",
        "content-length": String(body.length),
      });
      res.end(body);
    });
  });
  const upstreamPort = await listen(upstream);
  const proxy = createPdfProxyServer({ upstreamHost: "127.0.0.1", upstreamPort, stageRoot });
  const proxyPort = await listen(proxy);
  t.after(async () => {
    await close(proxy);
    await close(upstream);
  });

  const base = `http://127.0.0.1:${proxyPort}`;
  const form = new FormData();
  form.append(
    "files",
    new Blob([Buffer.from("%PDF-1.4 chat payload")], { type: "application/pdf" }),
    "chat.pdf"
  );
  form.append("paths", "chat.pdf");
  const uploadRes = await fetch(
    `${base}/api/files/${encodeURIComponent(workspace)}?type=upload&conflict=skip`,
    { method: "POST", body: form }
  );
  assert.equal(uploadRes.status, 200);
  assert.deepEqual(await uploadRes.json(), { uploaded: ["chat.pdf"], skipped: [], errors: [] });
  assert.equal(fs.existsSync(path.join(workspace, "chat.pdf")), false);
  const checkBodies = upstreamRequests
    .filter((r) => r.method === "POST" && r.url.includes("type=upload-check"))
    .map((r) => r.body);
  assert.equal(checkBodies.length, 2);
  assert.ok(checkBodies.some((body) => body.includes("chat.pdf")));
  assert.equal(
    upstreamRequests.some((r) => r.method === "POST" && r.url.includes("type=upload&conflict=skip")),
    false
  );

  const virtualPath = path.join(workspace, "chat.pdf");
  const metaRes = await fetch(`${base}/api/files/${encodeURIComponent(virtualPath)}?type=meta`);
  assert.equal(metaRes.status, 200);
  const meta = await metaRes.json();
  assert.equal(meta.previewKind, "pdf");
  assert.equal(meta.mime, "application/pdf");
  assert.equal(meta.size, Buffer.byteLength("%PDF-1.4 chat payload"));

  const readRes = await fetch(`${base}/api/files/${encodeURIComponent(virtualPath)}?type=read`);
  assert.equal(readRes.status, 200);
  assert.equal(Buffer.from(await readRes.arrayBuffer()).toString("utf8"), "%PDF-1.4 chat payload");
});
