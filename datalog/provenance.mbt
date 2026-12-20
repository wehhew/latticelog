// 【文件说明】推导溯源（Why-Provenance）：证据池、压缩回收与 JSON 导出。
// - 证据节点只追加、用整数编号互指，且始终满足“子节点编号 < 父节点编号”，
//   从根本上避免引用计数循环。
// - 读取任何证据编号前必须先预留容量（先预留后读），防止中途压缩导致编号悬空。

///|
/// Stage 5 Why-Provenance Arena, iterative order-preserving Mark-and-Compact,
/// and cold-path iterative flat JSON Proof DAG exporter.
///
/// Key invariants:
/// - Append-only integer `ProofNodeId` (`Int32`) indices strictly satisfy `0 <= child < parent`.
/// - Zero Perceus RC cycles; `ProofNodeId` is never exposed externally across `run()`.
/// - Reserve-before-read protocol: callers invoke `Engine::ensure_proof_capacity(need, staged)`
///   BEFORE reading any `Table.proofs` / `staged.proofs`, then use infallible `alloc_unchecked`.

///|
priv enum NegReason {
  AbsentInStratum
  BottomValue
  ValueMismatch(expected~ : ValId, actual~ : ValId)
}

///|
priv struct AggProofSummary {
  op : AggOp
  rel_id : Int32
  group_key : FixedArray[ValId]
  matched_count : Int32
  result : ValId
}

///|
priv enum ProofNode {
  EdbFact(
    rel_id~ : Int32,
    key~ : FixedArray[ValId],
    val~ : ValId?,
    epoch~ : Int32,
  )
  RuleDerivation(
    rule_id~ : Int32,
    head_rel_id~ : Int32,
    head_key~ : FixedArray[ValId],
    head_val~ : ValId?,
    premises~ : FixedArray[Int32],
    negations~ : FixedArray[Int32],
    aggregates~ : FixedArray[AggProofSummary],
  )
  LatticeJoin(
    rel_id~ : Int32,
    key~ : FixedArray[ValId],
    val~ : ValId,
    prev_id~ : Int32,
    contrib_id~ : Int32,
  )
  Widened(
    rel_id~ : Int32,
    key~ : FixedArray[ValId],
    prev_id~ : Int32,
    trigger_id~ : Int32,
    prev_val~ : ValId,
    trigger_val~ : ValId,
    joined_val~ : ValId,
    widened_val~ : ValId,
    upgrades_count~ : Int32,
    threshold_k~ : Int32,
  )
  Narrowed(
    rel_id~ : Int32,
    key~ : FixedArray[ValId],
    prior_id~ : Int32,
    rhs_id~ : Int32,
    prior_val~ : ValId,
    rhs_val~ : ValId,
    narrowed_val~ : ValId,
    step~ : Int32,
  )
  NegatedAbsence(
    rel_id~ : Int32,
    key_pattern~ : FixedArray[ValId?],
    val_pattern~ : ValId?,
    stratum~ : Int32,
    epoch~ : Int32,
    reason~ : NegReason,
  )
}

///|
const PROOF_GC_MIN_THRESHOLD : Int32 = 65_536

///|
priv struct ProofArena {
  max_nodes : Int32
  nodes : Array[ProofNode]
  mut dead_hint : Int32
  mut next_gc_at : Int32
}

///|
fn new_proof_arena(max_nodes : Int32) -> ProofArena {
  { max_nodes, nodes: [], dead_hint: 0, next_gc_at: PROOF_GC_MIN_THRESHOLD, }
}

///|
fn ProofArena::len(self : ProofArena) -> Int32 {
  self.nodes.length()
}

///|
fn ProofArena::has_room(self : ProofArena, need : Int32) -> Bool {
  if need <= 0 {
    return true
  }
  let cur = self.nodes.length()
  let next = cur + need
  next >= cur && next <= self.max_nodes
}

///|
/// Appends `node` without triggering compaction. Caller MUST have reserved space via
/// `Engine::ensure_proof_capacity` beforehand so no local `ProofNodeId` can dangle.
fn ProofArena::alloc_unchecked(self : ProofArena, node : ProofNode) -> Int32 {
  let id = self.nodes.length()
  self.nodes.push(node)
  id
}

