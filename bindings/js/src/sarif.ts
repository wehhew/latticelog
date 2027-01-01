// Zero-dependency OASIS SARIF 2.1.0 exporter for `@latticelog/core/sarif`.
// Pure ES2022 (zero DOM or @types/node globals; zero bridge-js.js imports).

import { formatProofNodeLine, getProofNodeDeps } from "./proof.js";
import type { ProofDag, ProofNode } from "./types.js";

export type { ProofDag, ProofNode } from "./types.js";

/** Default JSON Schema URI for OASIS SARIF 2.1.0 logs. */
export const SARIF_SCHEMA_URL =
  "https://docs.oasis-open.org/sarif/sarif/v2.1.0/errata01/os/schemas/sarif-schema-2.1.0.json";

/**
 * Exact 22 standard `threadFlowLocation.kinds` values defined by OASIS SARIF 2.1.0 §3.38.8.
 * Non-standard strings (such as `source`, `step`, `pass`, `sink`) are never emitted.
 */
export const SARIF_THREAD_FLOW_LOCATION_KINDS = [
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
] as const;

export type SarifThreadFlowLocationKind =
  (typeof SARIF_THREAD_FLOW_LOCATION_KINDS)[number];

const STANDARD_KIND_SET: ReadonlySet<string> = new Set<string>(
  SARIF_THREAD_FLOW_LOCATION_KINDS,
);

const SEMVER_20_RE =
  /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;

/** Returns `true` iff `value` is in the OASIS SARIF 2.1.0 §3.38.8 standard `kinds` vocabulary. */
export function isStandardThreadFlowKind(
  value: string,
): value is SarifThreadFlowLocationKind {
  return STANDARD_KIND_SET.has(value);
}

export type SarifLevel = "error" | "warning" | "note" | "none";
export type SarifImportance = "essential" | "important" | "unimportant";
export type SarifPropertyBag = Readonly<Record<string, unknown>>;

export interface SarifMessage {
  readonly text: string;
}

export interface SarifArtifactLocation {
  readonly uri: string;
  readonly uriBaseId?: string;
}

export interface SarifRegion {
  readonly startLine?: number;
  readonly startColumn?: number;
  readonly endLine?: number;
  readonly endColumn?: number;
}

export interface SarifPhysicalLocation {
  readonly artifactLocation: SarifArtifactLocation;
  readonly region?: SarifRegion;
}

export interface SarifLogicalLocation {
  readonly name?: string;
  readonly fullyQualifiedName?: string;
  readonly decoratedName?: string;
  readonly kind?: string;
}

export interface SarifLocation {
  readonly id?: number;
  readonly physicalLocation?: SarifPhysicalLocation;
  readonly logicalLocations?: ReadonlyArray<SarifLogicalLocation>;
  readonly message?: SarifMessage;
}

export interface SarifThreadFlowLocation {
  readonly location?: SarifLocation;
  readonly kinds?: ReadonlyArray<SarifThreadFlowLocationKind>;
  readonly executionOrder?: number;
  readonly importance?: SarifImportance;
  readonly nestingLevel?: number;
  readonly properties?: SarifPropertyBag;
}

export interface SarifThreadFlow {
  readonly id?: string;
  readonly message?: SarifMessage;
  readonly locations: ReadonlyArray<SarifThreadFlowLocation>;
  readonly properties?: SarifPropertyBag;
}

export interface SarifCodeFlow {
  readonly message?: SarifMessage;
  readonly threadFlows: ReadonlyArray<SarifThreadFlow>;
  readonly properties?: SarifPropertyBag;
}

export interface SarifReportingDescriptor {
  readonly id: string;
  readonly name?: string;
  readonly shortDescription?: SarifMessage;
  readonly fullDescription?: SarifMessage;
  readonly helpUri?: string;
  readonly defaultConfiguration?: { readonly level: SarifLevel };
  readonly properties?: SarifPropertyBag;
}

export interface SarifToolDriver {
  readonly name: string;
  readonly fullName?: string;
  readonly organization?: string;
  readonly version?: string;
  readonly semanticVersion?: string;
  readonly informationUri?: string;
  readonly rules: ReadonlyArray<SarifReportingDescriptor>;
}

export interface SarifTool {
  readonly driver: SarifToolDriver;
}

export interface SarifResult {
  readonly ruleId: string;
  readonly ruleIndex: number;
  readonly level: SarifLevel;
  readonly message: SarifMessage;
  readonly locations: ReadonlyArray<SarifLocation>;
  readonly relatedLocations?: ReadonlyArray<SarifLocation>;
  readonly partialFingerprints: Readonly<Record<string, string>>;
  readonly codeFlows?: ReadonlyArray<SarifCodeFlow>;
  readonly properties?: SarifPropertyBag;
}

export interface SarifRun {
  readonly tool: SarifTool;
  readonly results: ReadonlyArray<SarifResult>;
}

