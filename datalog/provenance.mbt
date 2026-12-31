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
    key_pattern~ : FixedArray[ValId], // val_bottom for wildcard `_`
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
  mut total_allocated : Int64
}

///|
fn new_proof_arena(max_nodes : Int32) -> ProofArena {
  {
    max_nodes,
    nodes: [],
    dead_hint: 0,
    next_gc_at: PROOF_GC_MIN_THRESHOLD,
    total_allocated: 0L,
  }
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
  self.total_allocated = self.total_allocated + 1L
  id
}

///|
fn ProofArena::clear(self : ProofArena) -> Unit {
  self.nodes.clear()
  self.dead_hint = 0
  self.next_gc_at = PROOF_GC_MIN_THRESHOLD
  self.total_allocated = 0L
}

///|
fn ProofArena::clone(self : ProofArena) -> ProofArena {
  {
    max_nodes: self.max_nodes,
    nodes: self.nodes.copy(),
    dead_hint: self.dead_hint,
    next_gc_at: self.next_gc_at,
    total_allocated: self.total_allocated,
  }
}

///|
fn sat_add_i32(a : Int32, b : Int32) -> Int32 {
  if b <= 0 {
    a
  } else if a > 2_147_483_647 - b {
    2_147_483_647
  } else {
    a + b
  }
}

///|
fn ProofArena::bump_dead_hint(self : ProofArena, delta : Int32) -> Unit {
  self.dead_hint = sat_add_i32(self.dead_hint, delta)
}

///|
fn ProofArena::update_next_gc_at(self : ProofArena, live_count : Int32) -> Unit {
  self.dead_hint = 0
  let doubled = live_count * 2
  self.next_gc_at = if doubled > PROOF_GC_MIN_THRESHOLD && doubled > live_count {
    doubled
  } else {
    PROOF_GC_MIN_THRESHOLD
  }
}

///|
fn for_each_proof_child(node : ProofNode, f : (Int32) -> Unit) -> Unit {
  match node {
    EdbFact(_) | NegatedAbsence(_) => ()
    RuleDerivation(premises~, negations~, ..) => {
      for i = 0; i < premises.length(); i = i + 1 {
        f(premises.unsafe_get(i))
      }
      for i = 0; i < negations.length(); i = i + 1 {
        f(negations.unsafe_get(i))
      }
    }
    LatticeJoin(prev_id~, contrib_id~, ..) => {
      f(prev_id)
      f(contrib_id)
    }
    Widened(prev_id~, trigger_id~, ..) => {
      f(prev_id)
      f(trigger_id)
    }
    Narrowed(prior_id~, rhs_id~, ..) => {
      f(prior_id)
      f(rhs_id)
    }
  }
}

///|
fn remap_id_arr(
  src : FixedArray[Int32],
  remap : FixedArray[Int32],
) -> FixedArray[Int32] {
  let n = src.length()
  if n == 0 {
    return src
  }
  let out = FixedArray::make(n, -1)
  for i = 0; i < n; i = i + 1 {
    out.unsafe_set(i, remap.unsafe_get(src.unsafe_get(i)))
  }
  out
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
    ) =>
      RuleDerivation(
        rule_id~,
        head_rel_id~,
        head_key~,
        head_val~,
        premises=remap_id_arr(premises, remap),
        negations=remap_id_arr(negations, remap),
        aggregates~,
      )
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
fn for_each_proof_valids(node : ProofNode, f : (ValId) -> Unit) -> Unit {
  match node {
    EdbFact(key~, val~, ..) => {
      for i = 0; i < key.length(); i = i + 1 {
        f(key.unsafe_get(i))
      }
      if val is Some(v) {
        f(v)
      }
    }
    RuleDerivation(head_key~, head_val~, aggregates~, ..) => {
      for i = 0; i < head_key.length(); i = i + 1 {
        f(head_key.unsafe_get(i))
      }
      if head_val is Some(v) {
        f(v)
      }
      for i = 0; i < aggregates.length(); i = i + 1 {
        let a = aggregates.unsafe_get(i)
        for j = 0; j < a.group_key.length(); j = j + 1 {
          f(a.group_key.unsafe_get(j))
        }
        f(a.result)
      }
    }
    LatticeJoin(key~, val~, ..) => {
      for i = 0; i < key.length(); i = i + 1 {
        f(key.unsafe_get(i))
      }
      f(val)
    }
    Widened(key~, prev_val~, trigger_val~, joined_val~, widened_val~, ..) => {
      for i = 0; i < key.length(); i = i + 1 {
        f(key.unsafe_get(i))
      }
      f(prev_val)
      f(trigger_val)
      f(joined_val)
      f(widened_val)
    }
    Narrowed(key~, prior_val~, rhs_val~, narrowed_val~, ..) => {
      for i = 0; i < key.length(); i = i + 1 {
        f(key.unsafe_get(i))
      }
      f(prior_val)
      f(rhs_val)
      f(narrowed_val)
    }
    NegatedAbsence(key_pattern~, val_pattern~, reason~, ..) => {
      for i = 0; i < key_pattern.length(); i = i + 1 {
        f(key_pattern.unsafe_get(i))
      }
      if val_pattern is Some(v) {
        f(v)
      }
      match reason {
        ValueMismatch(expected~, actual~) => {
          f(expected)
          f(actual)
        }
        AbsentInStratum | BottomValue => ()
      }
    }
  }
}

