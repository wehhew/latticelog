import assert from "node:assert/strict";
import test from "node:test";

import { Engine } from "../../dist/index.js";
import { loadWasmRuntime, supportsWasmRuntime } from "../../dist/wasm-node.js";
import {
  collectSbomReport,
  createSbomGateEngine,
  parseSpdxExpression,
  renderGitHubStepSummary,
  simulateVexWhatIf,
} from "./index.mjs";

const SAMPLE_NPM_LOCK_V3 = {
  name: "acme-app",
  version: "1.0.0",
  lockfileVersion: 3,
  packages: {
    "": {
      name: "acme-app",
      version: "1.0.0",
      dependencies: {
        "@acme/shared": "*",
        "dual-licensed": "^1.0.0",
        "nested-safe": "^1.0.0",
        "mixed-copyleft": "^2.0.0",
        "nested-banned": "^1.0.0",
        "llvm-helper": "^1.0.0",
      },
    },
    "packages/shared": {
      name: "@acme/shared",
      version: "1.0.0",
      license: "MIT",
      dependencies: {
        "deep-parser": "^1.2.3",
      },
      peerDependencies: {
        "opt-peer": "^1.0.0",
      },
      peerDependenciesMeta: {
        "opt-peer": { optional: true },
      },
    },
    "node_modules/@acme/shared": {
      resolved: "packages/shared",
      link: true,
    },
    "node_modules/deep-parser": {
      name: "deep-parser",
      version: "1.2.3",
      license: "MIT",
    },
    "node_modules/dual-licensed": {
      name: "dual-licensed",
      version: "1.0.0",
      license: "(MIT OR GPL-3.0-only)",
    },
    "node_modules/nested-safe": {
      name: "nested-safe",
      version: "1.0.0",
      license: "(MIT OR GPL-3.0-only) AND Apache-2.0",
    },
    "node_modules/mixed-copyleft": {
      name: "mixed-copyleft",
      version: "2.0.0",
      license: "MIT AND GPL-3.0-only",
    },
    "node_modules/nested-banned": {
      name: "nested-banned",
      version: "1.0.0",
      license: "(MIT AND GPL-3.0-only) OR AGPL-3.0-only",
    },
    "node_modules/llvm-helper": {
      name: "llvm-helper",
      version: "1.0.0",
      license: "Apache-2.0 WITH LLVM-exception",
    },
  },
};

const SAMPLE_CYCLONEDX_15 = {
  bomFormat: "CycloneDX",
  specVersion: "1.5",
  metadata: {
    component: {
      "bom-ref": "pkg:npm/acme-svc@1.0.0",
      name: "acme-svc",
    },
  },
  components: [
    {
      "bom-ref": "pkg:npm/acme-svc@1.0.0",
      name: "acme-svc",
      licenses: [{ license: { id: "Apache-2.0" } }],
    },
    {
      "bom-ref": "pkg:npm/xml-core@3.1.0",
      name: "xml-core",
      licenses: [{ expression: "MIT OR GPL-3.0-only" }],
    },
    {
      "bom-ref": "pkg:npm/strict-gpl@0.9.0",
      name: "strict-gpl",
      licenses: [{ license: { id: "GPL-3.0-only" } }],
    },
  ],
  dependencies: [
    { ref: "pkg:npm/acme-svc@1.0.0", dependsOn: ["pkg:npm/xml-core@3.1.0"] },
    { ref: "pkg:npm/xml-core@3.1.0", dependsOn: ["pkg:npm/strict-gpl@0.9.0"] },
  ],
};

test("SPDX DNF parser handles nested OR/AND/WITH expressions exactly", () => {
  assert.deepEqual(parseSpdxExpression("(MIT OR GPL-3.0-only)"), {
    branches: [["MIT"], ["GPL-3.0-only"]],
  });
  assert.deepEqual(parseSpdxExpression("(MIT OR GPL-3.0-only) AND Apache-2.0"), {
    branches: [
      ["MIT", "Apache-2.0"],
      ["GPL-3.0-only", "Apache-2.0"],
    ],
  });
  assert.deepEqual(parseSpdxExpression("(MIT AND GPL-3.0-only) OR AGPL-3.0-only"), {
    branches: [["MIT", "GPL-3.0-only"], ["AGPL-3.0-only"]],
  });
  assert.deepEqual(parseSpdxExpression("Apache-2.0 WITH LLVM-exception"), {
    branches: [["Apache-2.0 WITH LLVM-exception"]],
  });
  assert.throws(() => parseSpdxExpression("MIT Apache-2.0"), /trailing token/);
  assert.throws(() => parseSpdxExpression("(MIT OR Apache-2.0"), /missing closing/);
  assert.throws(() => parseSpdxExpression("MIT OR )"), /unexpected/);
});

