import assert from "node:assert/strict";
import test from "node:test";

import {
  SYNTACTIC_SSA_BOUNDARY_NOTE,
  auditTypeScriptArchitecture,
  auditTypeScriptTaint,
} from "./index.mjs";

test("Template 04 Tier A: JSONC tsconfig paths, .js->.ts, index.ts, type-only exclusion, layer violations & cycles", () => {
  const tsconfigJsonc = `{
    // JSONC comment + trailing comma must parse via ts.readConfigFile
    "compilerOptions": {
      "baseUrl": ".",
      "paths": {
        "@domain/*": ["src/domain/*"],
        "@infra/*": ["src/infra/*"],
      },
    }
  }`;

  const files = {
    // Type-only imports/exports MUST NOT create runtime edges or layer violations!
    "src/domain/clean.ts": `
      import type { DbClient } from "@infra/db.js";
      import { type DbRow, type QueryMeta } from "@infra/db";
      export type { DbClient } from "@infra/db.js";
      export { type DbRow } from "@infra/db";
      export const DOMAIN_OK = true;
    `,
    // Real runtime violation: domain (rank 0) importing infra (rank 2) via tsconfig alias + .js->.ts
    "src/domain/order.ts": `
      import { runSql } from "@infra/db.js";
      export function saveOrder() { return runSql("INSERT"); }
    `,
    // Directory index.ts resolution + 3-node runtime cycle: app/a -> app/b -> app/c -> app/a
    "src/infra/db.ts": `
      export interface DbClient {}
      export interface DbRow {}
      export interface QueryMeta {}
      export function runSql(q: string) { return q; }
    `,
    "src/app/a.ts": `import { b } from "./b"; export const a = () => b();`,
    "src/app/b/index.ts": `import { c } from "../c.js"; export const b = () => c();`,
    "src/app/c.ts": `import { a } from "./a.js"; export const c = () => a();`,
  };

  const report = auditTypeScriptArchitecture({
    files,
    tsconfigText: tsconfigJsonc,
  });

  // `src/domain/clean.ts` must have ZERO runtime edges
  const cleanEdges = report.imports.filter(
    (e) => e.from_mod === "src/domain/clean.ts",
  );
  assert.equal(cleanEdges.length, 0);

  // Exactly 1 layer violation: src/domain/order.ts -> src/infra/db.ts
  assert.equal(report.layerViolations.length, 1);
  assert.equal(report.layerViolations[0].fromMod, "src/domain/order.ts");
  assert.equal(report.layerViolations[0].toMod, "src/infra/db.ts");
  assert.equal(report.layerViolations[0].line, 2);
  assert.ok(report.layerViolations[0].proof !== null);

  // Multi-hop cycle detected with Proof DAGs
  assert.equal(report.cycleEdges.length, 3);
  assert.ok(report.cycleEdges.every((c) => c.proof !== null));
});

test("Template 04 Tier B: SSA prevents post-sink laundering + 2-ary label-specific Sanitized + inter-proc CallArg + What-If", () => {
  const files = {
    "src/handler.ts": [
      "function buildQuery(user: string) {",
      "  return `SELECT * FROM users WHERE name='${user}'`;",
      "}",
      "",
      "function handleRequest(req: any) {",
      "  // Regression 1: post-sink sanitization MUST NOT launder prior sink use of `q`!",
      "  let q = req.body.q;",
      "  db.exec(q);",
      "  q = escapeSql(q);",
      "",
      "  // Regression 2: 2-ary label-specific Sanitized — escapeHtml fixes xss, NOT sqli!",
      "  const htmlOnly = escapeHtml(req.body.filter);",
      "  db.query(htmlOnly);",
      "",
      "  // Regression 3: proper sqli sanitizer suppresses alert",
      "  const sqlSafe = escapeSql(req.body.safe);",
      "  db.query(sqlSafe);",
      "",
      "  // Regression 4: destructuring + inter-procedural CallArg + template literal return flow",
      "  const { name } = req.query;",
      "  const built = buildQuery(name);",
      "  pool.query(built);",
      "}",
    ].join("\n"),
  };

  const res = auditTypeScriptTaint(files);
  try {
    assert.equal(res.boundaryNote, SYNTACTIC_SSA_BOUNDARY_NOTE);

    // Expect exactly 3 SQLi alerts:
    //   1) line 8  `db.exec(q)` (SSA q#0 NOT laundered by line 9 `q = escapeSql(q)`)
    //   2) line 13 `db.query(htmlOnly)` (escapeHtml only sanitizes "xss", not "sqli")
    //   3) line 22 `pool.query(built)` (destructuring -> CallArg -> template literal -> return)
    // And ZERO alert on line 17 `db.query(sqlSafe)`!
    assert.equal(res.alerts.length, 3);

    const byLine = new Map(res.alerts.map((a) => [a.line, a]));
    assert.ok(byLine.has(8), "Expected SSA non-laundered alert on line 8");
    assert.equal(byLine.get(8).sink, "db.exec");
    assert.equal(byLine.get(8).label, "sqli");
    assert.ok(byLine.get(8).var.includes("handleRequest#q#0"));
    assert.ok(byLine.get(8).proof !== null);

    assert.ok(byLine.has(13), "Expected cross-label SQLi alert on line 13");
    assert.equal(byLine.get(13).sink, "db.query");

    assert.ok(!byLine.has(17), "Properly escaped SQLi on line 17 must not alert");

    assert.ok(byLine.has(22), "Expected inter-procedural CallArg + return alert on line 22");
    assert.equal(byLine.get(22).sink, "pool.query");
    assert.ok(byLine.get(22).proof !== null);

    // What-If sanitizer via withFork clears the line 8 alert without mutating parent
    const wf = res.simulateAddSanitizer(byLine.get(8).var, "sqli");
    assert.equal(wf.beforeCount, 3);
    assert.equal(wf.afterCount, 2);
    assert.equal(wf.parentIsolated, true);
  } finally {
    res.dispose();
  }
});

