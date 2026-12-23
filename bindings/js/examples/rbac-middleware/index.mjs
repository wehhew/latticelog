#!/usr/bin/env node
/**
 * Production template 2: Web-Standard Request RBAC Policy Middleware
 * (compatible with Cloudflare Workers, Deno, Bun, Node Fetch, and Express adapters).
 *
 * In external consumer projects, replace relative dist import with:
 *   import { LatticeEngine } from '@latticelog/core';
 */

import assert from 'node:assert/strict';
import { LatticeEngine } from '../../dist/index.js';

const RBAC_POLICY_DSL = `
  rel UserRole(user: Str, role: Str).
  rel RoleInherits(child: Str, parent: Str).
  rel RolePerm(role: Str, action: Str, resource: Str).
  rel ExplicitDeny(user: Str, action: Str, resource: Str).

  rel EffectiveRole(user: Str, role: Str).
  EffectiveRole(u, r) :- UserRole(u, r).
  EffectiveRole(u, p) :- EffectiveRole(u, c), RoleInherits(c, p).

  rel Granted(user: Str, action: Str, resource: Str).
  Granted(u, act, res) :- EffectiveRole(u, r), RolePerm(r, act, res).

  rel Allowed(user: Str, action: Str, resource: Str).
  Allowed(u, act, res) :- Granted(u, act, res), not ExplicitDeny(u, act, res).

  rel DeniedByOverride(user: Str, action: Str, resource: Str).
  DeniedByOverride(u, act, res) :- Granted(u, act, res), ExplicitDeny(u, act, res).
`;

/**
 * Compiles a reusable RBAC policy engine and returns a Web-standard middleware
 * evaluator accepting any standard `Request` (headers: `x-user`, method, pathname).
 */
export function createRbacAuthorizer(policyFacts) {
  const engine = new LatticeEngine({ enableProvenance: true });
  engine.loadProgram(RBAC_POLICY_DSL);
  engine.loadJsonRows('UserRole', policyFacts.userRoles);
  engine.loadJsonRows('RoleInherits', policyFacts.roleInherits);
  engine.loadJsonRows('RolePerm', policyFacts.rolePerms);
  engine.loadJsonRows('ExplicitDeny', policyFacts.explicitDenies ?? []);
  engine.run();

  return {
    authorize(request) {
      const user = request.headers.get('x-user') ?? '';
      const action = request.method.toUpperCase();
      const resource = new URL(request.url).pathname;

      const allowProof = engine.explain('Allowed', [user, action, resource]);
      if (allowProof !== null) {
        return {
          allowed: true,
          reason: 'granted_via_role_hierarchy',
          user,
          action,
          resource,
          proof: allowProof,
        };
      }

      const overrideProof = engine.explain('DeniedByOverride', [user, action, resource]);
      return {
        allowed: false,
        reason: overrideProof ? 'explicit_deny_override' : 'no_matching_grant',
        user,
        action,
        resource,
        proof: overrideProof,
      };
    },
    close() {
      engine.close();
    },
  };
}

const authorizer = createRbacAuthorizer({
  userRoles: [
    { user: 'alice', role: 'sre-lead' },
    { user: 'bob', role: 'sre-lead' },
    { user: 'carol', role: 'viewer' },
  ],
  roleInherits: [
    { child: 'sre-lead', parent: 'deployer' },
    { child: 'deployer', parent: 'viewer' },
  ],
  rolePerms: [
    { role: 'viewer', action: 'GET', resource: '/api/deployments' },
    { role: 'deployer', action: 'POST', resource: '/api/deployments' },
  ],
  explicitDenies: [
    { user: 'bob', action: 'POST', resource: '/api/deployments' },
  ],
});

try {
  const aliceRes = authorizer.authorize(
    new Request('https://internal.example/api/deployments', {
      method: 'POST',
      headers: { 'x-user': 'alice' },
    }),
  );
  const bobRes = authorizer.authorize(
    new Request('https://internal.example/api/deployments', {
      method: 'POST',
      headers: { 'x-user': 'bob' },
    }),
  );
  const carolRes = authorizer.authorize(
    new Request('https://internal.example/api/deployments', {
      method: 'POST',
      headers: { 'x-user': 'carol' },
    }),
  );

  assert.strictEqual(aliceRes.allowed, true);
  assert.ok(aliceRes.proof && Object.values(aliceRes.proof.nodes).some((n) => n.type === 'NegatedAbsence'));
  assert.strictEqual(bobRes.allowed, false);
  assert.strictEqual(bobRes.reason, 'explicit_deny_override');
  assert.ok(bobRes.proof !== null);
  assert.strictEqual(carolRes.allowed, false);
  assert.strictEqual(carolRes.reason, 'no_matching_grant');

  console.log(
    JSON.stringify(
      {
        example: 'rbac-middleware',
        alice: { allowed: aliceRes.allowed, reason: aliceRes.reason, proofNodes: Object.keys(aliceRes.proof.nodes).length },
        bob: { allowed: bobRes.allowed, reason: bobRes.reason, proofNodes: Object.keys(bobRes.proof.nodes).length },
        carol: { allowed: carolRes.allowed, reason: carolRes.reason },
      },
      null,
      2,
    ),
  );
} finally {
  authorizer.close();
}