export interface SarifLog {
  readonly $schema: string;
  readonly version: "2.1.0";
  readonly runs: ReadonlyArray<SarifRun>;
}

export interface SarifRuleSpec {
  readonly id: string;
  readonly name?: string;
  readonly shortDescription?: string;
  readonly fullDescription?: string;
  readonly helpUri?: string;
  readonly defaultLevel?: SarifLevel;
  readonly tags?: ReadonlyArray<string>;
  readonly properties?: SarifPropertyBag;
}

export interface SarifLocationInput {
  readonly uri?: string;
  readonly uriBaseId?: string;
  readonly startLine?: number;
  readonly startColumn?: number;
  readonly endLine?: number;
  readonly endColumn?: number;
  readonly message?: string;
  readonly logicalLocations?: ReadonlyArray<SarifLogicalLocation>;
  readonly kinds?: ReadonlyArray<string>;
  readonly importance?: SarifImportance;
}

export interface SarifNodeResolveContext {
  readonly nodeId: number;
  readonly dag: ProofDag;
  readonly isRoot: boolean;
  readonly isLeaf: boolean;
}

/**
 * Resolves a `ProofNode` to a per-hop SARIF location.
 * - Return a `SarifLocationInput` to emit that node's specific file/line/message/kinds.
 * - Return `null` to omit an internal bookkeeping node from the emitted `threadFlow`.
 * - Return `undefined` to fall back to the default node message (and optional `fallbackLocation`).
 */
export type SarifNodeLocationResolver = (
  node: ProofNode,
  nodeId: number,
  context: SarifNodeResolveContext,
) => SarifLocationInput | null | undefined;

export interface ProofCodeFlowOptions {
  readonly resolveNodeLocation?: SarifNodeLocationResolver;
  readonly fallbackLocation?: SarifLocationInput;
  readonly maxHops?: number;
  readonly maxFlows?: number;
  readonly message?: string;
}

export interface SarifFindingInput {
  readonly ruleId: string;
  readonly message: string;
  readonly level?: SarifLevel;
  readonly location?: SarifLocationInput;
  readonly locations?: ReadonlyArray<SarifLocationInput>;
  readonly relatedLocations?: ReadonlyArray<SarifLocationInput>;
  readonly proofDag?: ProofDag | null;
  readonly resolveNodeLocation?: SarifNodeLocationResolver;
  readonly fingerprintKey?:
    | string
    | ReadonlyArray<string | number | boolean | null | undefined>;
  readonly partialFingerprints?: Readonly<Record<string, string>>;
  readonly properties?: SarifPropertyBag;
}

export interface SarifToolSpec {
  readonly name?: string;
  readonly fullName?: string;
  readonly organization?: string;
  readonly version?: string;
  readonly semanticVersion?: string;
  readonly informationUri?: string;
}

export interface SarifReportOptions {
  readonly tool?: SarifToolSpec;
  readonly rules?: ReadonlyArray<SarifRuleSpec>;
  readonly findings: ReadonlyArray<SarifFindingInput>;
  readonly resolveNodeLocation?: SarifNodeLocationResolver;
  readonly maxHops?: number;
  readonly maxFlows?: number;
  /**
   * Whether to attach the raw `ProofDag` object inside `result.properties.proofDag`.
   * Defaults to `false` to avoid ~16 KB per-finding bloat on large GitHub Code Scanning uploads.
   */
  readonly includeRawProofDag?: boolean;
  readonly schemaUri?: string;
}

// ---------------------------------------------------------------------------
// Pure-ES2022 UTF-8 & SHA-256 (FIPS 180-4, zero Node/DOM runtime deps)
// ---------------------------------------------------------------------------

const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

function encodeUtf8(str: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < str.length; i += 1) {
    let cp = str.charCodeAt(i);
    if (cp >= 0xd800 && cp <= 0xdbff) {
      if (i + 1 < str.length) {
        const lo = str.charCodeAt(i + 1);
        if (lo >= 0xdc00 && lo <= 0xdfff) {
          cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
          i += 1;
        } else {
          cp = 0xfffd;
        }
      } else {
        cp = 0xfffd;
      }
    } else if (cp >= 0xdc00 && cp <= 0xdfff) {
      cp = 0xfffd;
    }

    if (cp <= 0x7f) {
      out.push(cp);
    } else if (cp <= 0x7ff) {
      out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    } else if (cp <= 0xffff) {
      out.push(
        0xe0 | (cp >> 12),
        0x80 | ((cp >> 6) & 0x3f),
        0x80 | (cp & 0x3f),
      );
    } else {
      out.push(
        0xf0 | (cp >> 18),
        0x80 | ((cp >> 12) & 0x3f),
        0x80 | ((cp >> 6) & 0x3f),
        0x80 | (cp & 0x3f),
      );
    }
  }
  return new Uint8Array(out);
}