///|
fn ProofArena::clear(self : ProofArena) -> Unit {
  self.nodes.clear()
  self.dead_hint = 0
  self.next_gc_at = PROOF_GC_MIN_THRESHOLD
}

///|
fn ProofArena::clone(self : ProofArena) -> ProofArena {
  {
    max_nodes: self.max_nodes,
    nodes: self.nodes.copy(),
    dead_hint: self.dead_hint,
    next_gc_at: self.next_gc_at,
  }
}

///|
fn push_proof_children(node : ProofNode, stack : Array[Int32]) -> Unit {
  match node {
    EdbFact(_) | NegatedAbsence(_) => ()
    RuleDerivation(premises~, negations~, ..) => {
      for i = 0; i < premises.length(); i = i + 1 {
        stack.push(premises.unsafe_get(i))
      }
      for i = 0; i < negations.length(); i = i + 1 {
        stack.push(negations.unsafe_get(i))
      }
    }
    LatticeJoin(prev_id~, contrib_id~, ..) => {
      stack.push(prev_id)
      stack.push(contrib_id)
    }
    Widened(prev_id~, trigger_id~, ..) => {
      stack.push(prev_id)
      stack.push(trigger_id)
    }
    Narrowed(prior_id~, rhs_id~, ..) => {
      stack.push(prior_id)
      stack.push(rhs_id)
    }
  }
}

///|
fn remap_proof_node(node : ProofNode, remap : FixedArray[Int32]) -> ProofNode {
  match node {
    EdbFact(_) | NegatedAbsence(_) => node
    RuleDerivation(
      rule_id~,
      head_rel_id~,
      head_key~,
      head_val~,
      premises~,
      negations~,
      aggregates~,
    ) => {
      let new_p = FixedArray::makei(premises.length(), i => {
        remap.unsafe_get(premises.unsafe_get(i))
      })
      let new_n = FixedArray::makei(negations.length(), i => {
        remap.unsafe_get(negations.unsafe_get(i))
      })
      RuleDerivation(
        rule_id~,
        head_rel_id~,
        head_key~,
        head_val~,
        premises=new_p,
        negations=new_n,
        aggregates~,
      )
    }
    LatticeJoin(rel_id~, key~, val~, prev_id~, contrib_id~) =>
      LatticeJoin(
        rel_id~,
        key~,
        val~,
        prev_id=remap.unsafe_get(prev_id),
        contrib_id=remap.unsafe_get(contrib_id),
      )
    Widened(
      rel_id~,
      key~,
      prev_id~,
      trigger_id~,
      prev_val~,
      trigger_val~,
      joined_val~,
      widened_val~,
      upgrades_count~,
      threshold_k~,
    ) =>
      Widened(
        rel_id~,
        key~,
        prev_id=remap.unsafe_get(prev_id),
        trigger_id=remap.unsafe_get(trigger_id),
        prev_val~,
        trigger_val~,
        joined_val~,
        widened_val~,
        upgrades_count~,
        threshold_k~,
      )
    Narrowed(
      rel_id~,
      key~,
      prior_id~,
      rhs_id~,
      prior_val~,
      rhs_val~,
      narrowed_val~,
      step~,
    ) =>
      Narrowed(
        rel_id~,
        key~,
        prior_id=remap.unsafe_get(prior_id),
        rhs_id=remap.unsafe_get(rhs_id),
        prior_val~,
        rhs_val~,
        narrowed_val~,
        step~,
      )
  }
}

///|
/// Read-only live-node counter excluding tables slated to be cleared (used by `load_program` Phase 3).
fn count_surviving_proofs(
  arena : ProofArena,
  tables : Array[Table],
  skip_rel : Array[Bool],
) -> Int32 {
  let n = arena.nodes.length()
  if n == 0 {
    return 0
  }
  let alive = FixedArray::make(n, false)
  let stack : Array[Int32] = []
  for rid = 0; rid < tables.length(); rid = rid + 1 {
    if rid < skip_rel.length() && skip_rel[rid] {
      continue
    }
    let tbl = tables[rid]
    if !tbl.has_proofs {
      continue
    }
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let pid = tbl.proofs.get(tid)
      if pid >= 0 && pid < n && !alive.unsafe_get(pid) {
        alive.unsafe_set(pid, true)
        stack.push(pid)
      }
    }
  }
  let mut live = 0
  while stack.length() > 0 {
    let cur = stack.pop().unwrap()
    live += 1
    let children : Array[Int32] = []
    push_proof_children(arena.nodes[cur], children)
    for ch in children {
      if ch >= 0 && ch < n && !alive.unsafe_get(ch) {
        alive.unsafe_set(ch, true)
        stack.push(ch)
      }
    }
  }
  live
}

