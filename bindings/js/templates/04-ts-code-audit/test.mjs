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