function rotr(x: number, n: number): number {
  return (x >>> n) | (x << (32 - n));
}

function sha256Hex(bytes: Uint8Array): string {
  const bitLenHi = Math.floor((bytes.length * 8) / 0x100000000);
  const bitLenLo = (bytes.length * 8) >>> 0;
  const paddedLen = Math.ceil((bytes.length + 9) / 64) * 64;
  const padded = new Uint8Array(paddedLen);
  padded.set(bytes);
  padded[bytes.length] = 0x80;
  const view = new DataView(padded.buffer);
  view.setUint32(paddedLen - 8, bitLenHi, false);
  view.setUint32(paddedLen - 4, bitLenLo, false);

  let h0 = 0x6a09e667;
  let h1 = 0xbb67ae85;
  let h2 = 0x3c6ef372;
  let h3 = 0xa54ff53a;
  let h4 = 0x510e527f;
  let h5 = 0x9b05688c;
  let h6 = 0x1f83d9ab;
  let h7 = 0x5be0cd19;

  const w = new Uint32Array(64);
  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let i = 0; i < 16; i += 1) {
      w[i] = view.getUint32(offset + i * 4, false);
    }
    for (let i = 16; i < 64; i += 1) {
      const s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      const s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }

    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;
    let f = h5;
    let g = h6;
    let h = h7;

    for (let i = 0; i < 64; i += 1) {
      const s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + s1 + ch + SHA256_K[i] + w[i]) >>> 0;
      const s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (s0 + maj) >>> 0;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }

    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
  }

  return [h0, h1, h2, h3, h4, h5, h6, h7]
    .map((n) => n.toString(16).padStart(8, "0"))
    .join("");
}

/**
 * Computes a deterministic, collision-resistant SHA-256 hex fingerprint over a
 * sequence of typed, length-prefixed canonical key parts (no `node:crypto` dep).
 */
export function computePartialFingerprint(
  parts: ReadonlyArray<string | number | boolean | null | undefined>,
): string {
  const chunks: string[] = [`${parts.length}:`];
  for (const p of parts) {
    if (p === null || p === undefined) {
      chunks.push("n;");
    } else if (typeof p === "boolean") {
      chunks.push(p ? "b1;" : "b0;");
    } else if (typeof p === "number") {
      const s = Number.isFinite(p) ? String(p) : "NaN";
      chunks.push(`d${s.length}:${s}`);
    } else {
      const s = String(p);
      chunks.push(`s${s.length}:${s}`);
    }
  }
  return sha256Hex(encodeUtf8(chunks.join("")));
}

// ---------------------------------------------------------------------------
// RFC 3986 Artifact URI & SARIF Object Helpers
// ---------------------------------------------------------------------------

function normalizePathSegmentsToUri(input: string): string {
  const cleaned = input
    .trim()
    .replace(/\\/g, "/")
    .replace(/^[A-Za-z]:/, "")
    .replace(/^\/+/, "");
  if (cleaned.length === 0) return "";
  const stack: string[] = [];
  for (const seg of cleaned.split("/")) {
    if (seg.length === 0 || seg === ".") continue;
    if (seg === "..") {
      if (stack.length > 0) stack.pop();
      continue;
    }
    stack.push(encodeURIComponent(seg));
  }
  return stack.join("/");
}

/**
 * Normalizes a file path into a strictly RFC 3986 valid relative URI reference
 * (required by SARIF 2.1.0 `artifactLocation.uri` format: `uri-reference`).
 */
export function normalizeArtifactUri(
  raw: string | null | undefined,
  fallback = "artifact.dl",
): string {
  const resolved = normalizePathSegmentsToUri(String(raw ?? ""));
  if (resolved.length > 0) return resolved;
  const fb = normalizePathSegmentsToUri(String(fallback || "artifact.dl"));
  return fb.length > 0 ? fb : "artifact.dl";
}

function clampPositiveInt(value: number | undefined, fallback: number): number {
  if (typeof value !== "number" || !Number.isFinite(value)) return fallback;
  const n = Math.floor(value);
  return n >= 1 ? n : 1;
}

const VALID_URI_RE = /^[A-Za-z][A-Za-z0-9+.-]*:\S+$/;

function normalizeUriField(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  return VALID_URI_RE.test(trimmed) ? trimmed : undefined;
}

function normalizeImportance(
  raw: unknown,
  fallback: SarifImportance,
): SarifImportance {
  if (raw === "essential" || raw === "important" || raw === "unimportant") {
    return raw;
  }
  return fallback;
}

