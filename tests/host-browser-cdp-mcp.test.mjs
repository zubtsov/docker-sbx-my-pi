import assert from "node:assert/strict";
import test from "node:test";

import {
  ClickPacer,
  buildJsSettleFunction,
  decodeChunked,
  isAllowedCdpHttpPath,
  isAllowedCdpWsPath,
  parseArgs,
  shouldWaitForJsSettle,
} from "../host-browser-cdp-mcp.mjs";

test("decodeChunked ignores terminator bytes inside chunk data and waits for complete chunks", () => {
  const payload = Buffer.from("\r\n0\r\n\r\n", "utf8");
  const encoded = Buffer.concat([
    Buffer.from(`${payload.length.toString(16)}\r\n`, "ascii"),
    payload,
    Buffer.from("\r\n0\r\n\r\n", "ascii"),
  ]);
  const decoded = decodeChunked(encoded);
  assert.equal(decoded.complete, true);
  assert.deepEqual(decoded.body, payload);

  const partial = decodeChunked(encoded.subarray(0, 12));
  assert.equal(partial.complete, false);
});

test("CDP path allowlists and CLI validation reject unsafe values", () => {
  assert.equal(isAllowedCdpHttpPath("/json/version"), true);
  assert.equal(isAllowedCdpHttpPath("/json?x=1"), true);
  assert.equal(isAllowedCdpHttpPath("/json/../version"), false);
  assert.equal(isAllowedCdpHttpPath("/json//version"), false);
  assert.equal(isAllowedCdpHttpPath("/devtools/browser/1"), false);
  assert.equal(isAllowedCdpHttpPath("/json/version\r\nX: y"), false);
  assert.equal(isAllowedCdpWsPath("/devtools/browser/abc"), true);
  assert.equal(isAllowedCdpWsPath("/json/version"), false);

  const cfg = parseArgs([
    "--host-cdp-port",
    "9333",
    "--click-delay-min",
    "0.5",
    "--click-delay-max",
    "1.5",
    "--package",
    "chrome-devtools-mcp@1.2.3",
  ]);
  assert.equal(cfg.hostCdpPort, 9333);
  assert.equal(cfg.clickDelayMin, 0.5);
  assert.equal(cfg.clickDelayMax, 1.5);
  assert.equal(cfg.packageSpec, "chrome-devtools-mcp@1.2.3");
  assert.throws(() => parseArgs(["--host-cdp-host", "evil.example"]), /Invalid --host-cdp-host/);
  assert.throws(() => parseArgs(["--package", "malicious-package"]), /Invalid --package/);
  assert.throws(
    () => parseArgs(["--click-delay-min", "2", "--click-delay-max", "1"]),
    /Invalid --click-delay-max/
  );
});

test("ClickPacer rate-limits clicks/navigation and clears closed page state", () => {
  const pacer = new ClickPacer(1, 1);
  assert.equal(pacer.shouldRateLimit("click", {}), true);
  assert.equal(pacer.shouldRateLimit("navigate_page", { type: "back" }), false);
  assert.equal(pacer.shouldRateLimit("navigate_page", { type: "url" }), true);
  assert.equal(pacer.shouldRateLimit("new_page", { url: "about:blank" }), false);
  assert.equal(pacer.shouldRateLimit("new_page", { url: "https://example.com" }), true);

  pacer.selectedPageId = 2;
  pacer.pageOrigins.set(2, "https://example.test");
  pacer.pageOrigins.set(3, "https://example.test");
  pacer.lastActionAt.set("https://example.test", 123);
  pacer.beforeCall("close_page", { pageId: 2 });
  assert.equal(pacer.selectedPageId, null);
  assert.equal(pacer.pageOrigins.has(2), false);
  assert.equal(pacer.lastActionAt.has("https://example.test"), true);
  pacer.beforeCall("close_page", { pageId: 3 });
  assert.equal(pacer.pageOrigins.has(3), false);
  assert.equal(pacer.lastActionAt.has("https://example.test"), false);
});

test("ClickPacer parses titled page lists and prefers structured page metadata", () => {
  const pacer = new ClickPacer(1, 1);
  pacer.updatePagesFromResult({
    content: [
      {
        type: "text",
        text: [
          "## Pages",
          "0: Example Domain (https://example.com/) [selected]",
          "1: Another Page (https://other.test/x) isolatedContext=ctx",
        ].join("\n"),
      },
    ],
  });
  assert.equal(pacer.selectedPageId, 0);
  assert.equal(pacer.pageOrigins.get(0), "https://example.com");
  assert.equal(pacer.pageOrigins.get(1), "https://other.test");

  pacer.updatePagesFromResult({
    content: [{ type: "text", text: "## Pages\n2: ignored (https://wrong.test/)" }],
    structuredContent: {
      pages: [{ id: 2, title: "Real", url: "https://real.test/path", selected: true }],
    },
  });
  assert.equal(pacer.selectedPageId, 2);
  assert.equal(pacer.pageOrigins.get(2), "https://real.test");
  assert.equal(pacer.pageOrigins.has(0), false);
});

test("JS settle predicates and function generation respect limits", () => {
  const cfg = { jsWaitTimeout: 5 };
  assert.equal(shouldWaitForJsSettle("press_key", { key: "Enter" }, { isError: false }, cfg), true);
  assert.equal(shouldWaitForJsSettle("press_key", { key: "a" }, { isError: false }, cfg), false);
  assert.equal(
    shouldWaitForJsSettle("navigate_page", { url: "about:blank" }, { isError: false }, cfg),
    false
  );
  assert.equal(shouldWaitForJsSettle("click", {}, { isError: true }, cfg), false);
  const fn = buildJsSettleFunction(10, 100);
  assert.match(fn, /const maxWaitMs = 100;/);
  assert.match(fn, /const quietMs = 100;/);
});
