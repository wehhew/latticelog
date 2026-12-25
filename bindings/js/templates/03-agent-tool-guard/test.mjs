import assert from "node:assert/strict";
import test from "node:test";

import {
  SnapshotGuardSession,
  normalizeWorkspacePath,
} from "./index.mjs";

function makeSnapshot(overrides = {}) {
  return {
    pkgByDir: {
      "packages/core": "pkg-core",
      "packages/mid": "pkg-mid",
      "packages/public-sdk": "pkg-public-sdk",
      "packages/internal-cli": "pkg-internal-cli",
    },
    pkgDeps: [
      { consumer: "pkg-mid", dep: "pkg-core" },
      { consumer: "pkg-public-sdk", dep: "pkg-mid" },
    ],
    publicReleasePkgs: ["pkg-public-sdk"],
    symlinks: [
      { from: "docs/hop_a", to: "docs/hop_b" },
      { from: "docs/hop_b", to: "/etc/passwd", outside: true },
      { from: "docs/latest", to: "secrets/prod.key" },
    ],
    protectedPaths: ["Cargo.lock", "moon.mod"],
    ...overrides,
  };
}

test("Template 03: path normalization blocks backslash traversal, control chars, and case-variant secrets", () => {
  const ctrl = normalizeWorkspacePath("packages/core/foo\0bar.ts");
  assert.equal(ctrl.blockCode, "control_char_path");

  const trav = normalizeWorkspacePath("packages\\core\\..\\..\\..\\etc\\passwd");
  assert.equal(trav.blockCode, "path_traversal");

  const secretUpper = normalizeWorkspacePath("SECRETS/Prod-Token.PEM");
  assert.equal(secretUpper.blockCode, "secret_access");

  const ok = normalizeWorkspacePath("packages\\internal-cli\\.\\src\\main.ts");
  assert.equal(ok.blockCode, null);
  assert.equal(ok.normalized, "packages/internal-cli/src/main.ts");
});

test("Template 03: 2-hop symlink escape, symlink secret escape, release blast radius, What-If, and write-invalidation", () => {
  const session = new SnapshotGuardSession(makeSnapshot());
  try {
    assert.equal(session.snapshotRev, 1);

    // 1. Safe write inside non-release leaf package -> ALLOW
    const safe = session.guardToolCall("write_file", {
      path: "packages/internal-cli/src/index.ts",
    });
    assert.equal(safe.verdict, "allow");
    assert.equal(safe.toctou_protected, false);
    assert.equal(safe.enforcement_layer, "L1b-js-sdk-advisory");

    // 2. 2-hop symlink workspace escape -> DENY + Proof DAG
    const hop2 = session.guardToolCall("read_file", { path: "docs/hop_a" });
    assert.equal(hop2.verdict, "deny");
    assert.equal(hop2.toctou_protected, false);
    assert.ok(hop2.reasons.some((r) => r.code === "symlink_workspace_escape"));
    assert.ok(hop2.reasons[0].proof !== null);

    // 3. Symlink secret escape -> DENY + Proof DAG
    const secLink = session.guardToolCall("read_file", { path: "docs/latest" });
    assert.equal(secLink.verdict, "deny");
    assert.ok(secLink.reasons.some((r) => r.code === "symlink_secret_escape"));

    // 4. Transitive release blast radius (pkg-core <- pkg-mid <- pkg-public-sdk) + withFork What-If hint
    const blast = session.guardToolCall("delete_file", {
      path: "packages/core/src/kernel.ts",
    });
    assert.equal(blast.verdict, "deny");
    assert.ok(blast.reasons.some((r) => r.code === "transitive_release_impact"));
    assert.ok(blast.reasons[0].proof !== null);
    assert.equal(blast.whatIfHint?.wouldAllow, true);

    // 5. Write-invalidation: writing normal source does NOT rebuild; writing manifest DOES rebuild & dispose old base
    const noInv = session.invalidateOnWrite("packages/internal-cli/src/a.ts", () =>
      makeSnapshot(),
    );
    assert.equal(noInv.invalidated, false);
    assert.equal(noInv.snapshotRev, 1);

    const inv = session.invalidateOnWrite("packages/mid/moon.pkg", () =>
      makeSnapshot({
        pkgDeps: [], // Suppose dependency on pkg-core was removed in updated manifest
      }),
    );
    assert.equal(inv.invalidated, true);
    assert.equal(inv.snapshotRev, 2);

    // After snapshot rebuild, deleting packages/core no longer hits pkg-public-sdk
    const afterRebuild = session.guardToolCall("delete_file", {
      path: "packages/core/src/kernel.ts",
    });
    assert.equal(afterRebuild.verdict, "allow");
    assert.equal(afterRebuild.snapshotRev, 2);
  } finally {
    session.dispose();
  }
});