///|
fn remap_vid_arr(
  src : FixedArray[ValId],
  remap : (ValId) -> ValId,
) -> FixedArray[ValId] {
  let n = src.length()
  if n == 0 {
    return src
  }
  FixedArray::makei(n, i => remap(src.unsafe_get(i)))
}

///|
fn remap_vid_opt(v : ValId?, remap : (ValId) -> ValId) -> ValId? {
  match v {
    Some(x) => Some(remap(x))
    None => None
  }
}

///|
/// Rebuilds a `ProofNode` with fresh remapped `FixedArray[ValId]` payloads
/// (zero in-place mutation so sibling `Engine::fork()` proofs never alias).
fn remap_proof_node_valids(
  node : ProofNode,
  remap : (ValId) -> ValId,
) -> ProofNode {
  match node {
    EdbFact(rel_id~, key~, val~, epoch~) =>
      EdbFact(
        rel_id~,
        key=remap_vid_arr(key, remap),
        val=remap_vid_opt(val, remap),
        epoch~,
      )
    RuleDerivation(
      rule_id~,
      head_rel_id~,
      head_key~,
      head_val~,
      premises~,
      negations~,
      aggregates~,
    ) => {
      let new_aggs = if aggregates.length() == 0 {
        aggregates
      } else {
        FixedArray::makei(aggregates.length(), i => {
          let a = aggregates.unsafe_get(i)
          {
            op: a.op,
            rel_id: a.rel_id,
            group_key: remap_vid_arr(a.group_key, remap),
            matched_count: a.matched_count,
            result: remap(a.result),
          }
        })
      }
      RuleDerivation(
        rule_id~,
        head_rel_id~,
        head_key=remap_vid_arr(head_key, remap),
        head_val=remap_vid_opt(head_val, remap),
        premises~,
        negations~,
        aggregates=new_aggs,
      )
    }
    LatticeJoin(rel_id~, key~, val~, prev_id~, contrib_id~) =>
      LatticeJoin(
        rel_id~,
        key=remap_vid_arr(key, remap),
        val=remap(val),
        prev_id~,
        contrib_id~,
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
        key=remap_vid_arr(key, remap),
        prev_id~,
        trigger_id~,
        prev_val=remap(prev_val),
        trigger_val=remap(trigger_val),
        joined_val=remap(joined_val),
        widened_val=remap(widened_val),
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
        key=remap_vid_arr(key, remap),
        prior_id~,
        rhs_id~,
        prior_val=remap(prior_val),
        rhs_val=remap(rhs_val),
        narrowed_val=remap(narrowed_val),
        step~,
      )
    NegatedAbsence(
      rel_id~,
      key_pattern~,
      val_pattern~,
      stratum~,
      epoch~,
      reason~,
    ) => {
      let new_reason = match reason {
        ValueMismatch(expected~, actual~) =>
          ValueMismatch(expected=remap(expected), actual=remap(actual))
        AbsentInStratum | BottomValue => reason
      }
      NegatedAbsence(
        rel_id~,
        key_pattern=remap_vid_arr(key_pattern, remap),
        val_pattern=remap_vid_opt(val_pattern, remap),
        stratum~,
        epoch~,
        reason=new_reason,
      )
    }
  }
}