function sanitizeKinds(
  raw?: ReadonlyArray<string>,
): SarifThreadFlowLocationKind[] | undefined {
  if (!raw || raw.length === 0) return undefined;
  const out: SarifThreadFlowLocationKind[] = [];
  const seen = new Set<string>();
  for (const item of raw) {
    if (isStandardThreadFlowKind(item) && !seen.has(item)) {
      seen.add(item);
      out.push(item);
    }
  }
  return out.length > 0 ? out : undefined;
}

function defaultKindsForProofNode(
  node: ProofNode,
): SarifThreadFlowLocationKind[] | undefined {
  switch (node.type) {
    case "EdbFact":
      return ["acquire"];
    case "RuleDerivation":
      return ["value"];
    case "LatticeJoin":
      return ["value"];
    case "Widened":
      return ["caution", "value"];
    case "Narrowed":
      return ["value"];
    case "NegatedAbsence":
      return ["branch", "false"];
    default:
      return undefined;
  }
}

function sanitizeRegion(input: SarifLocationInput): SarifRegion | undefined {
  const startLine =
    typeof input.startLine === "number" &&
    Number.isInteger(input.startLine) &&
    input.startLine >= 1
      ? input.startLine
      : undefined;
  // OASIS SARIF 2.1.0 `region.anyOf` requires `startLine`, `charOffset`, or `byteOffset`.
  if (startLine === undefined) {
    return undefined;
  }
  const startColumn =
    typeof input.startColumn === "number" &&
    Number.isInteger(input.startColumn) &&
    input.startColumn >= 1
      ? input.startColumn
      : undefined;
  const endLine =
    typeof input.endLine === "number" &&
    Number.isInteger(input.endLine) &&
    input.endLine >= startLine
      ? input.endLine
      : undefined;
  let endColumn =
    typeof input.endColumn === "number" &&
    Number.isInteger(input.endColumn) &&
    input.endColumn >= 1
      ? input.endColumn
      : undefined;
  // If an explicit endLine was invalid (< startLine) and dropped, do not carry its stale endColumn onto startLine.
  if (input.endLine !== undefined && endLine === undefined) {
    endColumn = undefined;
  }
  if (
    endColumn !== undefined &&
    startColumn !== undefined &&
    (endLine === undefined || endLine === startLine) &&
    endColumn < startColumn
  ) {
    endColumn = undefined;
  }
  return {
    startLine,
    ...(startColumn !== undefined ? { startColumn } : {}),
    ...(endLine !== undefined ? { endLine } : {}),
    ...(endColumn !== undefined ? { endColumn } : {}),
  };
}

function buildSarifLocation(
  input: SarifLocationInput,
  fallbackMessage?: string,
  locationId?: number,
): SarifLocation {
  const hasUri = typeof input.uri === "string" && input.uri.trim().length > 0;
  const region = hasUri ? sanitizeRegion(input) : undefined;
  const physicalLocation: SarifPhysicalLocation | undefined = hasUri
    ? {
        artifactLocation: {
          uri: normalizeArtifactUri(input.uri),
          ...(input.uriBaseId ? { uriBaseId: input.uriBaseId } : {}),
        },
        ...(region ? { region } : {}),
      }
    : undefined;

  let logicals: SarifLogicalLocation[] | undefined;
  if (Array.isArray(input.logicalLocations) && input.logicalLocations.length > 0) {
    const deduped: SarifLogicalLocation[] = [];
    const seenLogical = new Set<string>();
    for (const l of input.logicalLocations) {
      if (!l || typeof l !== "object") continue;
      const hasName = typeof l.name === "string" && l.name.length > 0;
      const hasFqn =
        typeof l.fullyQualifiedName === "string" &&
        l.fullyQualifiedName.length > 0;
      const hasDecorated =
        typeof l.decoratedName === "string" && l.decoratedName.length > 0;
      if (!hasName && !hasFqn && !hasDecorated) continue;
      const norm: SarifLogicalLocation = {
        ...(hasName ? { name: l.name } : {}),
        ...(hasFqn ? { fullyQualifiedName: l.fullyQualifiedName } : {}),
        ...(hasDecorated ? { decoratedName: l.decoratedName } : {}),
        ...(typeof l.kind === "string" && l.kind.length > 0
          ? { kind: l.kind }
          : {}),
      };
      const key = JSON.stringify(norm);
      if (!seenLogical.has(key)) {
        seenLogical.add(key);
        deduped.push(norm);
      }
    }
    if (deduped.length > 0) logicals = deduped;
  }

  const msgText =
    typeof input.message === "string" && input.message.length > 0
      ? input.message
      : fallbackMessage;

  return {
    ...(locationId !== undefined && Number.isInteger(locationId) && locationId >= 0
      ? { id: locationId }
      : {}),
    ...(physicalLocation ? { physicalLocation } : {}),
    ...(logicals && logicals.length > 0 ? { logicalLocations: logicals } : {}),
    ...(msgText ? { message: { text: msgText } } : {}),
  };
}

