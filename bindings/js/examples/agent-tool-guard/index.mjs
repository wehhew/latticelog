#!/usr/bin/env node
/**
 * Production template 3: PreToolUse-Style Deterministic Agent Tool Guardrail.
 *
 * Catches multi-hop workspace hazards that static prefix rules miss:
 *   1. 2+ hop symlink secret escapes (`LinkReach` / `LinkHops` Min<Int>)
 *   2. Transitive reverse-dependency blast radius into public release packages (`PkgReach` / `PkgHops`)
 * Also demonstrates `fork()` counterfactual What-If verification with zero parent mutation.
 *
 * In external consumer projects, replace relative dist import with:
 *   import { LatticeEngine } from '@latticelog/core';
 */

import assert from 'node:assert/strict';
import { LatticeEngine } from '../../dist/index.js';

const AGENT_GUARD_DSL = `
  rel Target(path: Str).
  rel SymlinkEdge(src: Str, dst: Str).
  rel SecretPath(path: Str).
  rel UserApprovedPath(path: Str).
  rel FileInPkg(path: Str, pkg: Str).
  rel PkgDep(pkg: Str, dep: Str).
  rel PublicReleasePkg(pkg: Str).

  rel LinkReach(src: Str, dst: Str).
  LinkReach(t, d) :- Target(t), SymlinkEdge(t, d).
  LinkReach(t, d) :- LinkReach(t, m), SymlinkEdge(m, d).

  lat LinkHops(src: Str, dst: Str; hops: Min<Int>).
  LinkHops(t, d; 1) :- Target(t), SymlinkEdge(t, d).
  LinkHops(t, d; h + 1) :- LinkHops(t, m; h), SymlinkEdge(m, d).

  rel IndirectSecretAccess(target: Str, secret: Str).
  IndirectSecretAccess(t, s) :- LinkReach(t, s), SecretPath(s), not UserApprovedPath(s).

  rel TouchedPkg(target: Str, pkg: Str).
  TouchedPkg(t, p) :- Target(t), FileInPkg(t, p).

  rel PkgReach(src_pkg: Str, downstream: Str).
  PkgReach(p, u) :- TouchedPkg(_, p), PkgDep(u, p).
  PkgReach(p, u) :- PkgReach(p, m), PkgDep(u, m).

  lat PkgHops(src_pkg: Str, downstream: Str; hops: Min<Int>).
  PkgHops(p, u; 1) :- TouchedPkg(_, p), PkgDep(u, p).
  PkgHops(p, u; h + 1) :- PkgHops(p, m; h), PkgDep(u, m).

  rel ReleaseImpact(target: Str, pub_pkg: Str).
  ReleaseImpact(t, pub) :- TouchedPkg(t, p), PkgReach(p, pub), PublicReleasePkg(pub).

  rel DenyReason(code: Str, target: Str, evidence: Str).
  DenyReason("symlink_secret_escape", t, s) :- IndirectSecretAccess(t, s).
  DenyReason("transitive_release_impact", t, pub) :- ReleaseImpact(t, pub).
`;

export function evaluateToolEvent(event) {
  const engine = new LatticeEngine({ enableProvenance: true });
  try {
    engine.loadProgram(AGENT_GUARD_DSL);
    engine.loadJsonRows('Target', event.targets.map((path) => ({ path })));
    engine.loadJsonRows('SymlinkEdge', event.symlinks);
    engine.loadJsonRows('SecretPath', event.secrets.map((path) => ({ path })));
    engine.loadJsonRows('UserApprovedPath', (event.approvedPaths ?? []).map((path) => ({ path })));
    engine.loadJsonRows('FileInPkg', event.fileInPkg);
    engine.loadJsonRows('PkgDep', event.pkgDeps);
    engine.loadJsonRows('PublicReleasePkg', event.publicReleasePkgs.map((pkg) => ({ pkg })));

    const stats = engine.run();
    const violations = engine.query('DenyReason');
    const proofs = violations.map((v) => ({
      violation: v,
      dag: engine.explain('DenyReason', [v.code, v.target, v.evidence]),
    }));

    // Counterfactual What-If: what if the symlink hop is removed AND user approves nothing?
    const whatIf = engine.fork();
    let afterBreakingLink;
    try {
      whatIf.retractKey('SymlinkEdge', ['tmp/link_b', 'secrets/.env.prod']);
      whatIf.run();
      afterBreakingLink = whatIf.query('DenyReason');
    } finally {
      whatIf.close();
    }

    return {
      decision: violations.length > 0 ? 'DENY' : 'ALLOW',
      violations,
      proofCounts: proofs.map((p) => (p.dag ? Object.keys(p.dag.nodes).length : 0)),
      stats,
      whatIfAfterBreakingSymlink: {
        remainingViolations: afterBreakingLink.map((v) => v.code),
        parentStillDenied: engine.query('DenyReason').length === violations.length,
      },
    };
  } finally {
    engine.close();
  }
}

const sampleEvent = {
  tool: 'edit_and_read',
  targets: ['docs/link_a', 'packages/core-auth/token.mbt'],
  symlinks: [
    { src: 'docs/link_a', dst: 'tmp/link_b' },
    { src: 'tmp/link_b', dst: 'secrets/.env.prod' },
  ],
  secrets: ['secrets/.env.prod'],
  fileInPkg: [{ path: 'packages/core-auth/token.mbt', pkg: 'core-auth' }],
  pkgDeps: [
    { pkg: 'sdk-client', dep: 'core-auth' },
    { pkg: 'public-cli', dep: 'sdk-client' },
  ],
  publicReleasePkgs: ['public-cli'],
};

const out = evaluateToolEvent(sampleEvent);
assert.strictEqual(out.decision, 'DENY');
assert.strictEqual(out.violations.length, 2);
assert.ok(out.violations.some((v) => v.code === 'symlink_secret_escape'));
assert.ok(out.violations.some((v) => v.code === 'transitive_release_impact'));
assert.ok(out.proofCounts.every((n) => n > 0));
assert.deepStrictEqual(out.whatIfAfterBreakingSymlink.remainingViolations, ['transitive_release_impact']);
assert.strictEqual(out.whatIfAfterBreakingSymlink.parentStillDenied, true);

console.log(
  JSON.stringify(
    {
      example: 'agent-tool-guard',
      decision: out.decision,
      violations: out.violations,
      proofNodeCounts: out.proofCounts,
      whatIf: out.whatIfAfterBreakingSymlink,
    },
    null,
    2,
  ),
);
