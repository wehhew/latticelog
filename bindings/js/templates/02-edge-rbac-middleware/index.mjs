import { Engine } from "../../dist/index.js";
import {
  countProofNodesByType,
  formatProofTree,
  summarizeProofDag,
} from "../../dist/proof.js";

/**
 * Edge RBAC + ABAC Policy DSL with positive `Deny` derivation.
 *
 * Because `Deny(..., "missing_permission")` is derived via stratified
 * `not Allow(...)`, calling `explain("Deny", ...)` on the provenance-enabled
 * `auditBase` produces a non-empty Proof DAG containing a `NegatedAbsence` node
 * and never triggers `E019 ProvenanceDisabled`.
 */
export const EDGE_RBAC_DSL = `
rel RoleInherits(child: Str, parent: Str).
rel UserRole(user: Str, role: Str).
rel RolePerm(role: Str, action: Str, resource: Str).
rel ResourceOwner(resource: Str, owner: Str).
rel BlockedUser(user: Str).
rel AbacOverride(user: Str, action: Str, resource: Str, effect: Str).
rel Request(req_id: Str, user: Str, action: Str, resource: Str).

rel EffectiveRole(user: Str, role: Str).
rel BaseAllow(req_id: Str, user: Str, action: Str, resource: Str).
rel Allow(req_id: Str, user: Str, action: Str, resource: Str).
rel Deny(req_id: Str, user: Str, action: Str, resource: Str, reason: Str).

EffectiveRole(u, r) :- UserRole(u, r).
EffectiveRole(u, parent) :- EffectiveRole(u, child), RoleInherits(child, parent).

BaseAllow(id, u, a, r) :-
  Request(id, u, a, r),
  EffectiveRole(u, role),
  RolePerm(role, a, r).

BaseAllow(id, u, "read", r) :-
  Request(id, u, "read", r),
  ResourceOwner(r, u).

BaseAllow(id, u, a, r) :-
  Request(id, u, a, r),
  AbacOverride(u, a, r, "allow").

Allow(id, u, a, r) :-
  BaseAllow(id, u, a, r),
  not BlockedUser(u),
  not AbacOverride(u, a, r, "deny").

Deny(id, u, a, r, "blocked_user") :-
  Request(id, u, a, r),
  BlockedUser(u).

Deny(id, u, a, r, "abac_explicit_deny") :-
  Request(id, u, a, r),
  AbacOverride(u, a, r, "deny").

Deny(id, u, a, r, "missing_permission") :-
  Request(id, u, a, r),
  not BlockedUser(u),
  not AbacOverride(u, a, r, "deny"),
  not Allow(id, u, a, r).
`;

/**
 * Dual-engine Edge RBAC policy evaluator:
 * - `hotBase`: `enableProvenance: false` for minimal hot-path latency on every request.
 * - `auditBase`: `enableProvenance: true` forked ONLY when producing 403 Deny Proof DAGs.
 */
export class EdgeRbacPolicy {
  constructor(policy, engineFactory = (cfg) => new Engine(cfg)) {
    this._hotBase = engineFactory({ enableProvenance: false });
    this._auditBase = engineFactory({ enableProvenance: true });

    const loadStatic = (eng) => {
      eng.loadProgram(EDGE_RBAC_DSL);
      if (policy.roleInherits?.length) eng.loadJsonRows("RoleInherits", policy.roleInherits);
      if (policy.userRoles?.length) eng.loadJsonRows("UserRole", policy.userRoles);
      if (policy.rolePerms?.length) eng.loadJsonRows("RolePerm", policy.rolePerms);
      if (policy.resourceOwners?.length) eng.loadJsonRows("ResourceOwner", policy.resourceOwners);
      if (policy.blockedUsers?.length) {
        eng.loadJsonRows("BlockedUser", policy.blockedUsers.map((user) => ({ user })));
      }
      eng.run();
    };

    try {
      loadStatic(this._hotBase);
      loadStatic(this._auditBase);
    } catch (err) {
      this._hotBase.dispose();
      this._auditBase.dispose();
      throw err;
    }
  }

  /**
   * Evaluates a single request with optional dynamic ABAC overrides.
   * Uses `hotBase` first; only forks `auditBase` on Deny (or `alwaysExplain`).
   */
  evaluate(req, options = {}) {
    const { abacOverrides = [], alwaysExplain = false } = options;
    const reqId = req.reqId ?? "req-1";

    const runOn = (base, withProof) =>
      base.withFork((child) => {
        child.addFact("Request", [reqId, req.user, req.action, req.resource]);
        if (abacOverrides.length > 0) {
          child.loadJsonRows("AbacOverride", abacOverrides);
        }
        child.run();
        const allowed = child.query("Allow");
        if (allowed.length > 0) {
          const proof = withProof
            ? child.explain("Allow", [reqId, req.user, req.action, req.resource])
            : null;
          return {
            allowed: true,
            status: 200,
            reason: "allowed",
            proof,
            proofSummary: proof ? summarizeProofDag(proof) : null,
          };
        }
        const denies = child.query("Deny");
        const reason = denies.length > 0 ? String(denies[0].reason) : "missing_permission";
        const proof = withProof
          ? child.explain("Deny", [reqId, req.user, req.action, req.resource, reason])
          : null;
        return {
          allowed: false,
          status: 403,
          reason,
          proof,
          proofSummary: proof ? summarizeProofDag(proof) : null,
          proofTree: proof ? formatProofTree(proof) : null,
          proofNodeCounts: proof ? countProofNodesByType(proof) : null,
        };
      });

    // Hot path runs on `hotBase` (enableProvenance: false)
    const fast = runOn(this._hotBase, false);
    if (fast.allowed && !alwaysExplain) {
      return fast;
    }
    // Audit path runs on `auditBase` (enableProvenance: true) — never throws E019
    return runOn(this._auditBase, true);
  }

  /**
   * Web-standard Fetch / Cloudflare Workers / Deno / Node middleware wrapper.
   */
  createFetchMiddleware(extractRequest) {
    return async (request, next) => {
      const { req, abacOverrides } = await extractRequest(request);
      const decision = this.evaluate(req, { abacOverrides });
      if (!decision.allowed) {
        return new Response(
          JSON.stringify({
            error: "Forbidden",
            reason: decision.reason,
            proofSummary: decision.proofSummary,
            proof: decision.proof,
          }),
          {
            status: 403,
            headers: { "content-type": "application/json; charset=utf-8" },
          },
        );
      }
      return next(request, decision);
    };
  }

  dispose() {
    this._hotBase.dispose();
    this._auditBase.dispose();
  }
}
