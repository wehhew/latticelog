#!/usr/bin/env node
/**
 * Production template 1: CycloneDX 1.5 SBOM CI Gate + What-If VEX Simulation.
 *
 * In external consumer projects, replace relative dist imports with:
 *   import { LatticeEngine } from '@latticelog/core';
 *   import { shredSpec, shredRule, step, expr } from '@latticelog/core/shred';
 */

import assert from 'node:assert/strict';
import { LatticeEngine } from '../../dist/index.js';
import { expr, shredRule, shredSpec, step } from '../../dist/shred.js';

const SBOM_POLICY_DSL = `
  rel Root(pkg: Str).
  rel Pkg(pkg: Str, name: Str, version: Str).
  rel PkgLic(pkg: Str, lic: Str).
  rel Dep(src: Str, dst: Str).
  rel Cve(pkg: Str, cve: Str, sev: Str).
  rel VexExempt(pkg: Str, cve: Str).
  rel StrongCopyleft(lic: Str).
  rel Permissive(lic: Str).

  StrongCopyleft("GPL-3.0-only").
  StrongCopyleft("AGPL-3.0-only").
  Permissive("MIT").
  Permissive("Apache-2.0").

  lat ProdDist(pkg: Str; hops: Min<Int>).
  ProdDist(r; 0) :- Root(r).
  ProdDist(dst; h + 1) :- ProdDist(src; h), Dep(src, dst).

  lat TransLic(pkg: Str; lics: SetUnion).
  TransLic(p; set[l]) :- PkgLic(p, l), ProdDist(p; _).
  TransLic(src; s) :- Dep(src, dst), ProdDist(src; _), TransLic(dst; s).

  rel CopyleftRisk(pkg: Str, lic: Str).
  CopyleftRisk(p, l) :- TransLic(p; s), StrongCopyleft(l), l in s.

  rel LicenseConflict(root: Str, root_lic: Str, bad_lic: Str).
  LicenseConflict(r, rl, bl) :- Root(r), PkgLic(r, rl), Permissive(rl), CopyleftRisk(r, bl).

  rel ActiveCve(pkg: Str, cve: Str, sev: Str).
  ActiveCve(p, cve, sev) :- Cve(p, cve, sev), not VexExempt(p, cve).

  rel VulnImpact(pkg: Str, origin: Str, cve: Str, sev: Str).
  VulnImpact(p, p, cve, sev) :- ActiveCve(p, cve, sev), ProdDist(p; _).
  VulnImpact(src, orig, cve, sev) :- Dep(src, dst), ProdDist(src; _), VulnImpact(dst, orig, cve, sev).
`;

const CYCLONEDX_SHRED_SPEC = shredSpec([
  shredRule()
    .path(step.field('metadata'), step.field('component'))
    .rel('Root')
    .cols(expr.field('bom-ref'))
    .bind('rootRef', expr.field('bom-ref'))
    .child(
      shredRule()
        .rel('Pkg')
        .cols(expr.field('bom-ref'), expr.field('name'), expr.field('version')),
    )
    .child(
      shredRule()
        .path(step.field('licenses'), step.eachElem())
        .rel('PkgLic')
        .cols(
          expr.ctx('rootRef'),
          expr.coalesce(
            expr.path('license', 'id'),
            expr.path('license', 'name'),
            expr.const('NOASSERTION'),
          ),
        )
        .optional(),
    ),
  shredRule()
    .path(step.field('components'), step.eachElem())
    .rel('Pkg')
    .cols(expr.field('bom-ref'), expr.field('name'), expr.field('version'))
    .bind('pkgRef', expr.field('bom-ref'))
    .child(
      shredRule()
        .path(step.field('licenses'), step.eachElem())
        .rel('PkgLic')
        .cols(
          expr.ctx('pkgRef'),
          expr.coalesce(
            expr.path('license', 'id'),
            expr.path('license', 'name'),
            expr.const('NOASSERTION'),
          ),
        )
        .optional(),
    ),
  shredRule()
    .path(step.field('dependencies'), step.eachElem())
    .bind('src', expr.field('ref'))
    .child(
      shredRule()
        .path(step.field('dependsOn'), step.eachElem())
        .rel('Dep')
        .cols(expr.ctx('src'), expr.self())
        .optional(),
    ),
  shredRule()
    .path(step.field('vulnerabilities'), step.eachElem())
    .bind('cveId', expr.field('id'))
    .bind(
      'sev',
      expr.coalesce(
        expr.path('advisory', 'severity'),
        expr.field('severity'),
        expr.const('high'),
      ),
    )
    .child(
      shredRule()
        .path(step.field('affects'), step.eachElem())
        .rel('Cve')
        .cols(expr.field('ref'), expr.ctx('cveId'), expr.ctx('sev'))
        .optional(),
    )
    .optional(),
]);