test("Template 01: package-lock v3 link:true + optional peer + nested SPDX + OSV + VEX What-If + Step Summary", () => {
  const eng = createSbomGateEngine({
    npmLockfile: SAMPLE_NPM_LOCK_V3,
    osvAdvisories: [
      { pkg: "deep-parser@1.2.3", cve: "GHSA-2026-9999", severity: "CRITICAL" },
    ],
  });
  try {
    const report = collectSbomReport(eng);
    assert.equal(report.verdict, "FAIL");
    // Transitive CVE through workspace `link: true` package at exact 2 hops
    assert.equal(report.vulns.length, 1);
    assert.equal(report.vulns[0].pkg, "deep-parser@1.2.3");
    assert.equal(report.vulns[0].hops, 2);
    assert.ok(report.vulns[0].proof !== null);
    assert.ok(report.vulns[0].proofSummary.includes("VulnFinding"));

    // Flagged packages: ONLY `mixed-copyleft@2.0.0` (GPL-3.0-only) and `nested-banned@1.0.0` (GPL-3.0-only + AGPL-3.0-only).
    // Compliant: `dual-licensed`, `nested-safe` ((MIT OR GPL) AND Apache-2.0), and `llvm-helper` (WITH).
    const flaggedPkgs = new Set(report.licenses.map((l) => l.pkg));
    assert.deepEqual(
      [...flaggedPkgs].sort(),
      ["mixed-copyleft@2.0.0", "nested-banned@1.0.0"],
    );
    assert.ok(report.licenses.every((l) => l.proof !== null));

    // VEX What-If clears the CVE in child fork without mutating parent
    const whatIf = simulateVexWhatIf(eng, [
      { pkg: "deep-parser@1.2.3", cve: "GHSA-2026-9999" },
    ]);
    assert.equal(whatIf.resolvedVulns.length, 1);
    assert.equal(whatIf.remainingVulns.length, 0);
    assert.equal(whatIf.parentIsolated, true);

    const md = renderGitHubStepSummary(report, whatIf);
    assert.ok(md.includes("## LatticeLog SBOM Policy Gate: FAIL"));
    assert.ok(md.includes("GHSA-2026-9999"));
    assert.ok(md.includes("mixed-copyleft@2.0.0"));
    assert.ok(md.includes("nested-banned@1.0.0"));
    assert.ok(md.includes("Parent session isolated: `true`"));
  } finally {
    eng.dispose();
  }
});

test("Template 01: CycloneDX 1.5 ingested via loadJsonShred (JS ESM + Wasm-GC parity)", async () => {
  const runWithFactory = (factory) => {
    const eng = createSbomGateEngine({
      engineFactory: factory,
      cyclonedxBom: SAMPLE_CYCLONEDX_15,
      osvAdvisories: [
        { pkg: "pkg:npm/strict-gpl@0.9.0", cve: "CVE-2026-4242", severity: "HIGH" },
      ],
    });
    try {
      const report = collectSbomReport(eng);
      assert.equal(report.verdict, "FAIL");
      assert.equal(report.vulns.length, 1);
      assert.equal(report.vulns[0].hops, 2);
      assert.equal(report.licenses.length, 1);
      assert.equal(report.licenses[0].pkg, "pkg:npm/strict-gpl@0.9.0");
      assert.ok(report.vulns[0].proof !== null);
      return JSON.stringify({ vulns: report.vulns, licenses: report.licenses });
    } finally {
      eng.dispose();
    }
  };

  const jsOut = runWithFactory(() => new Engine({ enableProvenance: true }));
  if (supportsWasmRuntime()) {
    const rt = await loadWasmRuntime();
    const wasmOut = runWithFactory(() =>
      rt.createEngine({ enableProvenance: true }),
    );
    assert.equal(wasmOut, jsOut);
  }
});

