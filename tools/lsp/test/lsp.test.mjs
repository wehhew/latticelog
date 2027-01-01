/**
 * End-to-end JSON-RPC 2.0 stdio LSP protocol tests, adversarial red-team
 * regression tests, mock VS Code extension host tests, and OPC `.vsix`
 * integrity tests for `tools/lsp/` and `editors/vscode/` (Issue #101).
 */

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import Module from "node:module";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..", "..", "..");
const LSP_SERVER_MJS = path.join(REPO_ROOT, "tools", "lsp", "dist", "server.mjs");
const VSCODE_EXT_CJS = path.join(REPO_ROOT, "editors", "vscode", "dist", "extension.cjs");

function encodeFrame(msg) {
  const body = Buffer.from(JSON.stringify(msg), "utf8");
  const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, "utf8");
  return Buffer.concat([header, body]);
}

class StdioLspClient {
  constructor(serverPath) {
    this.proc = spawn(process.execPath, [serverPath], {
      cwd: REPO_ROOT,
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.buf = Buffer.alloc(0);
    this.messages = [];
    this.waiters = [];
    this.stderr = "";

    this.proc.stderr.on("data", (chunk) => {
      this.stderr += chunk.toString("utf8");
    });
    this.proc.stdout.on("data", (chunk) => {
      this.buf = Buffer.concat([this.buf, chunk]);
      while (true) {
        const sep = this.buf.indexOf("\r\n\r\n");
        if (sep < 0) break;
        const header = this.buf.subarray(0, sep).toString("utf8");
        const m = /content-length:\s*(\d+)/i.exec(header);
        assert.ok(m, `Missing Content-Length header: ${header}`);
        const len = Number.parseInt(m[1], 10);
        const total = sep + 4 + len;
        if (this.buf.length < total) break;
        const body = this.buf.subarray(sep + 4, total).toString("utf8");
        this.buf = this.buf.subarray(total);
        const msg = JSON.parse(body);
        this.messages.push(msg);
        for (let i = this.waiters.length - 1; i >= 0; i -= 1) {
          const w = this.waiters[i];
          if (w.pred(msg)) {
            this.waiters.splice(i, 1);
            clearTimeout(w.timer);
            w.resolve(msg);
          }
        }
      }
    });
  }

  send(msg) {
    this.proc.stdin.write(encodeFrame(msg));
  }

  sendRaw(buf) {
    this.proc.stdin.write(buf);
  }

  waitFor(pred, label = "message", timeoutMs = 10_000) {
    const idx = this.messages.findIndex(pred);
    if (idx >= 0) {
      return Promise.resolve(this.messages.splice(idx, 1)[0]);
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error(`Timed out waiting for ${label} (stderr=${this.stderr})`));
      }, timeoutMs);
      this.waiters.push({
        pred: (msg) => {
          if (!pred(msg)) return false;
          const pos = this.messages.indexOf(msg);
          if (pos >= 0) this.messages.splice(pos, 1);
          return true;
        },
        resolve,
        timer,
      });
    });
  }

  async request(id, method, params) {
    this.send({ jsonrpc: "2.0", id, method, params });
    return this.waitFor((m) => m.id === id, `response id=${id} (${method})`);
  }

  async closeCleanly(shutdownId = 9999) {
    const res = await this.request(shutdownId, "shutdown", null);
    assert.equal(res.result, null);
    this.send({ jsonrpc: "2.0", method: "exit" });
    const code = await new Promise((resolve) => this.proc.once("exit", resolve));
    assert.equal(code, 0, `LSP server exited with ${code} (stderr=${this.stderr})`);
  }
}

