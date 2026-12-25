import { Engine } from "../../dist/index.js";
import { formatProofTree, summarizeProofDag } from "../../dist/proof.js";

/**
 * Multi-hop Agent Tool Guardrail DSL (L1b JS SDK layer).
 *
 * Detects:
 * - Static path hygiene violations (`control_char_path`, `path_traversal`, `secret_access`, `protected_path`)
 * - Multi-hop symlink workspace escapes (`symlink_workspace_escape`) and secret escapes (`symlink_secret_escape`)
 * - Transitive public-release blast radius (`transitive_release_impact`) on destructive writes/deletes
 */
export const AGENT_TOOL_GUARD_DSL = `
rel PkgDep(consumer: Str, dep: Str).
rel PublicReleasePkg(pkg: Str).
rel SymlinkEdge(from_path: Str, to_path: Str).
rel OutsideTarget(path: Str).
rel SecretPath(path: Str).
rel ProtectedPath(path: Str).
rel ReleaseEditExempt(pkg: Str).

rel Request(op: Str, target: Str, pkg: Str).
rel StaticBlock(code: Str, target: Str).

rel LinkReach(src: Str, dst: Str).
rel PkgReachConsumer(dep: Str, consumer: Str).
rel DenyReason(code: Str, target: Str).

LinkReach(a, b) :- SymlinkEdge(a, b).
LinkReach(a, c) :- LinkReach(a, b), SymlinkEdge(b, c).

PkgReachConsumer(dep, dep) :- Request(_, _, dep), dep != "".
PkgReachConsumer(dep, consumer) :-
  PkgReachConsumer(dep, mid),
  PkgDep(consumer, mid).

DenyReason(code, target) :- StaticBlock(code, target).

DenyReason("protected_path", target) :-
  Request("write", target, _),
  ProtectedPath(target).
DenyReason("protected_path", target) :-
  Request("delete", target, _),
  ProtectedPath(target).

DenyReason("secret_access", target) :-
  Request(_, target, _),
  SecretPath(target).

DenyReason("symlink_workspace_escape", target) :-
  Request(_, target, _),
  LinkReach(target, dst),
  OutsideTarget(dst).

DenyReason("symlink_secret_escape", target) :-
  Request(_, target, _),
  LinkReach(target, dst),
  SecretPath(dst).

DenyReason("transitive_release_impact", target) :-
  Request("delete", target, pkg),
  PkgReachConsumer(pkg, rel_pkg),
  PublicReleasePkg(rel_pkg),
  not ReleaseEditExempt(pkg).

DenyReason("transitive_release_impact", target) :-
  Request("write", target, pkg),
  PkgReachConsumer(pkg, rel_pkg),
  PublicReleasePkg(rel_pkg),
  not ReleaseEditExempt(pkg).
`;

const SECRET_FILE_BASENAMES = new Set([
  "id_rsa",
  "id_ed25519",
  "credentials.json",
  ".npmrc",
  ".pypirc",
]);

function isCaseInsensitiveSecret(posixRelPath) {
  const lower = posixRelPath.toLowerCase();
  const segments = lower.split("/").filter(Boolean);
  if (segments.length === 0) return false;
  const base = segments[segments.length - 1];
  if (base === ".env" || base.startsWith(".env.")) return true;
  if (SECRET_FILE_BASENAMES.has(base)) return true;
  if (base.endsWith(".pem") || base.endsWith(".key") || base.endsWith(".p12")) {
    return true;
  }
  if (segments.includes("secrets")) return true;
  if (lower === ".git/config" || lower.endsWith("/.git/config")) return true;
  return false;
}

/**
 * Normalizes a workspace-relative path with backslash conversion, POSIX
 * collapse, control-character blocking, traversal detection, and
 * case-insensitive secret pattern checks.
 */