test("Template 01: multi-hop SBOM SARIF 2.1.0 resolves distinct per-hop manifests & CLI --sarif", async () => {
  const { execFileSync } = await import("node:child_process");
  const fs = await import("node:fs");
  const { createRequire } = await import("node:module");
  const os = await import("node:os");
  const path = await import("node:path");
  const {
    buildSbomSarifReport,
    extractNpmLockfileLocations,
  } = await import("./index.mjs");
  const { isStandardThreadFlowKind } = await import("../../dist/sarif.js");

  const eng = createSbomGateEngine({
    npmLockfile: SAMPLE_NPM_LOCK_V3,
    osvAdvisories: [
      { pkg: "deep-parser@1.2.3", cve: "GHSA-2026-9999", severity: "CRITICAL" },
    ],
  });
  try {
    const report = collectSbomReport(eng);
    const pkgLocations = extractNpmLockfileLocations(SAMPLE_NPM_LOCK_V3);
    const sarif = buildSbomSarifReport(report, { pkgLocations });

    assert.equal(sarif.version, "2.1.0");
    assert.equal(sarif.runs.length, 1);
    const vulnRes = sarif.runs[0].results.find((r) => r.ruleId === "LL-SBOM-VULN");
    assert.ok(vulnRes, "Expected LL-SBOM-VULN result");
    assert.equal(vulnRes.properties?.proofDag, undefined, "raw proofDag must be opt-in");
    assert.ok(vulnRes.codeFlows && vulnRes.codeFlows.length === 1);

    const hops = vulnRes.codeFlows[0].threadFlows[0].locations;
    const uris = hops.map((h) => h.location?.physicalLocation?.artifactLocation?.uri);
    assert.ok(uris.includes("package.json"), `Missing root manifest in hops: ${uris}`);
    assert.ok(
      uris.includes("packages/shared/package.json"),
      `Missing intermediate workspace manifest in hops: ${uris}`,
    );
    assert.ok(
      uris.includes("node_modules/deep-parser/package.json"),
      `Missing vulnerable leaf manifest in hops: ${uris}`,
    );
    for (const h of hops) {
      for (const k of h.kinds ?? []) {
        assert.equal(isStandardThreadFlowKind(k), true, `Non-standard SARIF kind: ${k}`);
      }
    }

    // Regression: spaces in manifestUri must be encoded once (%20), never double-encoded (%2520)
    const spaceSarif = buildSbomSarifReport(report, {
      manifestUri: "my dir/package lock.json",
    });
    const spaceVuln = spaceSarif.runs[0].results.find((r) => r.ruleId === "LL-SBOM-VULN");
    assert.equal(
      spaceVuln.locations[0].physicalLocation.artifactLocation.uri,
      "my%20dir/package%20lock.json",
    );
    for (const h of spaceVuln.codeFlows[0].threadFlows[0].locations) {
      assert.equal(
        h.location.physicalLocation.artifactLocation.uri,
        "my%20dir/package%20lock.json",
      );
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
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "ll-sbom-sarif-"));
    try {
      const lockPath = path.join(tmpDir, "package-lock.json");
      const advPath = path.join(tmpDir, "advisories.json");
      const outPath = path.join(tmpDir, "sbom.sarif");
      fs.writeFileSync(lockPath, JSON.stringify(SAMPLE_NPM_LOCK_V3, null, 2), "utf8");
      fs.writeFileSync(
        advPath,
        JSON.stringify([{ pkg: "deep-parser@1.2.3", cve: "GHSA-2026-9999", severity: "CRITICAL" }]),
        "utf8",
      );
      const { fileURLToPath } = await import("node:url");
      const cliPath = path.join(path.dirname(fileURLToPath(import.meta.url)), "cli.mjs");
      let exitCode = 0;
      try {
        execFileSync(
          process.execPath,
          [cliPath, "--lockfile", lockPath, "--advisories", advPath, "--sarif", outPath],
          { encoding: "utf8" },
        );
      } catch (err) {
        exitCode = err.status ?? 2;
      }
      assert.equal(exitCode, 1, "CLI must exit 1 on SBOM violations while writing SARIF");
      const written = JSON.parse(fs.readFileSync(outPath, "utf8"));
      assert.equal(written.version, "2.1.0");
      assert.ok(written.runs[0].results.some((r) => r.ruleId === "LL-SBOM-VULN"));
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  } finally {
    eng.dispose();
  }
});