///|
fn remap_proof_node_epochs(
  node : ProofNode,
  map_ep : (Int32) -> Int32,
) -> ProofNode {
  match node {
    EdbFact(rel_id~, key~, val~, epoch~) =>
      EdbFact(rel_id~, key~, val~, epoch=map_ep(epoch))
    NegatedAbsence(
      rel_id~,
      key_pattern~,
      val_pattern~,
      stratum~,
      epoch~,
      reason~,
    ) =>
      NegatedAbsence(
        rel_id~,
        key_pattern~,
        val_pattern~,
        stratum~,
        epoch=map_ep(epoch),
        reason~,
      )
    other => other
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
  let push_root = fn(pid : Int32) -> Unit {
    if pid >= 0 && pid < n && !alive.unsafe_get(pid) {
      alive.unsafe_set(pid, true)
      stack.push(pid)
    }
  }
  for rid = 0; rid < tables.length(); rid = rid + 1 {
    if rid < skip_rel.length() && skip_rel[rid] {
      continue
    }
    let tbl = tables[rid]
    if !tbl.has_proofs {
      continue
    }
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      push_root(tbl.proofs.get(tid))
    }
  }
  let mut live = 0
  while stack.length() > 0 {
    let cur = stack.pop().unwrap()
    live += 1
    for_each_proof_child(arena.nodes[cur], push_root)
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
    arena.update_next_gc_at(0)
    return
  }
  let remap = FixedArray::make(n, -1)
  let stack : Array[Int32] = []
  let push_root = fn(pid : Int32) -> Unit {
    if pid >= 0 && pid < n && remap.unsafe_get(pid) == -1 {
      remap.unsafe_set(pid, -2)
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
    for_each_proof_child(arena.nodes[cur], push_root)
  }

  let mut live_count = 0
  let mut first_dead = -1
  for old = 0; old < n; old = old + 1 {
    if remap.unsafe_get(old) == -2 {
      remap.unsafe_set(old, live_count)
      live_count += 1
    } else if first_dead < 0 {
      first_dead = old
    }
  }
  if first_dead < 0 {
    arena.update_next_gc_at(live_count)
    return
  }

  // Order-preserving in-place compaction (`dst <= old`); prefix `[0 ..< first_dead)`
  // has `remap[k] == k` and all children `< k < first_dead`, so it needs zero work.
  for old = first_dead; old < n; old = old + 1 {
    let dst = remap.unsafe_get(old)
    if dst >= 0 {
      arena.nodes[dst] = remap_proof_node(arena.nodes[old], remap)
    }
  }
  arena.nodes.truncate(live_count)

  // Remap all live table & staged proof references >= first_dead
  for tbl in tables {
    if !tbl.has_proofs {
      continue
    }
    for tid = 0; tid < tbl.len; tid = tid + 1 {
      let old = tbl.proofs.get(tid)
      if old >= first_dead {
        tbl.proofs.set(tid, remap.unsafe_get(old))
      }
    }
  }
  if extra_staged is Some(sts) {
    for st in sts {
      for i = 0; i < st.proofs.length(); i = i + 1 {
        let old = st.proofs[i]
        if old >= first_dead {
          st.proofs[i] = remap.unsafe_get(old)
        }
      }
    }
  }
  arena.update_next_gc_at(live_count)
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
/// Compact open-addressed integer set (`>= 0` keys, `-1` empty sentinel) with
/// O(|inputs|) `clear()`. Used by `export_proof_dag_json` so single-node `explain()`
/// scales as O(|SubDAG|) rather than O(|ProofArena|).
priv struct SparseIntSet {
  mut keys : FixedArray[Int32]
  mut mask : Int32
  mut len : Int32
}

///|
fn new_sparse_int_set() -> SparseIntSet {
  { keys: [], mask: 0, len: 0, }
}

///|
fn SparseIntSet::clear(self : SparseIntSet) -> Unit {
  if self.len > 0 {
    if self.keys.length() <= 64 {
      self.keys.fill(-1)
    } else {
      self.keys = []
      self.mask = 0
    }
    self.len = 0
  }
}

///|
fn SparseIntSet::insert_new(self : SparseIntSet, k : Int32) -> Bool {
  let cap = self.keys.length()
  if cap == 0 {
    self.keys = FixedArray::make(16, -1)
    self.mask = 15
  } else if self.len + 1 >= cap - (cap >> 2) {
    let ncap = cap * 2
    let nmask = ncap - 1
    let nkeys = FixedArray::make(ncap, -1)
    for i = 0; i < cap; i = i + 1 {
      let ok = self.keys.unsafe_get(i)
      if ok >= 0 {
        let mut p = (finalize_hash(ok.reinterpret_as_uint()) &
        nmask.reinterpret_as_uint()).reinterpret_as_int()
        while nkeys.unsafe_get(p) >= 0 {
          p = (p + 1) & nmask
        }
        nkeys.unsafe_set(p, ok)
      }
    }
    self.keys = nkeys
    self.mask = nmask
  }
  let mask = self.mask
  let mut pos = (finalize_hash(k.reinterpret_as_uint()) &
  mask.reinterpret_as_uint()).reinterpret_as_int()
  while true {
    let cur = self.keys.unsafe_get(pos)
    if cur < 0 {
      self.keys.unsafe_set(pos, k)
      self.len += 1
      return true
    }
    if cur == k {
      return false
    }
    pos = (pos + 1) & mask
  }
  false
}

///|
fn find_local_pid(reachable : Array[Int32], target : Int32) -> Int32 {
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

///|
fn json_i32(n : Int32) -> Json {
  Json::number(n.to_double())
}

///|
fn json_local_pid(reachable : Array[Int32], id : Int32) -> Json {
  json_i32(find_local_pid(reachable, id))
}

///|
fn encode_local_ids(reachable : Array[Int32], ids : ArrayView[Int32]) -> Json {
  let xs : Array[Json] = Array(capacity=ids.length())
  for id in ids {
    xs.push(json_local_pid(reachable, id))
  }
  Json::array(xs)
}

///|
priv struct ProofJsonCtx {
  vt : ValTable
  memo : SetSortMemo
  mat_budget : NodeBudget
  json_budget : NodeBudget
}

///|
fn ProofJsonCtx::vid(
  self : ProofJsonCtx,
  vid : ValId,
) -> Json raise DatalogError {
  encode_value_json(
    self.vt.materialize_bounded_opt(vid, self.memo, self.mat_budget),
    AsString,
    budget=self.json_budget,
  )
}

///|
fn ProofJsonCtx::vids(
  self : ProofJsonCtx,
  arr : FixedArray[ValId],
) -> Json raise DatalogError {
  let xs : Array[Json] = Array(capacity=arr.length())
  for i = 0; i < arr.length(); i = i + 1 {
    xs.push(self.vid(arr.unsafe_get(i)))
  }
  Json::array(xs)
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
  rules : FixedArray[CompiledRule],
) -> Json raise DatalogError {
  let visited = new_sparse_int_set()
  let reachable : Array[Int32] = []
  let flat_join_pids : Array[Int32] = []
  let flat_join_lists : Array[Array[Int32]] = []
  let fseen = new_sparse_int_set()
  let work : Array[Int32] = [root_pid]
  ignore(visited.insert_new(root_pid))

  let mark_work = fn(ch : Int32) -> Unit {
    if visited.insert_new(ch) {
      work.push(ch)
    }
  }

  while work.length() > 0 {
    let pid = work.pop().unwrap()
    reachable.push(pid)
    match arena.nodes[pid] {
      LatticeJoin(rel_id=j_rel, key=j_key, prev_id~, contrib_id~, ..) => {
        // Iteratively flatten any nested LatticeJoin for the SAME (rel_id, key)
        // along BOTH `prev_id` and `contrib_id` spines (left-to-right order).
        let inputs : Array[Int32] = []
        let fstack : Array[Int32] = [contrib_id, prev_id]
        while fstack.length() > 0 {
          let cur = fstack.pop().unwrap()
          if !fseen.insert_new(cur) {
            continue
          }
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
              mark_work(cur)
            }
          }
        }
        fseen.clear()
        flat_join_pids.push(pid)
        flat_join_lists.push(inputs)
      }
      other => for_each_proof_child(other, mark_work)
    }
  }

  reachable.sort_by((a, b) => a.compare(b))
  let join_slot_by_local : FixedArray[Int32] = if flat_join_pids.length() == 0 {
    []
  } else {
    let m = FixedArray::make(reachable.length(), -1)
    for j = 0; j < flat_join_pids.length(); j = j + 1 {
      m.unsafe_set(find_local_pid(reachable, flat_join_pids[j]), j)
    }
    m
  }

  let mat_limit = vt.materialize_node_limit()
  let enc : ProofJsonCtx = {
    vt,
    memo: SetSortMemo::new(),
    mat_budget: new_node_budget(mat_limit),
    json_budget: new_node_budget(mat_limit),
  }

  let nodes_obj : Map[String, Json] = Map([])
  for local_id = 0; local_id < reachable.length(); local_id = local_id + 1 {
    let pid = reachable[local_id]
    let obj : Map[String, Json] = Map([])
    match arena.nodes[pid] {
      EdbFact(rel_id~, key~, val~, epoch~) => {
        obj["type"] = Json::string("EdbFact")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        obj["key"] = enc.vids(key)
        if val is Some(v) {
          obj["value"] = enc.vid(v)
        }
        obj["epoch"] = json_i32(epoch)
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
        obj["rule_id"] = json_i32(rule_id)
        let rname = if rule_id >= 0 && rule_id < rules.length() {
          rules[rule_id].rule_name
        } else {
          schemas[head_rel_id].name
        }
        obj["rule_name"] = safe_json_string(rname)
        let head_obj : Map[String, Json] = Map([])
        head_obj["rel"] = safe_json_string(schemas[head_rel_id].name)
        head_obj["key"] = enc.vids(head_key)
        if head_val is Some(v) {
          head_obj["value"] = enc.vid(v)
        }
        obj["head"] = Json::object(head_obj)
        obj["premises"] = encode_local_ids(reachable, premises)
        obj["negations"] = encode_local_ids(reachable, negations)
        let aggs : Array[Json] = Array(capacity=aggregates.length())
        for i = 0; i < aggregates.length(); i = i + 1 {
          let a = aggregates.unsafe_get(i)
          let ao : Map[String, Json] = Map([])
          ao["op"] = Json::string(agg_op_name(a.op))
          ao["rel"] = safe_json_string(schemas[a.rel_id].name)
          ao["group_key"] = enc.vids(a.group_key)
          ao["matched_count"] = json_i32(a.matched_count)
          ao["result"] = enc.vid(a.result)
          aggs.push(Json::object(ao))
        }
        obj["aggregates"] = Json::array(aggs)
      }
      LatticeJoin(rel_id~, key~, val~, ..) => {
        obj["type"] = Json::string("LatticeJoin")
        obj["rel"] = safe_json_string(schemas[rel_id].name)
        obj["key"] = enc.vids(key)
        obj["value"] = enc.vid(val)
        let raw_inputs = flat_join_lists[join_slot_by_local.unsafe_get(local_id)]
        obj["inputs"] = encode_local_ids(reachable, raw_inputs)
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
        obj["key"] = enc.vids(key)
        obj["prev_node"] = json_local_pid(reachable, prev_id)
        obj["trigger_node"] = json_local_pid(reachable, trigger_id)
        obj["prev_value"] = enc.vid(prev_val)
        obj["trigger_value"] = enc.vid(trigger_val)
        obj["joined_value"] = enc.vid(joined_val)
        obj["widened_value"] = enc.vid(widened_val)
        obj["upgrades_count"] = json_i32(upgrades_count)
        obj["threshold_k"] = json_i32(threshold_k)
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
        obj["key"] = enc.vids(key)
        obj["prior_node"] = json_local_pid(reachable, prior_id)
        obj["rhs_node"] = json_local_pid(reachable, rhs_id)
        obj["prior_value"] = enc.vid(prior_val)
        obj["rhs_value"] = enc.vid(rhs_val)
        obj["narrowed_value"] = enc.vid(narrowed_val)
        obj["step"] = json_i32(step)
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
          let v = key_pattern.unsafe_get(i)
          if v == val_bottom {
            kp.push(Json::string("_"))
          } else {
            kp.push(enc.vid(v))
          }
        }
        obj["key_pattern"] = Json::array(kp)
        if val_pattern is Some(vp) {
          obj["val_pattern"] = enc.vid(vp)
        }
        obj["stratum"] = json_i32(stratum)
        obj["epoch"] = json_i32(epoch)
        match reason {
          AbsentInStratum => obj["reason"] = Json::string("absent_in_stratum")
          BottomValue => obj["reason"] = Json::string("bottom_value")
          ValueMismatch(expected~, actual~) => {
            obj["reason"] = Json::string("value_mismatch")
            obj["expected"] = enc.vid(expected)
            obj["actual"] = enc.vid(actual)
          }
        }
      }
    }
    nodes_obj[local_id.to_string()] = Json::object(obj)
  }

  let root_obj : Map[String, Json] = Map([])
  root_obj["version"] = json_i32(1)
  root_obj["root"] = json_local_pid(reachable, root_pid)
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