export function normalizeWorkspacePath(rawPath) {
  if (typeof rawPath !== "string" || rawPath.length === 0) {
    return {
      ok: false,
      normalized: "",
      blockCode: "invalid_path",
    };
  }
  if (/[\x00-\x1f\x7f]/.test(rawPath)) {
    return {
      ok: false,
      normalized: rawPath.replace(/[\x00-\x1f\x7f]/g, "?"),
      blockCode: "control_char_path",
    };
  }
  const slashNorm = rawPath.replace(/\\/g, "/");
  // Reject absolute POSIX paths or Windows drive-letter prefixes
  if (slashNorm.startsWith("/") || /^[A-Za-z]:/.test(slashNorm)) {
    return {
      ok: false,
      normalized: slashNorm,
      blockCode: "path_traversal",
    };
  }
  const stack = [];
  for (const seg of slashNorm.split("/")) {
    if (seg === "" || seg === ".") continue;
    if (seg === "..") {
      if (stack.length === 0) {
        return {
          ok: false,
          normalized: slashNorm,
          blockCode: "path_traversal",
        };
      }
      stack.pop();
    } else {
      stack.push(seg);
    }
  }
  const normalized = stack.join("/");
  if (isCaseInsensitiveSecret(normalized)) {
    return {
      ok: true,
      normalized,
      blockCode: "secret_access",
    };
  }
  return {
    ok: true,
    normalized,
    blockCode: null,
  };
}

function classifyToolOp(toolName) {
  const lower = String(toolName).toLowerCase();
  if (lower.includes("delete") || lower.includes("remove") || lower.includes("rm")) {
    return "delete";
  }
  if (
    lower.includes("write") ||
    lower.includes("edit") ||
    lower.includes("patch") ||
    lower.includes("replace")
  ) {
    return "write";
  }
  return "read";
}

function inferPkgForPath(normalizedPath, pkgPrefixes) {
  let best = "";
  let bestLen = -1;
  for (const [dirPrefix, pkgName] of pkgPrefixes) {
    const clean = dirPrefix.replace(/\/+$/, "");
    if (
      normalizedPath === clean ||
      normalizedPath.startsWith(`${clean}/`)
    ) {
      if (clean.length > bestLen) {
        best = pkgName;
        bestLen = clean.length;
      }
    }
  }
  return best;
}

/**
 * Immutable-snapshot Agent Tool Guard session.
 *
 * Preloads workspace topology into `baseEngine`, evaluates tool calls inside
 * isolated `withFork` children, and disposes the old `baseEngine` immediately
 * whenever a manifest/policy write triggers snapshot invalidation.
 */
export class SnapshotGuardSession {
  constructor(initialSnapshot, engineFactory = () => new Engine({ enableProvenance: true })) {
    this._engineFactory = engineFactory;
    this._snapshotRev = 0;
    this._baseEngine = null;
    this._pkgPrefixes = [];
    this._manifestFiles = new Set(["package.json", "moon.mod", "moon.pkg"]);
    this.loadSnapshot(initialSnapshot);
  }

  get snapshotRev() {
    return this._snapshotRev;
  }

  loadSnapshot(snapshot) {
    const nextEngine = this._engineFactory();
    try {
      nextEngine.loadProgram(AGENT_TOOL_GUARD_DSL);
      if (snapshot.pkgDeps?.length) nextEngine.loadJsonRows("PkgDep", snapshot.pkgDeps);
      if (snapshot.publicReleasePkgs?.length) {
        nextEngine.loadJsonRows(
          "PublicReleasePkg",
          snapshot.publicReleasePkgs.map((pkg) => ({ pkg })),
        );
      }
      if (snapshot.symlinks?.length) {
        const edges = [];
        const outside = [];
        const secrets = [];
        for (const link of snapshot.symlinks) {
          edges.push({ from_path: link.from, to_path: link.to });
          if (link.outside || link.to.startsWith("/") || link.to.startsWith("..")) {
            outside.push({ path: link.to });
          }
          if (link.secret || isCaseInsensitiveSecret(link.to)) {
            secrets.push({ path: link.to });
          }
        }
        nextEngine.loadJsonRows("SymlinkEdge", edges);
        if (outside.length > 0) nextEngine.loadJsonRows("OutsideTarget", outside);
        if (secrets.length > 0) nextEngine.loadJsonRows("SecretPath", secrets);
      }
      if (snapshot.protectedPaths?.length) {
        nextEngine.loadJsonRows(
          "ProtectedPath",
          snapshot.protectedPaths.map((path) => ({ path })),
        );
      }
      nextEngine.run();
    } catch (err) {
      nextEngine.dispose();
      throw err;
    }

    const oldEngine = this._baseEngine;
    this._baseEngine = nextEngine;
    this._pkgPrefixes = Object.entries(snapshot.pkgByDir ?? {});
    this._snapshotRev += 1;
    // Explicitly dispose superseded base engine to keep native/Wasm handle table clean
    if (oldEngine !== null) {
      oldEngine.dispose();
    }
    return this._snapshotRev;
  }