test("stdio JSON-RPC LSP E2E: live E001-E019 diagnostics, UTF-16 emoji 0-drift, comment-aware scanner, last-known-good retention, hover, completion (51 builtins), definition, range-filtered codeAction, and -32601 MethodNotFound", async () => {
  const t0 = performance.now();
  const client = new StdioLspClient(LSP_SERVER_MJS);
  try {
    // 1. Initialize & capabilities
    const initResp = await client.request(1, "initialize", {
      processId: process.pid,
      rootUri: null,
      capabilities: {},
    });
    const coldMs = performance.now() - t0;
    assert.equal(initResp.result.capabilities.positionEncoding, "utf-16");
    assert.equal(initResp.result.capabilities.hoverProvider, true);
    assert.equal(initResp.result.capabilities.definitionProvider, true);
    assert.deepEqual(initResp.result.capabilities.completionProvider.triggerCharacters, [":", "("]);
    assert.ok(initResp.result.capabilities.codeActionProvider);
    assert.ok(coldMs < 5000, `Unexpected slow cold start: ${coldMs}ms`);
    client.send({ jsonrpc: "2.0", method: "initialized", params: {} });

    // 2. Valid program with comments & strings containing fake `rel`/`lat` declarations
    const uri = "file:///workspace/graph.dl";
    const validSrc = [
      '// rel FakeComment(x: Int).',
      '/* lat FakeBlock(k: Str; v: Max<Int>). */',
      'rel Label(txt: Str).',
      'Label("rel FakeString(x: Int).").',
      'rel Edge(src: Str, dst: Str, weight: Int).',
      'lat Dist(node: Str; d: Min<Int>).',
      'lat FloatDist(node: Str; fd: Min<Float>).',
      'lat ConstStr(node: Str; cs: Flat<Str>).',
      '@rule("base")',
      'Dist(x; 0) :- Edge(x, _, _).',
      '@rule("step")',
      'Dist(y; d + w) :- Dist(x; d), Edge(x, y, w).',
    ].join("\n");

    const openDiagP = client.waitFor(
      (m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === uri,
      "didOpen publishDiagnostics",
    );
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: {
        textDocument: { uri, languageId: "latticelog", version: 1, text: validSrc },
      },
    });
    const openDiag = await openDiagP;
    assert.deepEqual(openDiag.params.diagnostics, []);

    // 3. Hover on `Dist` (line 9, col 1) -> shows lattice schema & stratum info
    const hoverDist = await client.request(2, "textDocument/hover", {
      textDocument: { uri },
      position: { line: 9, character: 1 },
    });
    assert.ok(hoverDist.result);
    assert.match(hoverDist.result.contents.value, /lat Dist\(node: Str; d: Min<Int>\)\./);
    assert.match(hoverDist.result.contents.value, /recursive/);

    // M7: Hover on `Min<Float>` and `Flat<Str>` shows exact parameterized lattice, NOT Min<Int>/Flat<Int>
    const hoverMinFloat = await client.request(201, "textDocument/hover", {
      textDocument: { uri },
      position: { line: 6, character: 29 },
    });
    assert.ok(hoverMinFloat.result);
    assert.match(hoverMinFloat.result.contents.value, /Min<Float>/);
    assert.doesNotMatch(hoverMinFloat.result.contents.value, /Min<Int>/);

    const hoverFlatStr = await client.request(202, "textDocument/hover", {
      textDocument: { uri },
      position: { line: 7, character: 28 },
    });
    assert.ok(hoverFlatStr.result);
    assert.match(hoverFlatStr.result.contents.value, /Flat<Str>/);
    assert.doesNotMatch(hoverFlatStr.result.contents.value, /Flat<Int>/);

    // M7: Hover on column `weight` in `rel Edge(src: Str, dst: Str, weight: Int).`
    const hoverCol = await client.request(203, "textDocument/hover", {
      textDocument: { uri },
      position: { line: 4, character: 30 },
    });
    assert.ok(hoverCol.result);
    assert.match(hoverCol.result.contents.value, /Edge\.weight: Int/);

    // 4. Go-to-definition on `Edge` at line 9 -> jumps to line 4 (`rel Edge`), NEVER comments/strings!
    const defEdge = await client.request(3, "textDocument/definition", {
      textDocument: { uri },
      position: { line: 9, character: 15 },
    });
    assert.ok(defEdge.result);
    assert.equal(defEdge.result.uri, uri);
    assert.equal(defEdge.result.range.start.line, 4);
    assert.equal(defEdge.result.range.start.character, 4);

    // Go-to-definition on fake decl inside comment or string returns null
    const defFakeComment = await client.request(4, "textDocument/definition", {
      textDocument: { uri },
      position: { line: 0, character: 8 },
    });
    assert.equal(defFakeComment.result, null);
    const defFakeStr = await client.request(5, "textDocument/definition", {
      textDocument: { uri },
      position: { line: 3, character: 12 },
    });
    assert.equal(defFakeStr.result, null);

    // 5. Completion includes declared relations, columns, all 51 builtins, and lattice kinds,
    //    and does NOT include commented-out `FakeComment`/`FakeBlock`/`FakeString`
    const compResp = await client.request(6, "textDocument/completion", {
      textDocument: { uri },
      position: { line: 9, character: 0 },
    });
    const labels = new Set(compResp.result.map((i) => i.label));
    for (const expected of [
      "Edge",
      "Dist",
      "src",
      "weight",
      "iv_meet",
      "parse_int",
      "str_split_set",
      "is_subset",
      "Min<Int>",
      "SetUnion",
      "Interval",
      "@rule",
    ]) {
      assert.ok(labels.has(expected), `completion missing ${expected}`);
    }
    assert.equal(labels.has("FakeComment"), false);
    assert.equal(labels.has("FakeBlock"), false);
    assert.equal(labels.has("FakeString"), false);
    const fnItems = compResp.result.filter((i) => i.kind === 3);
    assert.equal(fnItems.length, 51, "completion must expose all 51 built-in functions");

    // 6. Mid-edit syntax error (broken line appended): diagnostics fire AND last-known-good
    //    PlanSummary is RETAINED so hover & completion on `Dist` still work!
    const midEditDiagP = client.waitFor(
      (m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === uri,
      "didChange mid-edit diagnostics",
    );
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didChange",
      params: {
        textDocument: { uri, version: 2 },
        contentChanges: [
          {
            range: { start: { line: 11, character: 44 }, end: { line: 11, character: 44 } },
            text: "\nDist(z; ",
          },
        ],
      },
    });
    const midEditDiag = await midEditDiagP;
    assert.ok(midEditDiag.params.diagnostics.length >= 1, "expected syntax diagnostic mid-edit");

    const hoverRetained = await client.request(7, "textDocument/hover", {
      textDocument: { uri },
      position: { line: 9, character: 1 },
    });
    assert.ok(hoverRetained.result, "last-known-good PlanSummary must keep hover alive during syntax error");
    assert.match(hoverRetained.result.contents.value, /lat Dist\(node: Str; d: Min<Int>\)\./);

    const compRetained = await client.request(8, "textDocument/completion", {
      textDocument: { uri },
      position: { line: 12, character: 8 },
    });
    assert.ok(
      compRetained.result.some((i) => i.label === "Edge" && i.detail?.includes("weight: Int")),
      "last-known-good PlanSummary must keep relation schema completions alive during syntax error",
    );

    // 7. UTF-16 astral emoji 0-drift test (`🚀` is 2 UTF-16 code units, 4 UTF-8 bytes, 1 code point)
    const emojiUri = "file:///workspace/emoji.dl";
    const emojiSrc = [
      'rel Msg(s: Str).',
      'Msg("🚀🔥🎯"). BadRel("x").',
    ].join("\n");
    const expectedCol = emojiSrc.split("\n")[1].indexOf("BadRel");
    assert.equal(expectedCol, 15);
    const emojiDiagP = client.waitFor(
      (m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === emojiUri,
      "emoji diagnostics",
    );
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: {
        textDocument: { uri: emojiUri, languageId: "latticelog", version: 1, text: emojiSrc },
      },
    });
    const emojiDiag = await emojiDiagP;
    const badRelDiag = emojiDiag.params.diagnostics.find((d) => d.code === "E005");
    assert.ok(badRelDiag, `expected E005 on BadRel, got ${JSON.stringify(emojiDiag.params.diagnostics)}`);
    assert.equal(badRelDiag.range.start.line, 1);
    assert.equal(badRelDiag.range.start.character, expectedCol);

    // 8. Range-filtered, token-safe codeAction + M1 context.only filtering
    const fixUri = "file:///workspace/fix.dl";
    const fixSrc = [
      'rel A(name: String).',
      'rel Note(msg: Str).',
      'Note("String literal must stay intact").',
      'MissingRel(x, y) :- Note(x), Note(y).',
    ].join("\n");
    const fixDiagP = client.waitFor(
      (m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === fixUri,
      "fix.dl diagnostics",
    );
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: {
        textDocument: { uri: fixUri, languageId: "latticelog", version: 1, text: fixSrc },
      },
    });
    const fixDiag = await fixDiagP;
    assert.ok(fixDiag.params.diagnostics.length >= 1);

    // Request codeAction on line 2 (the valid string literal line): MUST return []
    const noActionResp = await client.request(9, "textDocument/codeAction", {
      textDocument: { uri: fixUri },
      range: { start: { line: 2, character: 0 }, end: { line: 2, character: 20 } },
      context: { diagnostics: [] },
    });
    assert.deepEqual(noActionResp.result, [], "codeAction must filter strictly to requested range");

    // M1: Request codeAction on line 0 with context.only: ["refactor"] MUST return []
    const refactorOnlyResp = await client.request(901, "textDocument/codeAction", {
      textDocument: { uri: fixUri },
      range: { start: { line: 0, character: 12 }, end: { line: 0, character: 18 } },
      context: { diagnostics: [], only: ["refactor"] },
    });
    assert.deepEqual(refactorOnlyResp.result, [], "context.only=['refactor'] must exclude quickfix actions");

    // Request codeAction on line 0 (`String` typo) with only: ["quickfix"]: replaces ONLY token `String`
    const strFixResp = await client.request(10, "textDocument/codeAction", {
      textDocument: { uri: fixUri },
      range: { start: { line: 0, character: 12 }, end: { line: 0, character: 18 } },
      context: { diagnostics: [], only: ["quickfix"] },
    });
    const strFix = strFixResp.result.find((a) => a.title.includes("Str"));
    assert.ok(strFix, `expected String -> Str quickfix, got ${JSON.stringify(strFixResp.result)}`);
    const edits = strFix.edit.changes[fixUri];
    assert.equal(edits.length, 1);
    assert.deepEqual(edits[0].range, {
      start: { line: 0, character: 12 },
      end: { line: 0, character: 18 },
    });
    assert.equal(edits[0].newText, "Str");

    // Apply the String -> Str edit and request E005 codeAction for `MissingRel(x, y)`
    const fixSrc2 = fixSrc.replace("name: String", "name: Str");
    const fix2DiagP = client.waitFor(
      (m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === fixUri,
      "fix.dl E005 diagnostics",
    );
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didChange",
      params: {
        textDocument: { uri: fixUri, version: 2 },
        contentChanges: [{ text: fixSrc2 }],
      },
    });
    const fix2Diag = await fix2DiagP;
    const e005Diag = fix2Diag.params.diagnostics.find((d) => d.code === "E005");
    assert.ok(e005Diag, `expected E005 diagnostic, got ${JSON.stringify(fix2Diag.params.diagnostics)}`);
    const declFixResp = await client.request(11, "textDocument/codeAction", {
      textDocument: { uri: fixUri },
      range: e005Diag.range,
      context: { diagnostics: [e005Diag] },
    });
    const declFix = declFixResp.result.find((a) => a.title.includes("MissingRel"));
    assert.ok(declFix, `expected E005 declaration quickfix, got ${JSON.stringify(declFixResp.result)}`);
    assert.equal(declFix.edit.changes[fixUri][0].newText, "rel MissingRel(c0: Any, c1: Any).\n");

    // 9. Unsupported request returns JSON-RPC -32601 MethodNotFound (never hangs or crashes)
    const unkResp = await client.request(12, "textDocument/nonexistentMethod", {});
    assert.equal(unkResp.error.code, -32601);
    assert.match(unkResp.error.message, /Method not found/);

    // Unknown notification is ignored and server keeps responding
    client.send({ jsonrpc: "2.0", method: "$/unknownNotification", params: {} });

    // 10. didClose clears diagnostics cleanly
    const closeDiagP = client.waitFor(
      (m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === uri,
      "didClose clear diagnostics",
    );
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didClose",
      params: { textDocument: { uri } },
    });
    const closeDiag = await closeDiagP;
    assert.deepEqual(closeDiag.params.diagnostics, []);

    await client.closeCleanly(13);
  } finally {
    if (client.proc.exitCode === null) {
      client.proc.kill();
    }
  }
});

