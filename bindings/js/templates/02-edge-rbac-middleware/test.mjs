import assert from "node:assert/strict";
import test from "node:test";

import { EdgeRbacPolicy } from "./index.mjs";

const SAMPLE_POLICY = {
  roleInherits: [
    { child: "sre-lead", parent: "platform-admin" },
    { child: "platform-admin", parent: "deployer" },
    { child: "intern", parent: "viewer" },
  ],
  userRoles: [
    { user: "alice", role: "sre-lead" },
    { user: "bob", role: "intern" },
    { user: "mallory", role: "deployer" },
  ],
  rolePerms: [
    { role: "deployer", action: "deploy", resource: "prod-cluster" },
    { role: "viewer", action: "read", resource: "status-page" },
  ],
  resourceOwners: [{ resource: "doc-bob-1", owner: "bob" }],
  blockedUsers: ["mallory"],
};

test("Template 02: multi-hop role allow on hotBase + 403 Deny Proof DAG with NegatedAbsence on auditBase (zero E019)", async () => {
  const policy = new EdgeRbacPolicy(SAMPLE_POLICY);
  try {
    // 1. Multi-hop allow (hot path, no provenance cost)
    const allowRes = policy.evaluate({
      reqId: "r-allow",
      user: "alice",
      action: "deploy",
      resource: "prod-cluster",
    });
    assert.equal(allowRes.allowed, true);
    assert.equal(allowRes.status, 200);
    assert.equal(allowRes.proof, null);

    // 2. Resource owner read allowed
    const ownerRes = policy.evaluate({
      reqId: "r-owner",
      user: "bob",
      action: "read",
      resource: "doc-bob-1",
    });
    assert.equal(ownerRes.allowed, true);

    // 3. Unauthorized 403 -> explained via auditBase, non-empty Proof DAG with NegatedAbsence, zero E019
    const denyRes = policy.evaluate({
      reqId: "r-deny",
      user: "bob",
      action: "deploy",
      resource: "prod-cluster",
    });
    assert.equal(denyRes.allowed, false);
    assert.equal(denyRes.status, 403);
    assert.equal(denyRes.reason, "missing_permission");
    assert.ok(denyRes.proof !== null);
    assert.ok((denyRes.proofNodeCounts?.NegatedAbsence ?? 0) >= 1);
    assert.ok(denyRes.proofSummary.includes("Deny"));

    // 4. Blocked user denied even with deployer role
    const blockedRes = policy.evaluate({
      reqId: "r-blocked",
      user: "mallory",
      action: "deploy",
      resource: "prod-cluster",
    });
    assert.equal(blockedRes.allowed, false);
    assert.equal(blockedRes.reason, "blocked_user");
    assert.ok(blockedRes.proof !== null);

    // 5. ABAC dynamic override via withFork (both break-glass allow and explicit deny) without mutating base
    const breakGlass = policy.evaluate(
      { reqId: "r-abac-allow", user: "bob", action: "deploy", resource: "prod-cluster" },
      {
        abacOverrides: [
          { user: "bob", action: "deploy", resource: "prod-cluster", effect: "allow" },
        ],
      },
    );
    assert.equal(breakGlass.allowed, true);

    const freezeDeny = policy.evaluate(
      { reqId: "r-abac-deny", user: "alice", action: "deploy", resource: "prod-cluster" },
      {
        abacOverrides: [
          { user: "alice", action: "deploy", resource: "prod-cluster", effect: "deny" },
        ],
      },
    );
    assert.equal(freezeDeny.allowed, false);
    assert.equal(freezeDeny.reason, "abac_explicit_deny");
    assert.ok(freezeDeny.proof !== null);

    // Parent bases remain completely clean after overrides
    const bobAgain = policy.evaluate({
      reqId: "r-bob-after",
      user: "bob",
      action: "deploy",
      resource: "prod-cluster",
    });
    assert.equal(bobAgain.allowed, false);

    // 6. Web-standard Request/Response middleware test
    const mw = policy.createFetchMiddleware((request) => ({
      req: {
        reqId: "http-1",
        user: request.headers.get("x-user") ?? "anon",
        action: request.headers.get("x-action") ?? "deploy",
        resource: "prod-cluster",
      },
    }));
    const resp403 = await mw(
      new Request("https://edge.example.test/deploy", {
        headers: { "x-user": "bob", "x-action": "deploy" },
      }),
      () => new Response("ok"),
    );
    assert.equal(resp403.status, 403);
    const body403 = await resp403.json();
    assert.equal(body403.reason, "missing_permission");
    assert.ok(body403.proof !== null);
  } finally {
    policy.dispose();
  }
});
