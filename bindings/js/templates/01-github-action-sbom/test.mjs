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