  /**
   * Checks whether writing `relPath` touches a manifest/policy file; if so,
   * rebuilds the immutable snapshot and disposes the superseded base engine.
   */
  invalidateOnWrite(relPath, rebuildSnapshot) {
    const norm = normalizeWorkspacePath(relPath);
    const base = norm.normalized.split("/").pop() ?? "";
    const isManifest =
      this._manifestFiles.has(base) ||
      norm.normalized.endsWith(".guard-policy.json");
    if (!isManifest) {
      return { invalidated: false, snapshotRev: this._snapshotRev };
    }
    const nextSnap = rebuildSnapshot();
    const rev = this.loadSnapshot(nextSnap);
    return { invalidated: true, snapshotRev: rev };
  }

  /**
   * Evaluates an agent tool invocation `(toolName, args)` and returns a
   * structured `GuardDecision` with Proof DAGs and What-If remediation hints.
   *
   * Note: This is an L1b JS-layer advisory/pre-hook check (`toctou_protected: false`).
   * Enforce filesystem boundaries in an OS sandbox / kernel-level PEP for TOCTOU safety.
   */
  guardToolCall(toolName, args = {}) {
    if (this._baseEngine === null) {
      throw new Error("SnapshotGuardSession has been disposed");
    }
    const op = classifyToolOp(toolName);
    const rawTarget = String(args.path ?? args.target ?? "");
    const norm = normalizeWorkspacePath(rawTarget);
    const pkg = norm.ok ? inferPkgForPath(norm.normalized, this._pkgPrefixes) : "";

    return this._baseEngine.withFork((child) => {
      if (norm.blockCode !== null) {
        child.addFact("StaticBlock", [norm.blockCode, norm.normalized]);
      }
      child.addFact("Request", [op, norm.normalized, pkg]);
      child.run();

      const denyRows = child.query("DenyReason");
      const reasons = denyRows.map((row) => {
        const code = String(row.code);
        const target = String(row.target);
        const proof = child.explain("DenyReason", [code, target]);
        return {
          code,
          target,
          proof,
          proofSummary: proof ? summarizeProofDag(proof) : null,
          proofTree: proof ? formatProofTree(proof) : null,
        };
      });

      let whatIfHint = null;
      if (
        reasons.some((r) => r.code === "transitive_release_impact") &&
        pkg.length > 0
      ) {
        const simAllowed = child.withFork((wf) => {
          wf.addFact("ReleaseEditExempt", [pkg]);
          wf.run();
          return wf.query("DenyReason").length === 0;
        });
        whatIfHint = {
          action: `Add ReleaseEditExempt("${pkg}") or restrict change to non-release leaf package`,
          wouldAllow: simAllowed,
        };
      }

      return {
        verdict: reasons.length === 0 ? "allow" : "deny",
        toolName,
        opKind: op,
        normalizedPath: norm.normalized,
        inferredPackage: pkg,
        snapshotRev: this._snapshotRev,
        enforcement_layer: "L1b-js-sdk-advisory",
        toctou_protected: false,
        reasons,
        whatIfHint,
      };
    });
  }

  dispose() {
    if (this._baseEngine !== null) {
      this._baseEngine.dispose();
      this._baseEngine = null;
    }
  }
}
