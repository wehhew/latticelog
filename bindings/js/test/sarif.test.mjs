import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import test from "node:test";

import { Engine } from "../dist/index.js";
import {
  SARIF_SCHEMA_URL,
  SARIF_THREAD_FLOW_LOCATION_KINDS,
  buildSarifReport,
  computePartialFingerprint,
  isStandardThreadFlowKind,
  normalizeArtifactUri,
  proofDagToCodeFlows,
  serializeSarifReport,
} from "../dist/sarif.js";

const OASIS_210_KINDS = new Set([
  "acquire",
  "release",
  "enter",
  "exit",
  "call",
  "return",
  "branch",
  "implicit",
  "false",
  "true",
  "caution",
  "danger",
  "unknown",
  "unreachable",
  "taint",
  "function",
  "handler",
  "lock",
  "memory",
  "resource",
  "scope",
  "value",
]);

const VALID_LEVELS = new Set(["none", "note", "warning", "error"]);
const VALID_IMPORTANCE = new Set(["essential", "important", "unimportant"]);
const RFC3986_REL_URI_FORBIDDEN = /[\s\\<>"{}|^`\x00-\x1f\x7f]|^\/|(?:^|\/)\.\.(?:\/|$)/;

/** Strict offline OASIS SARIF 2.1.0 structural validator. */
function assertStrictSarif210Structure(sarif, label) {
  assert.equal(sarif.version, "2.1.0", `[${label}] version must be 2.1.0`);
  assert.equal(typeof sarif.$schema, "string", `[${label}] $schema must be string`);
  assert.ok(sarif.$schema.startsWith("https://"), `[${label}] $schema must be https URI`);
  assert.ok(Array.isArray(sarif.runs) && sarif.runs.length === 1, `[${label}] runs must have 1 run`);

  const run = sarif.runs[0];
  const driver = run.tool?.driver;
  assert.ok(driver && typeof driver.name === "string" && driver.name.length > 0, `[${label}] missing driver.name`);
  assert.ok(Array.isArray(driver.rules), `[${label}] driver.rules must be array`);
  const ruleIds = new Set();
  for (const rule of driver.rules) {
    assert.equal(typeof rule.id, "string");
    assert.ok(rule.id.length > 0);
    assert.ok(!ruleIds.has(rule.id), `[${label}] duplicate rule id: ${rule.id}`);
    ruleIds.add(rule.id);
    if (rule.defaultConfiguration?.level !== undefined) {
      assert.ok(VALID_LEVELS.has(rule.defaultConfiguration.level), `[${label}] bad rule level`);
    }
  }

  assert.ok(Array.isArray(run.results), `[${label}] results must be array`);
  for (const res of run.results) {
    assert.equal(typeof res.ruleId, "string");
    assert.ok(Number.isInteger(res.ruleIndex) && res.ruleIndex >= 0 && res.ruleIndex < driver.rules.length);
    assert.equal(driver.rules[res.ruleIndex].id, res.ruleId, `[${label}] ruleIndex mismatch`);
    assert.ok(VALID_LEVELS.has(res.level), `[${label}] invalid level: ${res.level}`);
    assert.ok(res.message && typeof res.message.text === "string" && res.message.text.length > 0);
    assert.ok(res.partialFingerprints && typeof res.partialFingerprints === "object");
    for (const [k, v] of Object.entries(res.partialFingerprints)) {
      assert.equal(typeof k, "string");
      assert.equal(typeof v, "string");
      assert.ok(v.length >= 16, `[${label}] partialFingerprint ${k} too short`);
    }
    assert.ok(Array.isArray(res.locations) && res.locations.length >= 1);
    for (const loc of res.locations) {
      const uri = loc.physicalLocation?.artifactLocation?.uri;
      if (uri !== undefined) {
        assert.equal(typeof uri, "string");
        assert.ok(uri.length > 0 && !RFC3986_REL_URI_FORBIDDEN.test(uri), `[${label}] invalid URI: ${uri}`);
      }
      const reg = loc.physicalLocation?.region;
      if (reg !== undefined) {
        if (reg.startLine !== undefined) assert.ok(Number.isInteger(reg.startLine) && reg.startLine >= 1);
        if (reg.startColumn !== undefined) assert.ok(Number.isInteger(reg.startColumn) && reg.startColumn >= 1);
        if (reg.endLine !== undefined) assert.ok(Number.isInteger(reg.endLine) && reg.endLine >= (reg.startLine ?? 1));
      }
    }
    if (res.codeFlows !== undefined) {
      assert.ok(Array.isArray(res.codeFlows));
      for (const cf of res.codeFlows) {
        assert.ok(Array.isArray(cf.threadFlows) && cf.threadFlows.length >= 1);
        for (const tf of cf.threadFlows) {
          assert.ok(Array.isArray(tf.locations) && tf.locations.length >= 1);
          let prevOrder = 0;
          for (const tfl of tf.locations) {
            if (tfl.executionOrder !== undefined) {
              assert.ok(Number.isInteger(tfl.executionOrder) && tfl.executionOrder > prevOrder);
              prevOrder = tfl.executionOrder;
            }
            if (tfl.importance !== undefined) {
              assert.ok(VALID_IMPORTANCE.has(tfl.importance), `[${label}] invalid importance: ${tfl.importance}`);
            }
            if (tfl.kinds !== undefined) {
              assert.ok(Array.isArray(tfl.kinds) && tfl.kinds.length > 0);
              const seen = new Set();
              for (const k of tfl.kinds) {
                assert.ok(
                  OASIS_210_KINDS.has(k),
                  `[${label}] non-OASIS §3.38.8 kind emitted: ${JSON.stringify(k)}`,
                );
                assert.ok(!seen.has(k), `[${label}] duplicate kind in threadFlowLocation: ${k}`);
                seen.add(k);
              }
            }
            const uri = tfl.location?.physicalLocation?.artifactLocation?.uri;
            if (uri !== undefined) {
              assert.ok(uri.length > 0 && !RFC3986_REL_URI_FORBIDDEN.test(uri), `[${label}] invalid flow URI: ${uri}`);
            }
          }
        }
      }
    }
  }
}

let cachedOfficialValidator = undefined;
function getOfficialSchemaValidator() {
  if (cachedOfficialValidator !== undefined) return cachedOfficialValidator;
  const schemaPath = process.env.LATTICELOG_SARIF_SCHEMA_PATH;
  const requireSchema = process.env.LATTICELOG_REQUIRE_SARIF_SCHEMA === "1";
  if (!schemaPath || !fs.existsSync(schemaPath)) {
    if (requireSchema || schemaPath) {
      throw new Error(
        `Official OASIS SARIF 2.1.0 schema missing at LATTICELOG_SARIF_SCHEMA_PATH=${JSON.stringify(schemaPath)}`,
      );
    }
    cachedOfficialValidator = null;
    return null;
  }
  const toolsDir = process.env.LATTICELOG_NPM_TOOLS_DIR;
  const reqBase = toolsDir
    ? path.join(toolsDir, "package.json")
    : path.join(process.cwd(), "package.json");
  const req = createRequire(reqBase);
  const AjvMod = req("ajv");
  const addFormatsMod = req("ajv-formats");
  const Ajv = AjvMod.default ?? AjvMod;
  const addFormats = addFormatsMod.default ?? addFormatsMod;

  const rawSchema = JSON.parse(fs.readFileSync(schemaPath, "utf8"));
  // Adapt Draft-04 top-level metadata to Ajv 8 Draft-07 (SARIF 2.1.0 uses no exclusiveMinimum booleans).
  const adapted = { ...rawSchema };
  delete adapted.$schema;
  if (adapted.id && !adapted.$id) {
    adapted.$id = adapted.id;
    delete adapted.id;
  }
  const ajv = new Ajv({ strict: false, allErrors: true });
  addFormats(ajv);
  cachedOfficialValidator = ajv.compile(adapted);
  return cachedOfficialValidator;
}

function assertValidSarif210(sarif, label) {
  assertStrictSarif210Structure(sarif, label);
  const validate = getOfficialSchemaValidator();
  if (validate) {
    const ok = validate(sarif);
    assert.equal(
      ok,
      true,
      `[${label}] Official OASIS SARIF 2.1.0 schema validation failed:\n${JSON.stringify(validate.errors, null, 2)}`,
    );
  }
}

test("SARIF_THREAD_FLOW_LOCATION_KINDS matches exact 22 OASIS 2.1.0 §3.38.8 vocabulary", () => {
  assert.equal(SARIF_THREAD_FLOW_LOCATION_KINDS.length, 22);
  assert.deepEqual(new Set(SARIF_THREAD_FLOW_LOCATION_KINDS), OASIS_210_KINDS);
  assert.equal(isStandardThreadFlowKind("acquire"), true);
  assert.equal(isStandardThreadFlowKind("taint"), true);
  assert.equal(isStandardThreadFlowKind("branch"), true);
  // Ad-hoc non-standard kinds explicitly rejected:
  assert.equal(isStandardThreadFlowKind("source"), false);
  assert.equal(isStandardThreadFlowKind("step"), false);
  assert.equal(isStandardThreadFlowKind("pass"), false);
  assert.equal(isStandardThreadFlowKind("sink"), false);
  assert.ok(SARIF_SCHEMA_URL.includes("sarif") && SARIF_SCHEMA_URL.includes("2.1.0"));
});

test("normalizeArtifactUri enforces strict RFC 3986 relative URI references", () => {
  assert.equal(normalizeArtifactUri("src/app/routes.ts"), "src/app/routes.ts");
  assert.equal(normalizeArtifactUri("src\\app\\routes.ts"), "src/app/routes.ts");
  assert.equal(normalizeArtifactUri("/abs/path/file.ts"), "abs/path/file.ts");
  assert.equal(normalizeArtifactUri("C:\\repo\\src\\a b.ts"), "repo/src/a%20b.ts");
  assert.equal(normalizeArtifactUri("../../secret/.env"), "secret/.env");
  assert.equal(normalizeArtifactUri("a/b/../c.ts"), "a/c.ts");
  assert.equal(normalizeArtifactUri("docs/zh/../01.md"), "docs/01.md");
  assert.equal(normalizeArtifactUri("foo/ bar.ts"), "foo/%20bar.ts");
  assert.equal(normalizeArtifactUri("dir/file#1?q=2.ts"), "dir/file%231%3Fq%3D2.ts");
  assert.equal(normalizeArtifactUri("   /./../  ", "fallback.dl"), "fallback.dl");
});

test("computePartialFingerprint is deterministic, collision-resistant, and SHA-256 backed", () => {
  const f1 = computePartialFingerprint(["LL-SQLI", "src/db.ts", 18, "pool.query"]);
  const f2 = computePartialFingerprint(["LL-SQLI", "src/db.ts", 18, "pool.query"]);
  assert.equal(f1, f2);
  assert.match(f1, /^[0-9a-f]{64}$/);
  // Length-prefixed framing prevents boundary collision ("a:b"+"c" vs "a"+"b:c")
  assert.notEqual(
    computePartialFingerprint(["a:b", "c"]),
    computePartialFingerprint(["a", "b:c"]),
  );
  // UTF-8 multibyte / emoji determinism
  const u1 = computePartialFingerprint(["规则", "🔥", 42, true, null]);
  const u2 = computePartialFingerprint(["规则", "🔥", 42, true, null]);
  assert.equal(u1, u2);
  assert.match(u1, /^[0-9a-f]{64}$/);

  // Verify underlying SHA-256 matches Node crypto for empty-prefix canonical vector
  const single = computePartialFingerprint(["abc"]);
  const expected = crypto.createHash("sha256").update("1:s3:abc").digest("hex");
  assert.equal(single, expected);
});

test("proofDagToCodeFlows maps multi-file taint Proof DAG with distinct per-hop URIs & lines", () => {
  const eng = new Engine({ enableProvenance: true });
  try {
    eng.loadProgram(`
      rel Source(v: Str, file: Str, line: Int).
      rel Flow(dst: Str, src: Str, file: Str, line: Int).
      rel Sink(v: Str, file: Str, line: Int).
      rel Taint(v: Str).
      rel Alert(v: Str, file: Str, line: Int).

      @rule("taint.source")
      Taint(v) :- Source(v, _, _).
      @rule("taint.prop")
      Taint(dst) :- Flow(dst, src, _, _), Taint(src).
      @rule("taint.sink")
      Alert(v, f, ln) :- Sink(v, f, ln), Taint(v).
    `);
    eng.addFact("Source", ["req_q", "src/routes.ts", 4]);
    eng.addFact("Flow", ["svc_q", "req_q", "src/service.ts", 11]);
    eng.addFact("Flow", ["sql_q", "svc_q", "src/db.ts", 19]);
    eng.addFact("Sink", ["sql_q", "src/db.ts", 22]);
    eng.run();

    const dag = eng.explain("Alert", ["sql_q", "src/db.ts", 22]);
    assert.ok(dag !== null);

    const resolveNode = (node) => {
      if (node.type === "EdbFact") {
        if (node.rel === "Source") {
          return {
            uri: String(node.key[1]),
            startLine: Number(node.key[2]),
            message: `Taint source ${node.key[0]}`,
            kinds: ["taint", "acquire", "source"], // invalid "source" MUST be stripped!
          };
        }
        if (node.rel === "Flow") {
          return {
            uri: String(node.key[2]),
            startLine: Number(node.key[3]),
            message: `Propagate ${node.key[1]} -> ${node.key[0]}`,
            kinds: ["taint", "call", "step"], // invalid "step" MUST be stripped!
          };
        }
        if (node.rel === "Sink") {
          return {
            uri: String(node.key[1]),
            startLine: Number(node.key[2]),
            message: `Unsafe sink ${node.key[0]}`,
            kinds: ["danger", "taint", "pass"], // invalid "pass" MUST be stripped!
          };
        }
      }
      if (node.type === "RuleDerivation" && node.head.rel === "Alert") {
        return {
          uri: String(node.head.key[1]),
          startLine: Number(node.head.key[2]),
          message: `Alert via ${node.rule_name}`,
          kinds: ["danger", "taint"],
        };
      }
      // Explicitly skip unlocated intermediate Taint derivations
      return null;
    };

    const sarif = buildSarifReport({
      tool: { name: "latticelog-taint", semanticVersion: "0.2.4" },
      rules: [
        {
          id: "LL-TAINT-SQLI",
          name: "SqlInjection",
          shortDescription: "Unsanitized taint reaches SQL sink",
          defaultLevel: "error",
          tags: ["security", "taint"],
        },
      ],
      findings: [
        {
          ruleId: "LL-TAINT-SQLI",
          level: "error",
          message: "Tainted value sql_q reaches SQL sink in src/db.ts:22",
          location: { uri: "src/db.ts", startLine: 22 },
          proofDag: dag,
          resolveNodeLocation: resolveNode,
        },
      ],
    });

    assertValidSarif210(sarif, "multi-file-taint");
    const result = sarif.runs[0].results[0];
    assert.equal(result.properties?.proofDag, undefined, "includeRawProofDag must default to false");
    assert.ok(result.codeFlows && result.codeFlows.length === 1);

    // Collect all distinct (uri, startLine) pairs across emitted threadFlows
    const allLocs = result.codeFlows[0].threadFlows.flatMap((tf) => tf.locations);
    const uris = new Set(
      allLocs.map((l) => l.location?.physicalLocation?.artifactLocation?.uri),
    );
    assert.ok(uris.has("src/routes.ts"), "codeFlow must include origin file src/routes.ts");
    assert.ok(uris.has("src/service.ts"), "codeFlow must include intermediate file src/service.ts");
    assert.ok(uris.has("src/db.ts"), "codeFlow must include sink file src/db.ts");

    // Verify causal ordering in the full source->sink threadFlow
    const primaryFlow = result.codeFlows[0].threadFlows.find((tf) =>
      tf.locations.some((l) => l.location?.physicalLocation?.artifactLocation?.uri === "src/routes.ts"),
    );
    assert.ok(primaryFlow, "Expected a threadFlow originating at src/routes.ts");
    const hops = primaryFlow.locations.map(
      (l) => `${l.location.physicalLocation.artifactLocation.uri}:${l.location.physicalLocation.region.startLine}`,
    );
    assert.equal(hops[0], "src/routes.ts:4");
    assert.equal(hops[hops.length - 1], "src/db.ts:22");
    assert.ok(hops.includes("src/service.ts:11"));
    assert.ok(hops.includes("src/db.ts:19"));
  } finally {
    eng.dispose();
  }
});

test("buildSarifReport enforces bounded maxHops/maxFlows truncation and opt-in includeRawProofDag", () => {
  // Build a synthetic 20-hop linear chain + wide fan-in DAG covering all 6 ProofNode types
  const nodes = {};
  nodes["0"] = { type: "EdbFact", rel: "Root", key: ["pkg-0"] };
  for (let i = 1; i <= 19; i += 1) {
    nodes[String(i)] = {
      type: "RuleDerivation",
      rule_id: 0,
      rule_name: "dep.step",
      head: { rel: "Chain", key: [`pkg-${i}`] },
      premises: [i - 1],
    };
  }
  const deepDag = { version: 1, root: 19, nodes };

  const flows = proofDagToCodeFlows(deepDag, {
    maxHops: 6,
    maxFlows: 2,
    resolveNodeLocation: (node) => {
      const name = node.type === "EdbFact" ? node.key[0] : node.head.key[0];
      return { uri: `pkgs/${name}/package.json`, startLine: 1 };
    },
  });

  assert.equal(flows.length, 1);
  const tf = flows[0].threadFlows[0];
  assert.equal(tf.locations.length, 6, "Must clamp threadFlow locations strictly to maxHops=6");
  assert.equal(tf.locations[0].location.physicalLocation.artifactLocation.uri, "pkgs/pkg-0/package.json");
  assert.equal(tf.locations[5].location.physicalLocation.artifactLocation.uri, "pkgs/pkg-19/package.json");
  assert.equal(tf.properties?.truncated, true);
  assert.equal(tf.properties?.totalSteps, 20);
  assert.ok(String(flows[0].message?.text || "").includes("truncated"));

  // Wide fan-in DAG (8 leaves -> LatticeJoin -> Widened -> Narrowed + NegatedAbsence -> root)
  const wideNodes = {};
  const leafIds = [];
  for (let i = 0; i < 8; i += 1) {
    wideNodes[String(i)] = { type: "EdbFact", rel: "Leaf", key: [`L${i}`], value: String(i) };
    leafIds.push(i);
  }
  wideNodes["8"] = { type: "LatticeJoin", rel: "Bag", key: ["k"], value: ["0"], inputs: leafIds };
  wideNodes["9"] = {
    type: "Widened",
    rel: "Cnt",
    key: ["i"],
    prev_node: 8,
    trigger_node: 0,
    prev_value: { $interval: { lo: "0", hi: "1" } },
    trigger_value: { $interval: { lo: "0", hi: "2" } },
    joined_value: { $interval: { lo: "0", hi: "2" } },
    widened_value: { $interval: { lo: "0", hi: "64" } },
    upgrades_count: 2,
    threshold_k: 2,
  };
  wideNodes["10"] = {
    type: "Narrowed",
    rel: "Cnt",
    key: ["i"],
    prior_node: 9,
    rhs_node: 1,
    prior_value: { $interval: { lo: "0", hi: "64" } },
    rhs_value: { $interval: { lo: "0", hi: "10" } },
    narrowed_value: { $interval: { lo: "0", hi: "10" } },
    step: 1,
  };
  wideNodes["11"] = {
    type: "NegatedAbsence",
    rel: "Exempt",
    key_pattern: ["k"],
    reason: "absent_in_stratum",
  };
  wideNodes["12"] = {
    type: "RuleDerivation",
    rule_id: 1,
    rule_name: "alert.rule",
    head: { rel: "Alert", key: ["k"] },
    premises: [10],
    negations: [11],
  };
  const allKindsDag = { version: 1, root: 12, nodes: wideNodes };

  const defaultReport = buildSarifReport({
    maxFlows: 3,
    maxHops: 12,
    findings: [
      {
        ruleId: "LL-WIDE",
        message: "Wide proof test",
        location: { uri: "policy.dl", startLine: 10 },
        proofDag: allKindsDag,
      },
    ],
  });
  assertValidSarif210(defaultReport, "all-6-node-kinds-default");
  const rDefault = defaultReport.runs[0].results[0];
  assert.equal(rDefault.properties?.proofDag, undefined);
  assert.equal(rDefault.codeFlows[0].threadFlows.length, 3, "Must clamp threadFlows to maxFlows=3");
  assert.equal(rDefault.codeFlows[0].properties?.truncatedFlows, true);

  const optInReport = buildSarifReport({
    maxFlows: 3,
    maxHops: 12,
    includeRawProofDag: true,
    findings: [
      {
        ruleId: "LL-WIDE",
        message: "Wide proof test",
        location: { uri: "policy.dl", startLine: 10 },
        proofDag: allKindsDag,
      },
    ],
  });
  assertValidSarif210(optInReport, "all-6-node-kinds-opt-in");
  assert.deepEqual(optInReport.runs[0].results[0].properties?.proofDag, allKindsDag);

  const jsonText = serializeSarifReport(defaultReport);
  assert.ok(jsonText.endsWith("\n"));
  assert.deepEqual(JSON.parse(jsonText), defaultReport);
});

test("proofDagToCodeFlows stays fast and strictly bounded on a 20-layer diamond DAG (2^20 raw paths)", () => {
  const nodes = {};
  nodes["0"] = { type: "EdbFact", rel: "Root", key: ["d0"] };
  let id = 1;
  let prevA = 0;
  let prevB = 0;
  for (let layer = 1; layer <= 20; layer += 1) {
    const a = id++;
    const b = id++;
    nodes[String(a)] = {
      type: "RuleDerivation",
      rule_id: 0,
      rule_name: "diamond.left",
      head: { rel: "L", key: [`L${layer}`] },
      premises: prevA === prevB ? [prevA] : [prevA, prevB],
    };
    nodes[String(b)] = {
      type: "RuleDerivation",
      rule_id: 1,
      rule_name: "diamond.right",
      head: { rel: "R", key: [`R${layer}`] },
      premises: prevA === prevB ? [prevA] : [prevA, prevB],
    };
    prevA = a;
    prevB = b;
  }
  const root = id;
  nodes[String(root)] = {
    type: "LatticeJoin",
    rel: "Top",
    key: ["end"],
    value: ["1"],
    inputs: [prevA, prevB],
  };

  const t0 = performance.now();
  const report = buildSarifReport({
    maxFlows: 3,
    maxHops: 8,
    findings: [
      {
        ruleId: "LL-DIAMOND",
        message: "Diamond stress test",
        location: { uri: "diamond.dl", startLine: 1 },
        proofDag: { version: 1, root, nodes },
      },
    ],
  });
  const elapsedMs = performance.now() - t0;
  assert.ok(elapsedMs < 200, `Diamond DAG took too long: ${elapsedMs.toFixed(1)} ms`);
  assertValidSarif210(report, "diamond-20-layer");
  const cf = report.runs[0].results[0].codeFlows[0];
  assert.ok(cf.threadFlows.length >= 1 && cf.threadFlows.length <= 3);
  assert.equal(cf.properties?.truncatedFlows, true);
  assert.equal(cf.properties?.truncatedHops, true);
  for (const tf of cf.threadFlows) {
    assert.ok(tf.locations.length <= 8);
  }
});

test("buildSarifReport enforces OASIS schema invariants on regions, uniqueItems, URIs, and importance", () => {
  const report = buildSarifReport({
    tool: {
      name: "edge-tool",
      informationUri: "",
    },
    rules: [
      {
        id: "R-EDGE",
        tags: ["security", "security", "taint"],
        helpUri: "not a valid uri",
      },
    ],
    findings: [
      {
        ruleId: "R-EDGE",
        message: "Missing startLine and stale endColumn",
        locations: [
          { uri: "a.ts", startLine: 0, startColumn: 5 },
          { uri: "b.ts", startColumn: 5 },
          { uri: "c.ts", endLine: 10 },
          { uri: "d.ts", startLine: 10, endLine: 5, endColumn: 20 },
          {
            uri: "e.ts",
            startLine: 4,
            logicalLocations: [{ name: "foo" }, { name: "foo" }],
          },
        ],
        proofDag: {
          version: 1,
          root: 0,
          nodes: { "0": { type: "EdbFact", rel: "Src", key: ["x"] } },
        },
        resolveNodeLocation: () => ({
          uri: "e.ts",
          startLine: 4,
          importance: /** @type {any} */ ("bogus"),
        }),
      },
    ],
  });
  assertValidSarif210(report, "edge-schema-sanitization");
  const driver = report.runs[0].tool.driver;
  assert.equal(driver.informationUri, undefined);
  assert.deepEqual(driver.rules[0].properties?.tags, ["security", "taint"]);
  assert.equal(driver.rules[0].helpUri, undefined);
  const locs = report.runs[0].results[0].locations;
  assert.equal(locs[0].physicalLocation?.region, undefined);
  assert.equal(locs[1].physicalLocation?.region, undefined);
  assert.equal(locs[2].physicalLocation?.region, undefined);
  assert.deepEqual(locs[3].physicalLocation?.region, { startLine: 10 });
  assert.equal(locs[4].logicalLocations?.length, 1);
  assert.equal(
    report.runs[0].results[0].codeFlows[0].threadFlows[0].locations[0].importance,
    "essential",
  );
});

test("proofDagToCodeFlows handles 15,000-node chains, malformed/unknown nodes, and accurate truncatedHops", () => {
  // 1. 15,000-node linear chain must not overflow call stack
  const deepNodes = { "0": { type: "EdbFact", rel: "Seed", key: ["k0"] } };
  for (let i = 1; i <= 15000; i += 1) {
    deepNodes[String(i)] = {
      type: "RuleDerivation",
      rule_id: 0,
      head: { rel: "Step", key: [`k${i}`] },
      premises: [i - 1],
    };
  }
  const deepReport = buildSarifReport({
    maxHops: 6,
    maxFlows: 2,
    findings: [
      {
        ruleId: "LL-DEEP",
        message: "Deep chain",
        location: { uri: "deep.dl", startLine: 1 },
        proofDag: { version: 1, root: 15000, nodes: deepNodes },
      },
    ],
  });
  assertValidSarif210(deepReport, "deep-15k-chain");
  assert.equal(deepReport.runs[0].results[0].codeFlows[0].threadFlows[0].locations.length, 6);

  // 2. Unknown `Truncated` & malformed nodes must never throw
  const malformedCfs = proofDagToCodeFlows(
    /** @type {any} */ ({
      version: 1,
      root: 1,
      nodes: {
        "0": { type: "Truncated" },
        "1": {
          type: "RuleDerivation",
          rule_id: 0,
          head: { rel: "A", key: ["x"] },
          premises: [0],
        },
      },
    }),
  );
  assert.equal(malformedCfs.length, 1);
  assert.deepEqual(proofDagToCodeFlows(/** @type {any} */ ({ version: 1, root: null, nodes: {} })), []);

  // 3. Long candidate dropped by maxFlows must NOT set false-positive truncatedHops
  const mixedNodes = {
    "0": { type: "EdbFact", rel: "S", key: ["short"] },
    "1": { type: "EdbFact", rel: "S", key: ["l1"] },
    "2": { type: "RuleDerivation", rule_id: 0, head: { rel: "R", key: ["l2"] }, premises: [1] },
    "3": { type: "RuleDerivation", rule_id: 0, head: { rel: "R", key: ["l3"] }, premises: [2] },
    "4": { type: "RuleDerivation", rule_id: 0, head: { rel: "R", key: ["l4"] }, premises: [3] },
    "5": { type: "LatticeJoin", rel: "Top", key: ["k"], value: 1, inputs: [0, 4] },
  };
  const mixedCfs = proofDagToCodeFlows(
    { version: 1, root: 5, nodes: mixedNodes },
    { maxHops: 3, maxFlows: 1, fallbackLocation: { uri: "p.dl", startLine: 1 } },
  );
  assert.equal(mixedCfs[0].threadFlows.length, 1);
  assert.equal(mixedCfs[0].threadFlows[0].locations.length, 2);
  assert.equal(mixedCfs[0].properties?.truncatedHops, undefined);
  assert.equal(mixedCfs[0].properties?.truncatedFlows, true);
});

test("buildSarifReport preserves SarifLogicalLocation decoratedName (combined and standalone)", () => {
  const report = buildSarifReport({
    findings: [
      {
        ruleId: "LL-DECORATED",
        message: "Logical location decoratedName regression",
        location: {
          uri: "src/mod.ts",
          startLine: 10,
          logicalLocations: [
            { name: "check", decoratedName: "_Z5checkv", kind: "function" },
            { decoratedName: "_Z9onlyDecoEv", kind: "function" },
          ],
        },
      },
    ],
  });
  assertValidSarif210(report, "logical-decorated-name");
  const logicals = report.runs[0].results[0].locations[0].logicalLocations;
  assert.deepEqual(logicals, [
    { name: "check", decoratedName: "_Z5checkv", kind: "function" },
    { decoratedName: "_Z9onlyDecoEv", kind: "function" },
  ]);
});