test("adversarial LSP regressions: C1 non-corrupting quick-fix, M2/M3 protocol & framing hardening, M5 CR lines, M6 scanner resilience, Minor #5/#9", async () => {
  const client = new StdioLspClient(LSP_SERVER_MJS);
  try {
    await client.request(1, "initialize", { processId: process.pid, rootUri: null, capabilities: {} });

    // C1-a: E009 duplicate decl with column named `str` MUST NOT suggest `Replace str with Str`
    const c1aUri = "file:///workspace/c1a.dl";
    const c1aDiagP = client.waitFor((m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === c1aUri);
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: c1aUri, languageId: "latticelog", version: 1, text: "rel A(str: Int).\nrel A(str: Int).\n" } },
    });
    await c1aDiagP;
    const c1aActs = await client.request(2, "textDocument/codeAction", {
      textDocument: { uri: c1aUri },
      range: { start: { line: 1, character: 6 }, end: { line: 1, character: 9 } },
      context: { diagnostics: [] },
    });
    assert.deepEqual(c1aActs.result, [], "E009 on column `str` must never suggest type typo quick-fix");

    // C1-b: E002 unbound var `int` MUST NOT suggest `Replace int with Int`
    const c1bUri = "file:///workspace/c1b.dl";
    const c1bDiagP = client.waitFor((m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === c1bUri);
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: c1bUri, languageId: "latticelog", version: 1, text: "rel Out(x: Int).\nOut(int) :- Out(y).\n" } },
    });
    await c1bDiagP;
    const c1bActs = await client.request(3, "textDocument/codeAction", {
      textDocument: { uri: c1bUri },
      range: { start: { line: 1, character: 0 }, end: { line: 1, character: 19 } },
      context: { diagnostics: [] },
    });
    assert.deepEqual(c1bActs.result, [], "E002 on variable `int` must never suggest type typo quick-fix");

    // C1-c: Adjacent `str=1` (E001 at `=`) MUST ONLY suggest `=` -> `==`, NEVER touching adjacent `str`
    const c1cUri = "file:///workspace/c1c.dl";
    const c1cDiagP = client.waitFor((m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === c1cUri);
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: {
        textDocument: {
          uri: c1cUri,
          languageId: "latticelog",
          version: 1,
          text: "rel A(str: Int).\nrel B(x: Int).\nB(str) :- A(str), str=1.\n",
        },
      },
    });
    const c1cDiag = await c1cDiagP;
    const eqDiag = c1cDiag.params.diagnostics.find((d) => d.code === "E001");
    assert.ok(eqDiag);
    const c1cActs = await client.request(4, "textDocument/codeAction", {
      textDocument: { uri: c1cUri },
      range: eqDiag.range,
      context: { diagnostics: [eqDiag] },
    });
    assert.equal(c1cActs.result.length, 1);
    assert.equal(c1cActs.result[0].title, "Replace `=` with `==`");

    // M5: Lone `\r` (CR) line ending maps BadRel to line 1, col 0
    const crUri = "file:///workspace/cr.dl";
    const crDiagP = client.waitFor((m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === crUri);
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: crUri, languageId: "latticelog", version: 1, text: 'rel A(x: Str).\rBadRel("x").' } },
    });
    const crDiag = await crDiagP;
    const crE005 = crDiag.params.diagnostics.find((d) => d.code === "E005");
    assert.ok(crE005);
    assert.equal(crE005.range.start.line, 1);
    assert.equal(crE005.range.start.character, 0);

    // M6: Trailing `\` at EOL in unclosed string AND missing `.` before next `rel` still allow fallback definition
    const m6Uri = "file:///workspace/m6.dl";
    const m6DiagP = client.waitFor((m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === m6Uri);
    const m6Src = [
      'rel A(x: Str).',
      'A("unclosed\\',
      'rel NextRel(x: Int)',
      'rel Second(x: Int).',
      'NextRel(1).',
      'Second(1).',
    ].join("\n");
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: m6Uri, languageId: "latticelog", version: 1, text: m6Src } },
    });
    await m6DiagP;
    const defNext = await client.request(5, "textDocument/definition", {
      textDocument: { uri: m6Uri },
      position: { line: 4, character: 2 },
    });
    assert.ok(defNext.result, "trailing backslash in unclosed string must not swallow NextRel");
    assert.equal(defNext.result.range.start.line, 2);
    const defSecond = await client.request(6, "textDocument/definition", {
      textDocument: { uri: m6Uri },
      position: { line: 5, character: 2 },
    });
    assert.ok(defSecond.result, "missing `.` on previous decl must not hide Second");
    assert.equal(defSecond.result.range.start.line, 3);

    // Minor #5: Variable `foo` colliding with `rel foo` must NOT jump to `rel foo` from var position
    const m5vUri = "file:///workspace/var_shadow.dl";
    const m5vDiagP = client.waitFor((m) => m.method === "textDocument/publishDiagnostics" && m.params.uri === m5vUri);
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: {
        textDocument: {
          uri: m5vUri,
          languageId: "latticelog",
          version: 1,
          text: "rel foo(x: Int).\nrel Bar(x: Int).\nBar(foo) :- foo(foo).\n",
        },
      },
    });
    await m5vDiagP;
    const defVarFoo = await client.request(7, "textDocument/definition", {
      textDocument: { uri: m5vUri },
      position: { line: 2, character: 5 }, // `foo` variable inside `Bar(foo)`
    });
    assert.equal(defVarFoo.result, null, "variable `foo` must not resolve to `rel foo`");
    const defCallFoo = await client.request(8, "textDocument/definition", {
      textDocument: { uri: m5vUri },
      position: { line: 2, character: 13 }, // `foo(...)` relation call
    });
    assert.ok(defCallFoo.result);
    assert.equal(defCallFoo.result.range.start.line, 0);

    // M2: Client JSON-RPC response `{ jsonrpc: "2.0", id: 99, result: null }` is silently ignored;
    //     Invalid `{}` gets -32600; missing jsonrpc gets -32600
    client.send({ jsonrpc: "2.0", id: 99, result: null });
    const invalidObjP = client.waitFor((m) => m.error?.code === -32600 && m.id === null, "invalid {} -> -32600");
    client.send({});
    const invalidObj = await invalidObjP;
    assert.equal(invalidObj.error.code, -32600);
    // Ensure id=99 did NOT produce any bogus error response
    assert.equal(client.messages.some((m) => m.id === 99), false, "client response id=99 must be silently ignored");

    // M2: Shutdown blocks BOTH requests AND notifications (didOpen after shutdown publishes nothing!)
    const shutResp = await client.request(9, "shutdown", null);
    assert.equal(shutResp.result, null);
    client.send({
      jsonrpc: "2.0",
      method: "textDocument/didOpen",
      params: { textDocument: { uri: "file:///after-shutdown.dl", languageId: "latticelog", version: 1, text: "Bad()." } },
    });
    const postShutReq = await client.request(10, "textDocument/hover", {
      textDocument: { uri: c1aUri },
      position: { line: 0, character: 4 },
    });
    assert.equal(postShutReq.error.code, -32600);
    assert.equal(
      client.messages.some((m) => m.method === "textDocument/publishDiagnostics" && m.params?.uri === "file:///after-shutdown.dl"),
      false,
      "notifications after shutdown must be ignored",
    );

    client.send({ jsonrpc: "2.0", method: "exit" });
    const exitCode = await new Promise((resolve) => client.proc.once("exit", resolve));
    assert.equal(exitCode, 0);
  } finally {
    if (client.proc.exitCode === null) {
      client.proc.kill();
    }
  }

  // M3: Duplicate/smuggled Content-Length header & >16 KiB unbounded header DoS fail closed with -32600
  const smuggleClient = new StdioLspClient(LSP_SERVER_MJS);
  try {
    const dupErrP = smuggleClient.waitFor((m) => m.error?.code === -32600, "duplicate Content-Length -> -32600");
    smuggleClient.sendRaw(Buffer.from("Content-Length: 2\r\nContent-Length: abc\r\n\r\n{}", "utf8"));
    const dupErr = await dupErrP;
    assert.equal(dupErr.error.code, -32600);
    assert.match(dupErr.error.message, /Content-Length/);
  } finally {
    if (smuggleClient.proc.exitCode === null) {
      smuggleClient.proc.kill();
    }
  }

  const headerDosClient = new StdioLspClient(LSP_SERVER_MJS);
  try {
    const hdrErrP = headerDosClient.waitFor((m) => m.error?.code === -32600, "oversized header -> -32600");
    headerDosClient.sendRaw(Buffer.from(`X-Pad: ${"A".repeat(17_000)}`, "utf8"));
    const hdrErr = await hdrErrP;
    assert.equal(hdrErr.error.code, -32600);
    assert.match(hdrErr.error.message, /Header block exceeds/);
  } finally {
    if (headerDosClient.proc.exitCode === null) {
      headerDosClient.proc.kill();
    }
  }

  // Minor #9: Closing stdin without prior `shutdown` MUST exit with code 1 per LSP 3.17
  const rawProc = spawn(process.execPath, [LSP_SERVER_MJS], {
    cwd: REPO_ROOT,
    stdio: ["pipe", "pipe", "pipe"],
  });
  rawProc.stdin.end();
  const abruptCode = await new Promise((resolve) => rawProc.once("exit", resolve));
  assert.equal(abruptCode, 1, "stdin EOF without shutdown must exit with code 1 per LSP 3.17");
});