const SAMPLE_CYCLONEDX = {
  bomFormat: 'CycloneDX',
  specVersion: '1.5',
  metadata: {
    component: {
      'bom-ref': 'payment-api@2.1.0',
      name: 'payment-api',
      version: '2.1.0',
      licenses: [{ license: { id: 'MIT' } }],
    },
  },
  components: [
    {
      'bom-ref': 'auth-sdk@1.4.0',
      name: 'auth-sdk',
      version: '1.4.0',
      licenses: [{ license: { id: 'Apache-2.0' } }],
    },
    {
      'bom-ref': 'asn1-codec@0.9.1',
      name: 'asn1-codec',
      version: '0.9.1',
      licenses: [{ license: { id: 'MIT' } }],
    },
    {
      'bom-ref': 'pdf-renderer@3.0.0',
      name: 'pdf-renderer',
      version: '3.0.0',
      licenses: [{ license: { id: 'AGPL-3.0-only' } }],
    },
  ],
  dependencies: [
    { ref: 'payment-api@2.1.0', dependsOn: ['auth-sdk@1.4.0', 'pdf-renderer@3.0.0'] },
    { ref: 'auth-sdk@1.4.0', dependsOn: ['asn1-codec@0.9.1'] },
    { ref: 'asn1-codec@0.9.1', dependsOn: ['auth-sdk@1.4.0'] }, // deliberate cycle
  ],
  vulnerabilities: [
    {
      id: 'CVE-2026-4242',
      severity: 'critical',
      affects: [{ ref: 'asn1-codec@0.9.1' }],
    },
  ],
};

export function runSbomGate(sbomDoc = SAMPLE_CYCLONEDX) {
  const engine = new LatticeEngine({ enableProvenance: true });
  try {
    engine.loadProgram(SBOM_POLICY_DSL);
    const inserted = engine.loadJsonShred(sbomDoc, CYCLONEDX_SHRED_SPEC);
    const stats = engine.run();

    const prodDist = engine.query('ProdDist', { intEncoding: 'number' });
    const licenseConflicts = engine.query('LicenseConflict');
    const vulnImpacts = engine.query('VulnImpact');
    const rootVulnProof = engine.explain('VulnImpact', [
      'payment-api@2.1.0',
      'asn1-codec@0.9.1',
      'CVE-2026-4242',
      'critical',
    ]);

    // Counterfactual What-If: apply VEX exemption on a forked branch (parent untouched)
    const whatIf = engine.fork();
    let whatIfVulns;
    try {
      whatIf.loadJsonRows('VexExempt', [
        { pkg: 'asn1-codec@0.9.1', cve: 'CVE-2026-4242' },
      ]);
      whatIf.run();
      whatIfVulns = whatIf.query('VulnImpact');
    } finally {
      whatIf.close();
    }

    const parentVulnsAfterFork = engine.query('VulnImpact');
    return {
      inserted,
      stats,
      prodDist,
      licenseConflicts,
      vulnImpacts,
      rootVulnProofNodes: rootVulnProof ? Object.keys(rootVulnProof.nodes).length : 0,
      whatIfVulnsCount: whatIfVulns.length,
      parentVulnsStillIntact: parentVulnsAfterFork.length === vulnImpacts.length,
    };
  } finally {
    engine.close();
  }
}

const result = runSbomGate();
assert.strictEqual(result.licenseConflicts.length, 1);
assert.strictEqual(result.licenseConflicts[0].bad_lic, 'AGPL-3.0-only');
assert.strictEqual(result.vulnImpacts.length, 3);
assert.ok(result.rootVulnProofNodes > 0, 'Expected non-empty Why-Provenance DAG');
assert.strictEqual(result.whatIfVulnsCount, 0, 'VEX exemption should clear VulnImpact in fork');
assert.strictEqual(result.parentVulnsStillIntact, true, 'Parent engine must remain isolated');

console.log(
  JSON.stringify(
    {
      example: 'sbom-gate',
      decision: result.vulnImpacts.length > 0 || result.licenseConflicts.length > 0 ? 'DENY' : 'ALLOW',
      vulnImpacts: result.vulnImpacts.length,
      licenseConflicts: result.licenseConflicts.length,
      rootVulnProofNodes: result.rootVulnProofNodes,
      whatIfAfterVex: { vulnImpacts: result.whatIfVulnsCount, parentIsolated: result.parentVulnsStillIntact },
    },
    null,
    2,
  ),
);