// ---------------------------------------------------------------------------
// Bounded Proof DAG -> SARIF 2.1.0 `codeFlows` Linearizer
// ---------------------------------------------------------------------------

interface ChainStep {
  readonly id: number;
  readonly leafDeps: readonly number[];
  readonly prev: ChainStep | null;
}

interface ChainBundle {
  readonly chains: number[][];
  readonly truncated: boolean;
}

interface StepBundle {
  readonly tails: ChainStep[];
  readonly truncated: boolean;
}

function materializeChain(tail: ChainStep): number[] {
  const steps: ChainStep[] = [];
  let cur: ChainStep | null = tail;
  while (cur !== null) {
    steps.push(cur);
    cur = cur.prev;
  }
  const out: number[] = [];
  for (let i = steps.length - 1; i >= 0; i -= 1) {
    const step = steps[i]!;
    for (const leaf of step.leafDeps) out.push(leaf);
    out.push(step.id);
  }
  return out;
}

function isLeafProofNode(node: ProofNode | undefined): boolean {
  if (!node || typeof node !== "object") return true;
  return node.type === "EdbFact" || node.type === "NegatedAbsence";
}

/**
 * Extracts bounded causal derivation chains from a `ProofDag` in bottom-up
 * source -> intermediate -> root order.
 *
 * Uses an explicit iterative post-order DFS stack with O(1) persistent
 * cons-cells (`O(|V| * maxFlows)` time and space) so deep chains never overflow
 * the call stack or suffer quadratic copying, and diamond DAGs stay strictly bounded.
 */
function extractCausalChains(dag: ProofDag, maxFlows: number): ChainBundle {
  if (
    !dag ||
    typeof dag !== "object" ||
    typeof dag.root !== "number" ||
    !Number.isInteger(dag.root) ||
    !dag.nodes ||
    typeof dag.nodes !== "object"
  ) {
    return { chains: [], truncated: false };
  }

  const EMPTY_LEAVES: readonly number[] = [];
  const memo = new Map<number, StepBundle>();
  const inStack = new Set<number>();

  interface Frame {
    readonly id: number;
    readonly expanded: boolean;
    readonly childDeps: number[];
    readonly leafDeps: readonly number[];
  }

  const stack: Frame[] = [
    { id: dag.root, expanded: false, childDeps: [], leafDeps: EMPTY_LEAVES },
  ];

  while (stack.length > 0) {
    const frame = stack.pop()!;
    const nodeId = frame.id;

    if (!frame.expanded) {
      if (memo.has(nodeId) || inStack.has(nodeId)) continue;
      const node = dag.nodes[String(nodeId)];
      if (!node || typeof node !== "object") {
        memo.set(nodeId, {
          tails: [{ id: nodeId, leafDeps: EMPTY_LEAVES, prev: null }],
          truncated: false,
        });
        continue;
      }
      const deps = getProofNodeDeps(node);
      if (deps.length === 0) {
        memo.set(nodeId, {
          tails: [{ id: nodeId, leafDeps: EMPTY_LEAVES, prev: null }],
          truncated: false,
        });
        continue;
      }

      if (node.type === "RuleDerivation") {
        const derivedDeps: number[] = [];
        const leafDeps: number[] = [];
        for (const depId of deps) {
          if (isLeafProofNode(dag.nodes[String(depId)])) {
            leafDeps.push(depId);
          } else {
            derivedDeps.push(depId);
          }
        }
        if (derivedDeps.length === 0) {
          memo.set(nodeId, {
            tails: [{ id: nodeId, leafDeps, prev: null }],
            truncated: false,
          });
          continue;
        }
        inStack.add(nodeId);
        stack.push({
          id: nodeId,
          expanded: true,
          childDeps: derivedDeps,
          leafDeps,
        });
        const pushed = new Set<number>();
        for (let i = derivedDeps.length - 1; i >= 0; i -= 1) {
          const dId = derivedDeps[i]!;
          if (!memo.has(dId) && !inStack.has(dId) && !pushed.has(dId)) {
            pushed.add(dId);
            stack.push({
              id: dId,
              expanded: false,
              childDeps: [],
              leafDeps: EMPTY_LEAVES,
            });
          }
        }
      } else {
        inStack.add(nodeId);
        stack.push({
          id: nodeId,
          expanded: true,
          childDeps: deps,
          leafDeps: EMPTY_LEAVES,
        });
        const pushed = new Set<number>();
        for (let i = deps.length - 1; i >= 0; i -= 1) {
          const dId = deps[i]!;
          if (!memo.has(dId) && !inStack.has(dId) && !pushed.has(dId)) {
            pushed.add(dId);
            stack.push({
              id: dId,
              expanded: false,
              childDeps: [],
              leafDeps: EMPTY_LEAVES,
            });
          }
        }
      }
    } else {
      inStack.delete(nodeId);
      if (memo.has(nodeId)) continue;
      const out: ChainStep[] = [];
      let truncated = false;

      for (const dId of frame.childDeps) {
        if (out.length >= maxFlows) {
          truncated = true;
          break;
        }
        const sub = memo.get(dId) ?? {
          tails: [{ id: dId, leafDeps: EMPTY_LEAVES, prev: null }],
          truncated: false,
        };
        if (sub.truncated) truncated = true;
        for (const tail of sub.tails) {
          if (out.length >= maxFlows) {
            truncated = true;
            break;
          }
          out.push({ id: nodeId, leafDeps: frame.leafDeps, prev: tail });
        }
      }

      memo.set(nodeId, {
        tails:
          out.length > 0
            ? out
            : [{ id: nodeId, leafDeps: frame.leafDeps, prev: null }],
        truncated,
      });
    }
  }

  const rootBundle = memo.get(dag.root);
  if (!rootBundle) {
    return { chains: [[dag.root]], truncated: false };
  }
  return {
    chains: rootBundle.tails.map(materializeChain),
    truncated: rootBundle.truncated,
  };
}