///|
/// Iterative, order-preserving Mark-and-Compact over all live `Table.proofs`
/// (and optional unconsumed `extra_staged` proof IDs).
/// Preserves strict `child_id < parent_id` acyclicity invariant.
fn compact_proof_arena(
  arena : ProofArena,
  tables : Array[Table],
  extra_staged : Array[StagedTable]?,
) -> Unit {
  let n = arena.nodes.length()
  if n == 0 {
    arena.dead_hint = 0
    arena.next_gc_at = PROOF_GC_MIN_THRESHOLD
    return
  }
  let alive = FixedArray::make(n, false)
  let stack : Array[Int32] = []
  let push_root = fn(pid : Int32) -> Unit {
    if pid >= 0 && pid < n && !alive.unsafe_get(pid) {
      alive.unsafe_set(pid, true)
      stack.push(pid)
    }
  }
  for tbl in tables {
    if !tbl.has_proofs {
      continue
    }
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let pid = tbl.proofs.get(tid)
      if pid < 0 || pid >= n {
        abort("internal invariant violated: live table row missing proof_id")
      }
      push_root(pid)
    }
  }
  if extra_staged is Some(sts) {
    for st in sts {
      for pid in st.proofs {
        if pid >= 0 {
          push_root(pid)
        }
      }
    }
  }
  while stack.length() > 0 {
    let cur = stack.pop().unwrap()
    match arena.nodes[cur] {
      EdbFact(_) | NegatedAbsence(_) => ()
      RuleDerivation(premises~, negations~, ..) => {
        for i = 0; i < premises.length(); i = i + 1 {
          push_root(premises.unsafe_get(i))
        }
        for i = 0; i < negations.length(); i = i + 1 {
          push_root(negations.unsafe_get(i))
        }
      }
      LatticeJoin(prev_id~, contrib_id~, ..) => {
        push_root(prev_id)
        push_root(contrib_id)
      }
      Widened(prev_id~, trigger_id~, ..) => {
        push_root(prev_id)
        push_root(trigger_id)
      }
      Narrowed(prior_id~, rhs_id~, ..) => {
        push_root(prior_id)
        push_root(rhs_id)
      }
    }
  }

  let remap = FixedArray::make(n, -1)
  let mut live_count = 0
  for old = 0; old < n; old = old + 1 {
    if alive.unsafe_get(old) {
      remap.unsafe_set(old, live_count)
      live_count += 1
    }
  }
  if live_count == n {
    arena.dead_hint = 0
    let doubled = live_count * 2
    arena.next_gc_at = if doubled > PROOF_GC_MIN_THRESHOLD &&
      doubled > live_count {
      doubled
    } else {
      PROOF_GC_MIN_THRESHOLD
    }
    return
  }

  // Order-preserving in-place compaction (`dst <= old` always)
  for old = 0; old < n; old = old + 1 {
    let dst = remap.unsafe_get(old)
    if dst >= 0 {
      arena.nodes[dst] = remap_proof_node(arena.nodes[old], remap)
    }
  }
  while arena.nodes.length() > live_count {
    ignore(arena.nodes.pop())
  }

  // Remap all live table & staged proof references
  for tbl in tables {
    if !tbl.has_proofs {
      continue
    }
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let old = tbl.proofs.get(tid)
      tbl.proofs.set(tid, remap.unsafe_get(old))
    }
  }
  if extra_staged is Some(sts) {
    for st in sts {
      for i = 0; i < st.proofs.length(); i = i + 1 {
        let old = st.proofs[i]
        if old >= 0 {
          st.proofs[i] = remap.unsafe_get(old)
        }
      }
    }
  }
  arena.dead_hint = 0
  let doubled = live_count * 2
  arena.next_gc_at = if doubled > PROOF_GC_MIN_THRESHOLD && doubled > live_count {
    doubled
  } else {
    PROOF_GC_MIN_THRESHOLD
  }
}