test("Template 04: multi-file 3-hop taint & cycle SARIF 2.1.0 resolves distinct per-hop files/lines & CLI --sarif", async () => {
  const { execFileSync } = await import("node:child_process");
  const fs = await import("node:fs");
  const { createRequire } = await import("node:module");
  const os = await import("node:os");
  const path = await import("node:path");
  const { fileURLToPath } = await import("node:url");
  const { buildTsAuditSarifReport } = await import("./index.mjs");
  const { isStandardThreadFlowKind } = await import("../../dist/sarif.js");

  const multiFiles = {
    "src/routes.ts": [
      "export function handleUser(req: any) {",
      "  const userInput = req.body.username;",
      "  const sql = formatLookup(userInput);",
      "  return execLookup(sql);",
      "}",
    ].join("\n"),
    "src/service.ts": [
      "export function formatLookup(name: string) {",
      "  const stmt = `SELECT * FROM users WHERE name = '${name}'`;",
      "  return stmt;",
      "}",
    ].join("\n"),
    "src/db.ts": [
      "export function execLookup(query: string) {",
      "  // Sink on line 3",
      "  pool.query(query);",
      "}",
    ].join("\n"),
    "src/domain/a.ts": 'import { b } from "../infra/b.js"; export const a = () => b();',
    "src/infra/b.ts": 'import { a } from "../domain/a.js"; export const b = () => a();',
  };

  const archReport = auditTypeScriptArchitecture({ files: multiFiles });
  const taintRes = auditTypeScriptTaint(multiFiles);
  try {
    const sarif = buildTsAuditSarifReport({ archReport, taintResult: taintRes });
    assert.equal(sarif.version, "2.1.0");
    assert.equal(sarif.runs.length, 1);

    const sqli = sarif.runs[0].results.find((r) => r.ruleId === "LL-TS-TAINT-SQLI");
    assert.ok(sqli, "Expected multi-file LL-TS-TAINT-SQLI finding");
    assert.equal(sqli.properties?.proofDag, undefined, "raw proofDag must default to false");
    assert.equal(sqli.locations[0].physicalLocation.artifactLocation.uri, "src/db.ts");
    assert.equal(sqli.locations[0].physicalLocation.region.startLine, 3);
    assert.ok(sqli.codeFlows && sqli.codeFlows.length === 1);

    const taintHops = sqli.codeFlows[0].threadFlows[0].locations;
    const taintUris = new Set(
      taintHops.map((h) => h.location?.physicalLocation?.artifactLocation?.uri),
    );
    assert.ok(taintUris.has("src/routes.ts"), `Expected src/routes.ts in hops: ${[...taintUris]}`);
    assert.ok(taintUris.has("src/service.ts"), `Expected src/service.ts in hops: ${[...taintUris]}`);
    assert.ok(taintUris.has("src/db.ts"), `Expected src/db.ts in hops: ${[...taintUris]}`);

    // Origin hop starts at src/routes.ts:2 and sink hop ends at src/db.ts:3
    assert.equal(taintHops[0].location.physicalLocation.artifactLocation.uri, "src/routes.ts");
    assert.equal(taintHops[0].location.physicalLocation.region.startLine, 2);
    const lastHop = taintHops[taintHops.length - 1];
    assert.equal(lastHop.location.physicalLocation.artifactLocation.uri, "src/db.ts");
    assert.equal(lastHop.location.physicalLocation.region.startLine, 3);

    // Every emitted kind strictly conforms to OASIS SARIF 2.1.0 §3.38.8
    for (const r of sarif.runs[0].results) {
      for (const cf of r.codeFlows ?? []) {
        for (const tf of cf.threadFlows) {
          for (const tfl of tf.locations) {
            for (const k of tfl.kinds ?? []) {
              assert.equal(isStandardThreadFlowKind(k), true, `Invalid SARIF kind: ${k}`);
            }
          }
        }
      }
    }

    // Validate against official OASIS SARIF 2.1.0 schema when configured (mandatory when LATTICELOG_REQUIRE_SARIF_SCHEMA=1)
    const schemaPath = process.env.LATTICELOG_SARIF_SCHEMA_PATH;
    if (process.env.LATTICELOG_REQUIRE_SARIF_SCHEMA === "1") {
      assert.ok(schemaPath && fs.existsSync(schemaPath), "Missing official SARIF 2.1.0 schema");
    }
    if (schemaPath && fs.existsSync(schemaPath)) {
      const toolsDir = process.env.LATTICELOG_NPM_TOOLS_DIR;
      const req = createRequire(
        toolsDir ? path.join(toolsDir, "package.json") : import.meta.url,
      );
      const Ajv = req("ajv").default ?? req("ajv");
      const addFormats = req("ajv-formats").default ?? req("ajv-formats");
      const rawSchema = JSON.parse(fs.readFileSync(schemaPath, "utf8"));
      const adapted = { ...rawSchema };
      delete adapted.$schema;
      if (adapted.id && !adapted.$id) {
        adapted.$id = adapted.id;
        delete adapted.id;
      }
      const ajv = new Ajv({ strict: false, allErrors: true });
      addFormats(ajv);
      const validate = ajv.compile(adapted);
      assert.equal(validate(sarif), true, JSON.stringify(validate.errors, null, 2));
    }

    // Verify runnable CLI `--sarif` end-to-end
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "ll-ts-sarif-"));
    try {
      for (const [rel, content] of Object.entries(multiFiles)) {
        const dest = path.join(tmpDir, rel);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, content, "utf8");
      }
      const outPath = path.join(tmpDir, "ts-audit.sarif");
      const cliPath = path.join(path.dirname(fileURLToPath(import.meta.url)), "cli.mjs");
      let exitCode = 0;
      try {
        execFileSync(
          process.execPath,
          [cliPath, "--dir", tmpDir, "--sarif", outPath],
          { encoding: "utf8" },
        );
      } catch (err) {
        exitCode = err.status ?? 2;
      }
      assert.equal(exitCode, 1, "CLI must exit 1 on violations while writing SARIF");
      const written = JSON.parse(fs.readFileSync(outPath, "utf8"));
      assert.equal(written.version, "2.1.0");
      assert.ok(written.runs[0].results.some((r) => r.ruleId === "LL-TS-TAINT-SQLI"));
      assert.ok(written.runs[0].results.some((r) => r.ruleId === "LL-TS-LAYER-VIOLATION"));

      // Regression: passing --dir <tmp>/src --tsconfig <tmp>/tsconfig.json must preserve `src/` prefix
      const tsconfigPath = path.join(tmpDir, "tsconfig.json");
      fs.writeFileSync(tsconfigPath, JSON.stringify({ compilerOptions: { baseUrl: "." } }), "utf8");
      const outSrcPath = path.join(tmpDir, "ts-audit-src.sarif");
      let srcExit = 0;
      try {
        execFileSync(
          process.execPath,
          [
            cliPath,
            "--dir",
            path.join(tmpDir, "src"),
            "--tsconfig",
            tsconfigPath,
            "--sarif",
            outSrcPath,
          ],
          { encoding: "utf8" },
        );
      } catch (err) {
        srcExit = err.status ?? 2;
      }
      assert.equal(srcExit, 1, "CLI --dir src must still detect layer & taint violations");
      const writtenSrc = JSON.parse(fs.readFileSync(outSrcPath, "utf8"));
      const layerFinding = writtenSrc.runs[0].results.find(
        (r) => r.ruleId === "LL-TS-LAYER-VIOLATION",
      );
      assert.ok(layerFinding, "CLI --dir src must preserve src/domain/a.ts layer detection");
      assert.equal(
        layerFinding.locations[0].physicalLocation.artifactLocation.uri,
        "src/domain/a.ts",
      );
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  } finally {
    taintRes.dispose();
  }
});