interface ResolvedHop {
  readonly nodeId: number;
  readonly location: SarifLocation;
  readonly kinds?: SarifThreadFlowLocationKind[];
  readonly importance?: SarifImportance;
}

function clampHopsPreservingEndpoints(
  hops: ResolvedHop[],
  maxHops: number,
): { readonly emitted: ResolvedHop[]; readonly truncated: boolean } {
  if (hops.length <= maxHops) {
    return { emitted: hops, truncated: false };
  }
  if (maxHops === 1) {
    return { emitted: [hops[hops.length - 1]], truncated: true };
  }
  const headCount = Math.floor(maxHops / 2);
  const tailCount = maxHops - headCount;
  return {
    emitted: [
      ...hops.slice(0, headCount),
      ...hops.slice(hops.length - tailCount),
    ],
    truncated: true,
  };
}

function threadFlowDedupKey(locs: ReadonlyArray<SarifThreadFlowLocation>): string {
  return locs
    .map((l) => {
      const uri = l.location?.physicalLocation?.artifactLocation?.uri ?? "";
      const line = l.location?.physicalLocation?.region?.startLine ?? 0;
      const msg = l.location?.message?.text ?? "";
      return `${uri}:${line}:${msg}`;
    })
    .join("\u0000");
}

/**
 * Converts a `ProofDag` into bounded OASIS SARIF 2.1.0 `codeFlows` with per-hop
 * artifact locations and strictly standard §3.38.8 `kinds`.
 */