test("in-process VS Code extension.cjs activates, respects dynamic latticelog.lsp.enable & ctx.only, avoids URI re-parse, and clears diagnostics on language switch", () => {
  let lspEnabled = true;
  let configListener = null;
  let closeListener = null;
  let changeListener = null;
  let providerDisposals = 0;
  let validateCount = 0;
  const registered = {
    diagnostics: new Map(),
    hoverProvider: null,
    completionProvider: null,
    definitionProvider: null,
    codeActionProvider: null,
  };
  const makeUri = (s) => ({ scheme: "file", path: s.replace(/^file:\/\//, ""), toString: () => s });
  const mockVscode = {
    Uri: {
      parse: () => {
        throw new Error("provideDefinition must return doc.uri directly for same-document jumps!");
      },
    },
    Position: class Position {
      constructor(line, character) {
        this.line = line;
        this.character = character;
      }
    },
    Range: class Range {
      constructor(start, end) {
        this.start = start;
        this.end = end;
      }
    },
    Location: class Location {
      constructor(uri, range) {
        this.uri = uri;
        this.range = range;
      }
    },
    MarkdownString: class MarkdownString {
      constructor(value = "") {
        this.value = value;
      }
    },
    Hover: class Hover {
      constructor(contents, range) {
        this.contents = contents;
        this.range = range;
      }
    },
    DiagnosticSeverity: { Error: 0, Warning: 1, Information: 2, Hint: 3 },
    Diagnostic: class Diagnostic {
      constructor(range, message, severity = 0) {
        this.range = range;
        this.message = message;
        this.severity = severity;
      }
    },
    CompletionItemKind: {
      Text: 0, Function: 2, Field: 4, Class: 6, Keyword: 13, Struct: 21, Operator: 23, TypeParameter: 24,
    },
    CompletionItem: class CompletionItem {
      constructor(label, kind) {
        this.label = label;
        this.kind = kind;
      }
    },
    CodeActionKind: { QuickFix: { value: "quickfix" } },
    WorkspaceEdit: class WorkspaceEdit {
      constructor() {
        this.edits = [];
      }
      replace(uri, range, newText) {
        this.edits.push({ uri: uri.toString(), range, newText });
      }
    },
    CodeAction: class CodeAction {
      constructor(title, kind) {
        this.title = title;
        this.kind = kind;
      }
    },
    workspace: {
      textDocuments: [],
      getConfiguration: () => ({
        get: (k, def) => (k === "lsp.enable" ? lspEnabled : def),
      }),
      onDidChangeConfiguration: (cb) => {
        configListener = cb;
        return { dispose() {} };
      },
      onDidOpenTextDocument: () => ({ dispose() {} }),
      onDidChangeTextDocument: (cb) => {
        changeListener = cb;
        return { dispose() {} };
      },
      onDidSaveTextDocument: () => ({ dispose() {} }),
      onDidCloseTextDocument: (cb) => {
        closeListener = cb;
        return { dispose() {} };
      },
    },
    languages: {
      createDiagnosticCollection: () => ({
        set(uri, diags) {
          validateCount += 1;
          registered.diagnostics.set(uri.toString(), diags ?? []);
        },
        delete(uri) {
          registered.diagnostics.delete(uri.toString());
        },
        clear() {
          registered.diagnostics.clear();
        },
        dispose() {
          providerDisposals += 1;
        },
      }),
      registerHoverProvider: (_sel, p) => {
        registered.hoverProvider = p;
        return { dispose() { providerDisposals += 1; } };
      },
      registerCompletionItemProvider: (_sel, p) => {
        registered.completionProvider = p;
        return { dispose() { providerDisposals += 1; } };
      },
      registerDefinitionProvider: (_sel, p) => {
        registered.definitionProvider = p;
        return { dispose() { providerDisposals += 1; } };
      },
      registerCodeActionsProvider: (_sel, p) => {
        registered.codeActionProvider = p;
        return { dispose() { providerDisposals += 1; } };
      },
    },
  };

  const doc = {
    uri: makeUri("file:///c%3A/My%20Work/sample.dl"),
    languageId: "latticelog",
    version: 1,
    getText: () => "rel Edge(a: Str, b: Str).\nrel Reach(a: Str, b: Str).\nReach(x, y) :- Edge(x, y).\n",
  };
  const typoDoc = {
    uri: makeUri("file:///c%3A/My%20Work/typo.dl"),
    languageId: "latticelog",
    version: 1,
    getText: () => "rel Bad(a: String).\n",
  };
  mockVscode.workspace.textDocuments.push(doc, typoDoc);

  const origLoad = Module._load;
  Module._load = function patchedLoad(request, parent, isMain) {
    if (request === "vscode") return mockVscode;
    return origLoad.call(this, request, parent, isMain);
  };
  try {
    const req = createRequire(import.meta.url);
    delete req.cache[req.resolve(VSCODE_EXT_CJS)];
    const ext = req(VSCODE_EXT_CJS);
    const ctx = { subscriptions: [] };
    ext.activate(ctx);
    assert.deepEqual(registered.diagnostics.get(doc.uri.toString()), []);
    assert.equal(registered.diagnostics.get(typoDoc.uri.toString()).length, 1);

    // M4: provideDefinition returns exact doc.uri object without calling Uri.parse
    const def = registered.definitionProvider.provideDefinition(doc, new mockVscode.Position(2, 16));
    assert.ok(def);
    assert.equal(def.uri, doc.uri);
    assert.equal(def.range.start.line, 0);

    // M1: provideCodeActions respects ctx.only and structured Diagnostic.code objects
    const typoRange = new mockVscode.Range(new mockVscode.Position(0, 11), new mockVscode.Position(0, 17));
    const structuredDiag = new mockVscode.Diagnostic(typoRange, "unknown column type `String`");
    structuredDiag.code = { value: "E001", target: typoDoc.uri };
    assert.deepEqual(
      registered.codeActionProvider.provideCodeActions(typoDoc, typoRange, {
        diagnostics: [structuredDiag],
        only: { value: "refactor" },
      }),
      [],
    );
    const qf = registered.codeActionProvider.provideCodeActions(typoDoc, typoRange, {
      diagnostics: [structuredDiag],
      only: { value: "quickfix" },
    });
    assert.equal(qf.length, 1);
    assert.match(qf[0].title, /Str/);

    // Minor #11: empty contentChanges does not re-validate
    const beforeCount = validateCount;
    changeListener({ document: doc, contentChanges: [] });
    assert.equal(validateCount, beforeCount);

    // M4: closing document after language-mode switch to `plaintext` still clears diagnostics
    closeListener({ ...typoDoc, languageId: "plaintext" });
    assert.equal(registered.diagnostics.has(typoDoc.uri.toString()), false);

    // M4: toggling `latticelog.lsp.enable` to false disposes session and clears diagnostics, then true restarts
    lspEnabled = false;
    configListener({ affectsConfiguration: (s) => s === "latticelog.lsp.enable" });
    assert.equal(registered.diagnostics.size, 0);
    assert.ok(providerDisposals >= 5);

    lspEnabled = true;
    configListener({ affectsConfiguration: (s) => s === "latticelog.lsp.enable" });
    assert.ok(registered.diagnostics.has(doc.uri.toString()));

    ext.deactivate();
  } finally {
    Module._load = origLoad;
  }
});

test("packaged .vsix archive has valid OPC/VSIX ZIP structure, zero duplicate server.cjs, and zero node_modules", () => {
  const vsPkg = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, "editors", "vscode", "package.json"), "utf8"));
  const vsixPath =
    process.env.LATTICELOG_VSIX_PATH ||
    path.join(REPO_ROOT, "editors", "vscode", "dist", `${vsPkg.name}-${vsPkg.version}.vsix`);
  assert.ok(fs.existsSync(vsixPath), `Missing packaged .vsix at ${vsixPath}`);

  const buf = fs.readFileSync(vsixPath);
  let eocdOff = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 65557); i -= 1) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      eocdOff = i;
      break;
    }
  }
  assert.ok(eocdOff >= 0, "Invalid ZIP EOCD in .vsix");
  const entryCount = buf.readUInt16LE(eocdOff + 10);
  const cdOffset = buf.readUInt32LE(eocdOff + 16);
  const names = [];
  let pos = cdOffset;
  for (let i = 0; i < entryCount; i += 1) {
    assert.equal(buf.readUInt32LE(pos), 0x02014b50, "Invalid central dir header");
    const nameLen = buf.readUInt16LE(pos + 28);
    const extraLen = buf.readUInt16LE(pos + 30);
    const commentLen = buf.readUInt16LE(pos + 32);
    names.push(buf.subarray(pos + 46, pos + 46 + nameLen).toString("utf8"));
    pos += 46 + nameLen + extraLen + commentLen;
  }

  for (const required of [
    "[Content_Types].xml",
    "extension.vsixmanifest",
    "extension/package.json",
    "extension/README.md",
    "extension/LICENSE.txt",
    "extension/language-configuration.json",
    "extension/syntaxes/latticelog.tmLanguage.json",
    "extension/dist/extension.cjs",
  ]) {
    assert.ok(names.includes(required), `.vsix missing required entry ${required}`);
  }
  assert.equal(
    names.includes("extension/dist/server.cjs"),
    false,
    ".vsix must not bundle redundant server.cjs duplicate alongside in-process extension.cjs",
  );
  assert.equal(
    names.some((n) => n.includes("node_modules")),
    false,
    `.vsix must contain zero node_modules entries: ${names.join(", ")}`,
  );
});
