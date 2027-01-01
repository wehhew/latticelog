import type { ProofDag, ProofNode } from "./types.js";

export type { ProofAggregate, ProofDag, ProofHead, ProofNode } from "./types.js";

/** Formats a proof node's JSON value into concise human-readable text. */
export function formatProofValue(v: unknown): string {
  if (v === null || v === undefined) return "null";
  if (
    typeof v === "string" ||
    typeof v === "number" ||
    typeof v === "boolean" ||
    typeof v === "bigint"
  ) {
    return String(v);
  }
  if (Array.isArray(v)) {
    return `{${v.map(formatProofValue).join(", ")}}`;
  }
  if (typeof v === "object") {
    const o = v as Record<string, unknown>;
    if ("$top" in o && o.$top === true) return "⊤";
    if ("$interval" in o) {
      const iv = o.$interval;
      if (iv === "empty") return "∅";
      if (typeof iv === "object" && iv !== null) {
        const i = iv as Record<string, unknown>;
        const lo = i.lo === null || i.lo === undefined ? "-∞" : String(i.lo);
        const hi = i.hi === null || i.hi === undefined ? "+∞" : String(i.hi);
        return `[${lo}, ${hi}]`;
      }
    }
    if ("$custom" in o) {
      const tag = String(o.$custom);
      const hex =
        typeof o.payload === "string" && o.payload.length > 0
          ? `:0x${o.payload}`
          : "";
      return `Custom(#${tag}${hex})`;
    }
  }
  return JSON.stringify(v);
}

/** Returns all direct upstream dependency node IDs referenced by `node`. */
export function getProofNodeDeps(node: ProofNode): number[] {
  if (!node || typeof node !== "object") return [];
  const pushNum = (out: number[], v: unknown): void => {
    if (typeof v === "number" && Number.isInteger(v)) out.push(v);
  };
  const pushArr = (out: number[], arr: unknown): void => {
    if (Array.isArray(arr)) {
      for (const item of arr) pushNum(out, item);
    }
  };
  switch (node.type) {
    case "EdbFact":
    case "NegatedAbsence":
      return [];
    case "RuleDerivation": {
      const out: number[] = [];
      pushArr(out, node.premises);
      pushArr(out, node.negations);
      return out;
    }
    case "LatticeJoin": {
      const out: number[] = [];
      pushArr(out, node.inputs);
      return out;
    }
    case "Widened": {
      const out: number[] = [];
      pushNum(out, node.prev_node);
      pushNum(out, node.trigger_node);
      return out;
    }
    case "Narrowed": {
      const out: number[] = [];
      pushNum(out, node.prior_node);
      pushNum(out, node.rhs_node);
      return out;
    }
    default:
      return [];
  }
}

/** Collects all leaf `EdbFact` nodes reachable from `dag.root`. */
export function collectProofLeaves(
  dag: ProofDag,
): Array<{ readonly id: number; readonly node: Extract<ProofNode, { type: "EdbFact" }> }> {
  const visited = new Set<number>();
  const stack: number[] = [dag.root];
  const leaves: Array<{
    readonly id: number;
    readonly node: Extract<ProofNode, { type: "EdbFact" }>;
  }> = [];
  while (stack.length > 0) {
    const id = stack.pop()!;
    if (visited.has(id)) continue;
    visited.add(id);
    const node = dag.nodes[String(id)];
    if (!node) continue;
    if (node.type === "EdbFact") {
      leaves.push({ id, node });
    } else {
      for (const dep of getProofNodeDeps(node)) {
        if (!visited.has(dep)) stack.push(dep);
      }
    }
  }
  leaves.sort((a, b) => a.id - b.id);
  return leaves;
}

/** Counts reachable proof nodes grouped by their semantic `ProofNode.type`. */
export function countProofNodesByType(dag: ProofDag): Record<string, number> {
  const counts: Record<string, number> = {};
  for (const node of Object.values(dag.nodes)) {
    counts[node.type] = (counts[node.type] ?? 0) + 1;
  }
  return counts;
}

