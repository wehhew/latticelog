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
  switch (node.type) {
    case "EdbFact":
    case "NegatedAbsence":
      return [];
    case "RuleDerivation": {
      const out = [...node.premises];
      if (node.negations) {
        for (const n of node.negations) out.push(n);
      }
      return out;
    }
    case "LatticeJoin":
      return [...node.inputs];
    case "Widened":
      return [node.prev_node, node.trigger_node];
    case "Narrowed":
      return [node.prior_node, node.rhs_node];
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
  switch (node.type) {
    case "EdbFact": {
      const k = node.key.map(formatProofValue).join(", ");
      const val =
        node.value !== undefined ? `; ${formatProofValue(node.value)}` : "";
      return `#${id} [EdbFact] ${node.rel}(${k}${val})`;
    }
    case "RuleDerivation": {
      const k = node.head.key.map(formatProofValue).join(", ");
      const val =
        node.head.value !== undefined
          ? `; ${formatProofValue(node.head.value)}`
          : "";
      return `#${id} [Rule #${node.rule_id}] ${node.head.rel}(${k}${val})`;
    }
    case "LatticeJoin": {
      const k = node.key.map(formatProofValue).join(", ");
      return `#${id} [LatticeJoin] ${node.rel}(${k}; ${formatProofValue(node.value)})`;
    }
    case "Widened": {
      const k = node.key.map(formatProofValue).join(", ");
      return `#${id} [Widened] ${node.rel}(${k}): ${formatProofValue(node.prev_value)} -> ${formatProofValue(node.widened_value)}`;
    }
    case "Narrowed": {
      const k = node.key.map(formatProofValue).join(", ");
      return `#${id} [Narrowed] ${node.rel}(${k}): ${formatProofValue(node.prior_value)} -> ${formatProofValue(node.narrowed_value)}`;
    }
    case "NegatedAbsence": {
      const p = node.key_pattern.map(formatProofValue).join(", ");
      const val =
        node.val_pattern !== undefined
          ? `; ${formatProofValue(node.val_pattern)}`
          : "";
      return `#${id} [NegatedAbsence] not ${node.rel}(${p}${val})`;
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