export function proofDagToCodeFlows(
  dag: ProofDag,
  options: ProofCodeFlowOptions = {},
): SarifCodeFlow[] {
  if (
    !dag ||
    typeof dag !== "object" ||
    typeof dag.root !== "number" ||
    !Number.isInteger(dag.root) ||
    !dag.nodes ||
    typeof dag.nodes !== "object" ||
    !dag.nodes[String(dag.root)]
  ) {
    return [];
  }
  const maxHops = clampPositiveInt(options.maxHops, 32);
  const maxFlows = clampPositiveInt(options.maxFlows, 4);

  // Over-sample slightly before deduplicating identical resolved paths (e.g. Reachable + Depth).
  const candidateCap = Math.min(maxFlows * 2, maxFlows + 8);
  const bundle = extractCausalChains(dag, candidateCap);

  const threadFlows: SarifThreadFlow[] = [];
  const seenFlows = new Set<string>();
  let anyHopTruncated = false;
  let truncatedFlows = bundle.truncated;

  for (const chain of bundle.chains) {
    const resolvedHops: ResolvedHop[] = [];
    const seenNodeInChain = new Set<number>();

    for (const nodeId of chain) {
      if (seenNodeInChain.has(nodeId)) continue;
      seenNodeInChain.add(nodeId);
      const node = dag.nodes[String(nodeId)];
      if (!node || typeof node !== "object") continue;

      const ctx: SarifNodeResolveContext = {
        nodeId,
        dag,
        isRoot: nodeId === dag.root,
        isLeaf: isLeafProofNode(node),
      };
      const defaultMsg = formatProofNodeLine(nodeId, node);
      const resolved = options.resolveNodeLocation
        ? options.resolveNodeLocation(node, nodeId, ctx)
        : undefined;

      // Explicit `null` skips internal helper nodes.
      if (resolved === null) continue;

      const locInput: SarifLocationInput =
        resolved !== undefined
          ? resolved
          : options.fallbackLocation
            ? { ...options.fallbackLocation, message: defaultMsg }
            : { message: defaultMsg };

      const location = buildSarifLocation(locInput, defaultMsg);
      const kinds =
        resolved !== undefined && resolved.kinds !== undefined
          ? sanitizeKinds(resolved.kinds)
          : defaultKindsForProofNode(node);

      resolvedHops.push({
        nodeId,
        location,
        kinds,
        importance: resolved?.importance,
      });
    }

    if (resolvedHops.length === 0) continue;

    const totalSteps = resolvedHops.length;
    const { emitted, truncated } = clampHopsPreservingEndpoints(
      resolvedHops,
      maxHops,
    );

    const tfLocations: SarifThreadFlowLocation[] = emitted.map((hop, idx) => {
      const defaultImportance: SarifImportance =
        idx === 0 || idx === emitted.length - 1 ? "essential" : "important";
      return {
        location: hop.location,
        ...(hop.kinds ? { kinds: hop.kinds } : {}),
        executionOrder: idx + 1,
        importance: normalizeImportance(hop.importance, defaultImportance),
      };
    });

    const dKey = threadFlowDedupKey(tfLocations);
    if (seenFlows.has(dKey)) continue;
    seenFlows.add(dKey);

    if (threadFlows.length >= maxFlows) {
      truncatedFlows = true;
      break;
    }

    if (truncated) anyHopTruncated = true;

    const tfProps: Record<string, unknown> | undefined = truncated
      ? {
          truncated: true,
          totalSteps,
          emittedSteps: emitted.length,
          maxHops,
        }
      : undefined;

    threadFlows.push({
      id: `flow-${threadFlows.length + 1}`,
      ...(truncated
        ? {
            message: {
              text: `Derivation path truncated from ${totalSteps} steps to ${emitted.length} (maxHops=${maxHops}).`,
            },
          }
        : {}),
      locations: tfLocations,
      ...(tfProps ? { properties: tfProps } : {}),
    });
  }

  if (threadFlows.length === 0) return [];

  const baseMsg =
    options.message ??
    `Why-Provenance derivation for root proof node #${dag.root}`;
  const notes: string[] = [];
  if (anyHopTruncated) {
    notes.push(`hops truncated to maxHops=${maxHops}`);
  }
  if (truncatedFlows) {
    notes.push(`flows truncated to maxFlows=${maxFlows}`);
  }
  const flowMsg =
    notes.length > 0 ? `${baseMsg} (${notes.join("; ")})` : baseMsg;

  const cfProps: Record<string, unknown> | undefined =
    anyHopTruncated || truncatedFlows
      ? {
          ...(anyHopTruncated ? { truncatedHops: true, maxHops } : {}),
          ...(truncatedFlows ? { truncatedFlows: true, maxFlows } : {}),
        }
      : undefined;

  return [
    {
      message: { text: flowMsg },
      threadFlows,
      ...(cfProps ? { properties: cfProps } : {}),
    },
  ];
}

// ---------------------------------------------------------------------------
// Top-Level SARIF 2.1.0 Report Builder
// ---------------------------------------------------------------------------

function normalizeLevel(level: string | undefined, fallback: SarifLevel): SarifLevel {
  if (level === "error" || level === "warning" || level === "note" || level === "none") {
    return level;
  }
  return fallback;
}

/**
 * Builds an OASIS SARIF 2.1.0 log from structured Datalog findings and optional
 * `explain()` Proof DAGs.
 */