/** Finds all nodes in `dag` matching `predicate`, sorted by numeric node ID. */
export function findProofNodes(
  dag: ProofDag,
  predicate: (node: ProofNode, id: number) => boolean,
): Array<{ readonly id: number; readonly node: ProofNode }> {
  const out: Array<{ readonly id: number; readonly node: ProofNode }> = [];
  for (const [k, node] of Object.entries(dag.nodes)) {
    const id = Number(k);
    if (Number.isFinite(id) && predicate(node, id)) {
      out.push({ id, node });
    }
  }
  out.sort((a, b) => a.id - b.id);
  return out;
}

/** Formats one `ProofNode` into a concise single-line description. */
export function formatProofNodeLine(id: number, node: ProofNode): string {
  if (!node || typeof node !== "object") {
    return `#${id} [Unknown]`;
  }
  const fmtList = (arr: unknown): string =>
    Array.isArray(arr) ? arr.map(formatProofValue).join(", ") : "";
  switch (node.type) {
    case "EdbFact": {
      const k = fmtList(node.key);
      const val =
        node.value !== undefined ? `; ${formatProofValue(node.value)}` : "";
      return `#${id} [EdbFact] ${node.rel ?? "?"}(${k}${val})`;
    }
    case "RuleDerivation": {
      const head = node.head && typeof node.head === "object" ? node.head : undefined;
      const k = fmtList(head?.key);
      const val =
        head && head.value !== undefined
          ? `; ${formatProofValue(head.value)}`
          : "";
      return `#${id} [Rule #${node.rule_id ?? "?"}] ${head?.rel ?? "?"}(${k}${val})`;
    }
    case "LatticeJoin": {
      const k = fmtList(node.key);
      return `#${id} [LatticeJoin] ${node.rel ?? "?"}(${k}; ${formatProofValue(node.value)})`;
    }
    case "Widened": {
      const k = fmtList(node.key);
      return `#${id} [Widened] ${node.rel ?? "?"}(${k}): ${formatProofValue(node.prev_value)} -> ${formatProofValue(node.widened_value)}`;
    }
    case "Narrowed": {
      const k = fmtList(node.key);
      return `#${id} [Narrowed] ${node.rel ?? "?"}(${k}): ${formatProofValue(node.prior_value)} -> ${formatProofValue(node.narrowed_value)}`;
    }
    case "NegatedAbsence": {
      const p = fmtList(node.key_pattern);
      const val =
        node.val_pattern !== undefined
          ? `; ${formatProofValue(node.val_pattern)}`
          : "";
      return `#${id} [NegatedAbsence] not ${node.rel ?? "?"}(${p}${val})`;
    }
    default: {
      const t = (node as { readonly type?: unknown }).type;
      return `#${id} [${typeof t === "string" && t.length > 0 ? t : "Unknown"}]`;
    }
  }
}

/** Renders a human-readable indented proof tree string starting at `dag.root`. */
export function formatProofTree(dag: ProofDag, maxDepth = 32): string {
  const lines: string[] = [];
  const stack: Array<{ id: number; depth: number }> = [
    { id: dag.root, depth: 0 },
  ];
  const expanded = new Set<number>();
  while (stack.length > 0) {
    const item = stack.pop()!;
    const node = dag.nodes[String(item.id)];
    const indent = "  ".repeat(item.depth);
    if (!node) {
      lines.push(`${indent}#${item.id} [missing]`);
      continue;
    }
    if (expanded.has(item.id)) {
      lines.push(`${indent}${formatProofNodeLine(item.id, node)} (see above)`);
      continue;
    }
    expanded.add(item.id);
    lines.push(`${indent}${formatProofNodeLine(item.id, node)}`);
    if (item.depth < maxDepth) {
      const deps = getProofNodeDeps(node);
      for (let i = deps.length - 1; i >= 0; i -= 1) {
        stack.push({ id: deps[i], depth: item.depth + 1 });
      }
    }
  }
  return lines.join("\n");
}

/** Returns a concise one-line summary of the Proof DAG (root, total nodes, leaf EDB count). */
export function summarizeProofDag(dag: ProofDag): string {
  const rootNode = dag.nodes[String(dag.root)];
  const total = Object.keys(dag.nodes).length;
  const leaves = collectProofLeaves(dag).length;
  const rootText = rootNode
    ? formatProofNodeLine(dag.root, rootNode)
    : `#${dag.root}`;
  return `${rootText} (${total} nodes, ${leaves} base facts)`;
}