///|
fn agg_op_name(op : AggOp) -> String {
  match op {
    Count => "count"
    CountDistinct => "count_distinct"
    Sum => "sum"
    Min => "min"
    Max => "max"
    CollectSet => "collect_set"
  }
}

///|
/// Cold-path iterative exporter producing a flat deduplicated JSON Proof DAG:
/// `{ "version": 1, "root": <local_id>, "nodes": { "<local_id>": { ... } } }`.
///
/// - Uses explicit iterative stacks (zero recursion; safe on 2,500+ hop chains in Wasm32).
/// - Flattens nested `LatticeJoin` chains across BOTH `prev_id` and `contrib_id` spines.
/// - Re-indexes reachable nodes in ascending arena order so `local_child < local_parent`
///   and output is 100% deterministic & independent of GC history.
fn export_proof_dag_json(
  arena : ProofArena,
  root_pid : Int32,
  vt : ValTable,
  schemas : Array[RelSchema],
  rules : Array[CompiledRule],
) -> Json raise DatalogError {
  let n = arena.nodes.length()
  let visited = FixedArray::make(n, false)
  let reachable : Array[Int32] = []
  let flat_join_pids : Array[Int32] = []
  let flat_join_lists : Array[Array[Int32]] = []
  let mut fseen_bits : FixedArray[Byte] = []
  let fseen_list : Array[Int32] = []
  let work : Array[Int32] = [root_pid]
  visited.unsafe_set(root_pid, true)

  while work.length() > 0 {
    let pid = work.pop().unwrap()
    reachable.push(pid)
    match arena.nodes[pid] {
      EdbFact(_) | NegatedAbsence(_) => ()
      RuleDerivation(premises~, negations~, ..) => {
        for i = 0; i < premises.length(); i = i + 1 {
          let ch = premises.unsafe_get(i)
          if !visited.unsafe_get(ch) {
            visited.unsafe_set(ch, true)
            work.push(ch)
          }
        }
        for i = 0; i < negations.length(); i = i + 1 {
          let ch = negations.unsafe_get(i)
          if !visited.unsafe_get(ch) {
            visited.unsafe_set(ch, true)
            work.push(ch)
          }
        }
      }
      Widened(prev_id~, trigger_id~, ..) => {
        if !visited.unsafe_get(prev_id) {
          visited.unsafe_set(prev_id, true)
          work.push(prev_id)
        }
        if !visited.unsafe_get(trigger_id) {
          visited.unsafe_set(trigger_id, true)
          work.push(trigger_id)
        }
      }
      Narrowed(prior_id~, rhs_id~, ..) => {
        if !visited.unsafe_get(prior_id) {
          visited.unsafe_set(prior_id, true)
          work.push(prior_id)
        }
        if !visited.unsafe_get(rhs_id) {
          visited.unsafe_set(rhs_id, true)
          work.push(rhs_id)
        }
      }
      LatticeJoin(rel_id=j_rel, key=j_key, prev_id~, contrib_id~, ..) => {
        // Iteratively flatten any nested LatticeJoin for the SAME (rel_id, key)
        // along BOTH `prev_id` and `contrib_id` spines (left-to-right order).
        if fseen_bits.length() == 0 {
          fseen_bits = FixedArray::make((n + 7) >> 3, b'\x00')
        }
        let inputs : Array[Int32] = []
        let fstack : Array[Int32] = [contrib_id, prev_id]
        while fstack.length() > 0 {
          let cur = fstack.pop().unwrap()
          let byte_i = cur >> 3
          let mask = (1 << (cur & 7)).to_byte()
          if (fseen_bits.unsafe_get(byte_i) & mask) != b'\x00' {
            continue
          }
          fseen_bits.unsafe_set(byte_i, fseen_bits.unsafe_get(byte_i) | mask)
          fseen_list.push(cur)
          match arena.nodes[cur] {
            LatticeJoin(
              rel_id=c_rel,
              key=c_key,
              prev_id=c_prev,
              contrib_id=c_contrib,
              ..
            ) if c_rel == j_rel && fixed_valids_eq(c_key, j_key) => {
              fstack.push(c_contrib)
              fstack.push(c_prev)
            }
            _ => {
              inputs.push(cur)
              if !visited.unsafe_get(cur) {
                visited.unsafe_set(cur, true)
                work.push(cur)
              }
            }
          }
        }
        for id in fseen_list {
          fseen_bits.unsafe_set(id >> 3, b'\x00')
        }
        fseen_list.clear()
        flat_join_pids.push(pid)
        flat_join_lists.push(inputs)
      }
    }
  }

  reachable.sort_by((a, b) => a.compare(b))
  let lookup_local = fn(target : Int32) -> Int32 {
    let mut lo = 0
    let mut hi = reachable.length() - 1
    while lo <= hi {
      let mid = lo + ((hi - lo) >> 1)
      let v = reachable[mid]
      if v == target {
        return mid
      } else if v < target {
        lo = mid + 1
      } else {
        hi = mid - 1
      }
    }
    abort("internal invariant violated: missing reachable proof node")
  }
  let join_slot_by_local : FixedArray[Int32] = if flat_join_pids.length() == 0 {
    []
  } else {
    let m = FixedArray::make(reachable.length(), -1)
    for j = 0; j < flat_join_pids.length(); j = j + 1 {
      m.unsafe_set(lookup_local(flat_join_pids[j]), j)
    }
    m
  }

  let memo = SetSortMemo::new()
  let mat_limit = vt.materialize_node_limit()
  let mat_budget = new_node_budget(mat_limit)
  let json_budget = new_node_budget(mat_limit)
  let encode_vid = fn(vid : ValId) -> Json raise DatalogError {
    encode_value_json(
      vt.materialize_bounded_opt(vid, memo, mat_budget),
      AsString,
      budget=json_budget,
    )
  }
  let encode_vids = fn(arr : FixedArray[ValId]) -> Json raise DatalogError {
    let xs : Array[Json] = Array(capacity=arr.length())
    for i = 0; i < arr.length(); i = i + 1 {
      xs.push(encode_vid(arr.unsafe_get(i)))
    }
    Json::array(xs)
  }

  let nodes_obj : Map[String, Json] = Map([])
  for local_id = 0; local_id < reachable.length(); local_id = local_id + 1 {
    let pid = reachable[local_id]
    let obj : Map[String, Json] = Map([])
    match arena.nodes[pid] {
      EdbFact(rel_id~, key~, val~, epoch~) => {
        obj["type"] = Json::string("EdbFact")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        obj["key"] = encode_vids(key)
        if val is Some(v) {
          obj["value"] = encode_vid(v)
        }
        obj["epoch"] = Json::number(epoch.to_double())
      }
      RuleDerivation(
        rule_id~,
        head_rel_id~,
        head_key~,
        head_val~,
        premises~,
        negations~,
        aggregates~,
      ) => {
        obj["type"] = Json::string("RuleDerivation")
        obj["rule_id"] = Json::number(rule_id.to_double())
        let rname = if rule_id >= 0 && rule_id < rules.length() {
          rules[rule_id].rule_name
        } else {
          schemas[head_rel_id].name
        }
        obj["rule_name"] = safe_json_string(rname)
        let head_obj : Map[String, Json] = Map([])
        head_obj["rel"] = safe_json_string(schemas[head_rel_id].name)
        head_obj["key"] = encode_vids(head_key)
        if head_val is Some(v) {
          head_obj["value"] = encode_vid(v)
        }
        obj["head"] = Json::object(head_obj)
        let ps : Array[Json] = Array(capacity=premises.length())
        for i = 0; i < premises.length(); i = i + 1 {
          ps.push(
            Json::number(lookup_local(premises.unsafe_get(i)).to_double()),
          )
        }
        obj["premises"] = Json::array(ps)
        let ns : Array[Json] = Array(capacity=negations.length())
        for i = 0; i < negations.length(); i = i + 1 {
          ns.push(
            Json::number(lookup_local(negations.unsafe_get(i)).to_double()),
          )
        }
        obj["negations"] = Json::array(ns)
        let aggs : Array[Json] = Array(capacity=aggregates.length())
        for i = 0; i < aggregates.length(); i = i + 1 {
          let a = aggregates.unsafe_get(i)
          let ao : Map[String, Json] = Map([])
          ao["op"] = Json::string(agg_op_name(a.op))
          ao["rel"] = safe_json_string(schemas[a.rel_id].name)
          ao["group_key"] = encode_vids(a.group_key)
          ao["matched_count"] = Json::number(a.matched_count.to_double())
          ao["result"] = encode_vid(a.result)
          aggs.push(Json::object(ao))
        }
        obj["aggregates"] = Json::array(aggs)
      }
      LatticeJoin(rel_id~, key~, val~, ..) => {
        obj["type"] = Json::string("LatticeJoin")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        obj["key"] = encode_vids(key)
        obj["value"] = encode_vid(val)
        let raw_inputs = flat_join_lists[join_slot_by_local.unsafe_get(local_id)]
        let ins : Array[Json] = Array(capacity=raw_inputs.length())
        for ch in raw_inputs {
          ins.push(Json::number(lookup_local(ch).to_double()))
        }
        obj["inputs"] = Json::array(ins)
      }
      Widened(
        rel_id~,
        key~,
        prev_id~,
        trigger_id~,
        prev_val~,
        trigger_val~,
        joined_val~,
        widened_val~,
        upgrades_count~,
        threshold_k~,
      ) => {
        obj["type"] = Json::string("Widened")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        obj["key"] = encode_vids(key)
        obj["prev_node"] = Json::number(lookup_local(prev_id).to_double())
        obj["trigger_node"] = Json::number(lookup_local(trigger_id).to_double())
        obj["prev_value"] = encode_vid(prev_val)
        obj["trigger_value"] = encode_vid(trigger_val)
        obj["joined_value"] = encode_vid(joined_val)
        obj["widened_value"] = encode_vid(widened_val)
        obj["upgrades_count"] = Json::number(upgrades_count.to_double())
        obj["threshold_k"] = Json::number(threshold_k.to_double())
      }
      Narrowed(
        rel_id~,
        key~,
        prior_id~,
        rhs_id~,
        prior_val~,
        rhs_val~,
        narrowed_val~,
        step~,
      ) => {
        obj["type"] = Json::string("Narrowed")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        obj["key"] = encode_vids(key)
        obj["prior_node"] = Json::number(lookup_local(prior_id).to_double())
        obj["rhs_node"] = Json::number(lookup_local(rhs_id).to_double())
        obj["prior_value"] = encode_vid(prior_val)
        obj["rhs_value"] = encode_vid(rhs_val)
        obj["narrowed_value"] = encode_vid(narrowed_val)
        obj["step"] = Json::number(step.to_double())
      }
      NegatedAbsence(
        rel_id~,
        key_pattern~,
        val_pattern~,
        stratum~,
        epoch~,
        reason~,
      ) => {
        obj["type"] = Json::string("NegatedAbsence")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        let kp : Array[Json] = Array(capacity=key_pattern.length())
        for i = 0; i < key_pattern.length(); i = i + 1 {
          match key_pattern.unsafe_get(i) {
            Some(v) => kp.push(encode_vid(v))
            None => kp.push(Json::string("_"))
          }
        }
        obj["key_pattern"] = Json::array(kp)
        if val_pattern is Some(vp) {
          obj["val_pattern"] = encode_vid(vp)
        }
        obj["stratum"] = Json::number(stratum.to_double())
        obj["epoch"] = Json::number(epoch.to_double())
        match reason {
          AbsentInStratum => obj["reason"] = Json::string("absent_in_stratum")
          BottomValue => obj["reason"] = Json::string("bottom_value")
          ValueMismatch(expected~, actual~) => {
            obj["reason"] = Json::string("value_mismatch")
            obj["expected"] = encode_vid(expected)
            obj["actual"] = encode_vid(actual)
          }
        }
      }
    }
    nodes_obj[local_id.to_string()] = Json::object(obj)
  }

  let root_obj : Map[String, Json] = Map([])
  root_obj["version"] = Json::number(1.0)
  root_obj["root"] = Json::number(lookup_local(root_pid).to_double())
  root_obj["nodes"] = Json::object(nodes_obj)
  Json::object(root_obj)
}

///|
fn fixed_valids_eq(a : FixedArray[ValId], b : FixedArray[ValId]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i = 0; i < a.length(); i = i + 1 {
    if a.unsafe_get(i) != b.unsafe_get(i) {
      return false
    }
  }
  true
}