export function buildSarifReport(options: SarifReportOptions): SarifLog {
  const rules: SarifReportingDescriptor[] = [];
  const ruleIndexById = new Map<string, number>();
  const ruleDefaultLevel = new Map<string, SarifLevel>();

  const registerRule = (spec: SarifRuleSpec): number => {
    const existing = ruleIndexById.get(spec.id);
    if (existing !== undefined) return existing;
    const idx = rules.length;
    ruleIndexById.set(spec.id, idx);
    const defaultLevel = normalizeLevel(spec.defaultLevel, "warning");
    ruleDefaultLevel.set(spec.id, defaultLevel);

    let dedupTags: string[] | undefined;
    if (Array.isArray(spec.tags) && spec.tags.length > 0) {
      const seenTags = new Set<string>();
      const tagsOut: string[] = [];
      for (const t of spec.tags) {
        if (typeof t === "string" && t.length > 0 && !seenTags.has(t)) {
          seenTags.add(t);
          tagsOut.push(t);
        }
      }
      if (tagsOut.length > 0) dedupTags = tagsOut;
    }

    const props: Record<string, unknown> = {
      ...(spec.properties ?? {}),
      ...(dedupTags ? { tags: dedupTags } : {}),
    };

    const helpUri = normalizeUriField(spec.helpUri);

    rules.push({
      id: spec.id,
      ...(spec.name ? { name: spec.name } : {}),
      ...(spec.shortDescription
        ? { shortDescription: { text: spec.shortDescription } }
        : {}),
      ...(spec.fullDescription
        ? { fullDescription: { text: spec.fullDescription } }
        : {}),
      ...(helpUri ? { helpUri } : {}),
      defaultConfiguration: { level: defaultLevel },
      ...(Object.keys(props).length > 0 ? { properties: props } : {}),
    });
    return idx;
  };

  for (const r of options.rules ?? []) {
    registerRule(r);
  }

  const maxHops = clampPositiveInt(options.maxHops, 32);
  const maxFlows = clampPositiveInt(options.maxFlows, 4);
  const includeRawProofDag = options.includeRawProofDag === true;

  const results: SarifResult[] = [];
  for (const finding of options.findings) {
    const ruleIndex = registerRule({
      id: finding.ruleId,
      defaultLevel: finding.level ?? "warning",
    });
    const level = normalizeLevel(
      finding.level,
      ruleDefaultLevel.get(finding.ruleId) ?? "warning",
    );

    const rawLocs: SarifLocationInput[] =
      finding.locations && finding.locations.length > 0
        ? [...finding.locations]
        : finding.location
          ? [finding.location]
          : [{ uri: "policy.dl" }];

    const locations = rawLocs.map((loc) => buildSarifLocation(loc));
    const relatedLocations =
      finding.relatedLocations && finding.relatedLocations.length > 0
        ? finding.relatedLocations.map((loc, idx) =>
            buildSarifLocation(loc, undefined, idx + 1),
          )
        : undefined;

    const primaryLoc = locations[0];
    const primaryUri =
      primaryLoc?.physicalLocation?.artifactLocation?.uri ?? "";
    const primaryLine =
      primaryLoc?.physicalLocation?.region?.startLine ?? 0;
    const primaryLogical =
      primaryLoc?.logicalLocations?.[0]?.fullyQualifiedName ??
      primaryLoc?.logicalLocations?.[0]?.name ??
      "";

    const fpParts: ReadonlyArray<string | number | boolean | null | undefined> =
      finding.fingerprintKey !== undefined
        ? Array.isArray(finding.fingerprintKey)
          ? finding.fingerprintKey
          : [finding.ruleId, finding.fingerprintKey]
        : [finding.ruleId, primaryUri, primaryLine, primaryLogical, finding.message];

    const partialFingerprints: Record<string, string> = {
      primaryLocationLineHash: computePartialFingerprint(fpParts),
    };
    if (finding.partialFingerprints) {
      for (const [k, v] of Object.entries(finding.partialFingerprints)) {
        if (typeof v === "string" && v.length > 0) {
          partialFingerprints[k] = v;
        }
      }
    }

    const resolver = finding.resolveNodeLocation ?? options.resolveNodeLocation;
    const codeFlows =
      finding.proofDag
        ? proofDagToCodeFlows(finding.proofDag, {
            resolveNodeLocation: resolver,
            fallbackLocation: rawLocs[0],
            maxHops,
            maxFlows,
          })
        : [];

    const props: Record<string, unknown> = { ...(finding.properties ?? {}) };
    if (includeRawProofDag && finding.proofDag) {
      props.proofDag = finding.proofDag;
    }

    results.push({
      ruleId: finding.ruleId,
      ruleIndex,
      level,
      message: { text: finding.message },
      locations,
      ...(relatedLocations ? { relatedLocations } : {}),
      partialFingerprints,
      ...(codeFlows.length > 0 ? { codeFlows } : {}),
      ...(Object.keys(props).length > 0 ? { properties: props } : {}),
    });
  }

  const toolSpec = options.tool ?? {};
  const rawSemver = toolSpec.semanticVersion;
  const validSemver =
    typeof rawSemver === "string" && SEMVER_20_RE.test(rawSemver)
      ? rawSemver
      : undefined;
  const fallbackVer =
    toolSpec.version ?? (!validSemver && rawSemver ? rawSemver : undefined);

  const infoUri =
    toolSpec.informationUri === undefined
      ? "https://wehhew.github.io/latticelog/"
      : normalizeUriField(toolSpec.informationUri);

  const driver: SarifToolDriver = {
    name: toolSpec.name || "latticelog",
    ...(toolSpec.fullName ? { fullName: toolSpec.fullName } : {}),
    ...(toolSpec.organization ? { organization: toolSpec.organization } : {}),
    ...(fallbackVer ? { version: fallbackVer } : {}),
    ...(validSemver ? { semanticVersion: validSemver } : {}),
    ...(infoUri ? { informationUri: infoUri } : {}),
    rules,
  };

  const schemaUri = normalizeUriField(options.schemaUri) ?? SARIF_SCHEMA_URL;

  return {
    $schema: schemaUri,
    version: "2.1.0",
    runs: [
      {
        tool: { driver },
        results,
      },
    ],
  };
}

/** Serializes a `SarifLog` to UTF-8 JSON with a trailing newline. */
export function serializeSarifReport(log: SarifLog, pretty = true): string {
  return `${JSON.stringify(log, null, pretty ? 2 : 0)}\n`;
}
