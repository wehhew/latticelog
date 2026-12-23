///|
/// Pure MoonBit browser bridge for `wehhew/latticelog` Playground
/// (Offline Lockfile/SBOM Auditor + Interactive Datalog Playground
/// + Why-Provenance SVG DAG Explorer).
///
/// Strictly depends ONLY on the frozen public `.mbti` of `wehhew/latticelog`.

///|
const AUDIT_RULES_DSL : String =
  #|rel Root(pkg: Str).
  #|rel Pkg(pkg: Str, name: Str, version: Str, is_dev: Bool).
  #|rel PkgLic(pkg: Str, lic: Str).
  #|rel Dep(src: Str, dst: Str, is_dev_edge: Bool).
  #|rel Cve(pkg: Str, cve: Str, sev: Str, summary: Str).
  #|rel VexExempt(pkg: Str, cve: Str).
  #|rel StrongCopyleft(lic: Str).
  #|rel Permissive(lic: Str).
  #|
  #|// 1. Shortest production hop distance from Root (filters dev edges & dev-only pkgs)
  #|lat ProdDist(pkg: Str; hops: Min<Int>).
  #|ProdDist(r; 0) :- Root(r).
  #|ProdDist(dst; h + 1) :- ProdDist(src; h), Dep(src, dst, false), Pkg(dst, _, _, false).
  #|
  #|// 2. Transitive license contagion over production dependency graph
  #|lat TransLic(pkg: Str; lics: SetUnion).
  #|TransLic(p; set[l]) :- PkgLic(p, l), ProdDist(p; _).
  #|TransLic(src; s) :- Dep(src, dst, false), ProdDist(src; _), TransLic(dst; s).
  #|
  #|// 3. Strong copyleft risk & permissive-root license conflict
  #|rel CopyleftRisk(pkg: Str, lic: Str).
  #|CopyleftRisk(p, l) :- TransLic(p; s), StrongCopyleft(l), l in s.
  #|
  #|rel LicenseConflict(root: Str, root_lic: Str, bad_lic: Str).
  #|LicenseConflict(r, rl, bl) :- Root(r), PkgLic(r, rl), Permissive(rl), CopyleftRisk(r, bl).
  #|
  #|// 4. Transitive CVE impact with stratified VEX exemption (`not VexExempt`)
  #|rel ActiveCve(pkg: Str, cve: Str, sev: Str).
  #|ActiveCve(p, cve, sev) :- Cve(p, cve, sev, _), not VexExempt(p, cve).
  #|
  #|rel VulnImpact(pkg: Str, origin_pkg: Str, cve: Str, sev: Str).
  #|VulnImpact(p, p, cve, sev) :- ActiveCve(p, cve, sev), ProdDist(p; _).
  #|VulnImpact(src, orig, cve, sev) :- Dep(src, dst, false), ProdDist(src; _), VulnImpact(dst, orig, cve, sev).

///|
priv struct AuditSession {
  eng : @latticelog.Engine
  format : String
  root_pkg : String
  all_prod_edges : Array[(String, String)]
  removed_edges : Map[String, Bool]
  all_cves : Array[(String, String, String, String)]
  vex_set : Map[String, Bool]
}

///|
let audit_session : Ref[AuditSession?] = Ref(None)

///|
let playground_engine : Ref[@latticelog.Engine?] = Ref(None)

///|
fn make_err_json(e : @latticelog.DatalogError) -> String {
  let m : Map[String, Json] = Map([])
  m["ok"] = Json::boolean(false)
  m["code"] = Json::string(e.code())
  m["message"] = Json::string(e.message())
  m["diagnostic"] = Json::string(e.format_diagnostic())
  match e.hint() {
    Some(h) => m["hint"] = Json::string(h)
    None => ()
  }
  Json::object(m).stringify()
}

///|
fn make_msg_err(code : String, msg : String) -> String {
  let m : Map[String, Json] = Map([])
  m["ok"] = Json::boolean(false)
  m["code"] = Json::string(code)
  m["message"] = Json::string(msg)
  m["diagnostic"] = Json::string("error[\{code}]: \{msg}")
  Json::object(m).stringify()
}

///|
fn stats_to_json(st : @latticelog.RunStats) -> Json {
  let m : Map[String, Json] = Map([])
  m["iterations"] = Json::number(st.iterations().to_double())
  m["total_facts"] = Json::number(st.total_facts().to_double())
  m["widening_applied"] = Json::number(st.widening_applied().to_double())
  m["narrowing_applied"] = Json::number(st.narrowing_applied().to_double())
  m["strata_evaluated"] = Json::number(st.strata_evaluated().to_double())
  m["index_entries"] = Json::number(st.index_entries().to_double())
  m["arena_cells"] = Json::number(st.arena_cells().to_double())
  m["string_bytes"] = Json::number(st.string_bytes().to_double())
  m["proof_nodes"] = Json::number(st.proof_nodes().to_double())
  Json::object(m)
}

///|
fn is_strong_copyleft_lic(lic : String) -> Bool {
  match lic {
    "GPL-2.0"
    | "GPL-2.0-only"
    | "GPL-2.0-or-later"
    | "GPL-3.0"
    | "GPL-3.0-only"
    | "GPL-3.0-or-later"
    | "AGPL-3.0"
    | "AGPL-3.0-only"
    | "AGPL-3.0-or-later"
    | "SSPL-1.0"
    | "GPL"
    | "AGPL" => true
    _ => false
  }
}

///|
priv enum SpdxTok {
  LParen
  RParen
  Or
  And
  With
  Id(String)
}

///|
fn tokenize_spdx(raw : String) -> Array[SpdxTok] {
  let toks : Array[SpdxTok] = []
  let cur = StringBuilder()
  let flush = fn() -> Unit {
    let s = cur.to_string()
    cur.reset()
    if s.length() == 0 {
      return
    }
    if s == "OR" || s == "or" {
      toks.push(Or)
    } else if s == "AND" || s == "and" {
      toks.push(And)
    } else if s == "WITH" || s == "with" {
      toks.push(With)
    } else {
      toks.push(Id(s))
    }
  }
  for i = 0; i < raw.length(); i = i + 1 {
    let c = raw.unsafe_get(i)
    if c == '(' {
      flush()
      toks.push(LParen)
    } else if c == ')' {
      flush()
      toks.push(RParen)
    } else if c == ',' || c == ';' {
      flush()
      toks.push(And)
    } else if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
      flush()
    } else {
      cur.write_char(Int32::unsafe_to_char(c.to_int()))
    }
  }
  flush()
  toks
}

///|
priv struct SpdxResult {
  lics : Array[String]
  has_copyleft : Bool
}

///|
fn push_unique_str(arr : Array[String], s : String) -> Unit {
  for existing in arr {
    if existing == s {
      return
    }
  }
  arr.push(s)
}

///|
fn spdx_parse_or(
  toks : Array[SpdxTok],
  pos : Ref[Int32],
  depth : Int32,
) -> SpdxResult {
  let branches : Array[SpdxResult] = [spdx_parse_and(toks, pos, depth)]
  while pos.val < toks.length() && toks[pos.val] is Or {
    pos.val += 1
    branches.push(spdx_parse_and(toks, pos, depth))
  }
  if branches.length() == 1 {
    return branches[0]
  }
  let mut any_clean = false
  for b in branches {
    if !b.has_copyleft && b.lics.length() > 0 {
      any_clean = true
      break
    }
  }
  let merged : Array[String] = []
  if any_clean {
    for b in branches {
      if !b.has_copyleft {
        for l in b.lics {
          push_unique_str(merged, l)
        }
      }
    }
    { lics: merged, has_copyleft: false, }
  } else {
    let mut has_cp = false
    for b in branches {
      if b.has_copyleft {
        has_cp = true
      }
      for l in b.lics {
        push_unique_str(merged, l)
      }
    }
    { lics: merged, has_copyleft: has_cp, }
  }
}

///|
fn spdx_parse_and(
  toks : Array[SpdxTok],
  pos : Ref[Int32],
  depth : Int32,
) -> SpdxResult {
  let merged : Array[String] = []
  let mut has_cp = false
  let first = spdx_parse_atom(toks, pos, depth)
  for l in first.lics {
    push_unique_str(merged, l)
  }
  if first.has_copyleft {
    has_cp = true
  }
  while pos.val < toks.length() {
    match toks[pos.val] {
      And => {
        pos.val += 1
        let nxt = spdx_parse_atom(toks, pos, depth)
        for l in nxt.lics {
          push_unique_str(merged, l)
        }
        if nxt.has_copyleft {
          has_cp = true
        }
      }
      Id(_) | LParen => {
        let nxt = spdx_parse_atom(toks, pos, depth)
        for l in nxt.lics {
          push_unique_str(merged, l)
        }
        if nxt.has_copyleft {
          has_cp = true
        }
      }
      _ => break
    }
  }
  { lics: merged, has_copyleft: has_cp, }
}

///|
fn spdx_parse_atom(
  toks : Array[SpdxTok],
  pos : Ref[Int32],
  depth : Int32,
) -> SpdxResult {
  if pos.val >= toks.length() || depth > 32 {
    return { lics: [], has_copyleft: false, }
  }
  match toks[pos.val] {
    LParen => {
      pos.val += 1
      let inner = spdx_parse_or(toks, pos, depth + 1)
      if pos.val < toks.length() && toks[pos.val] is RParen {
        pos.val += 1
      }
      inner
    }
    Id(base) => {
      pos.val += 1
      if pos.val + 1 < toks.length() && toks[pos.val] is With {
        match toks[pos.val + 1] {
          Id(exc) => {
            pos.val += 2
            let combined = "\{base} WITH \{exc}"
            return { lics: [combined], has_copyleft: false, }
          }
          _ => ()
        }
      }
      { lics: [base], has_copyleft: is_strong_copyleft_lic(base), }
    }
    _ => {
      pos.val += 1
      { lics: [], has_copyleft: false, }
    }
  }
}

///|
fn split_spdx_licenses(raw : String) -> Array[String] {
  let toks = tokenize_spdx(raw)
  if toks.length() == 0 {
    return ["UNKNOWN"]
  }
  let pos : Ref[Int32] = Ref(0)
  let res = spdx_parse_or(toks, pos, 0)
  if res.lics.length() == 0 {
    ["UNKNOWN"]
  } else {
    res.lics
  }
}

///|
fn find_last_substr(haystack : String, needle : String) -> Int32 {
  let hlen = haystack.length()
  let nlen = needle.length()
  if nlen == 0 || nlen > hlen {
    return -1
  }
  let mut i = hlen - nlen
  while i >= 0 {
    let mut matched = true
    for j = 0; j < nlen; j = j + 1 {
      if haystack.unsafe_get(i + j) != needle.unsafe_get(j) {
        matched = false
        break
      }
    }
    if matched {
      return i
    }
    i -= 1
  }
  -1
}

///|
fn extract_npm_pkg_name(path : String) -> String {
  let marker = "node_modules/"
  let idx = find_last_substr(path, marker)
  if idx >= 0 {
    path.clamped_view(start=idx + marker.length(), end=path.length()).to_owned()
  } else {
    path
  }
}

///|
fn follow_link_path(link_map : Map[String, String], start : String) -> String {
  let mut cur = start
  for _hop = 0; _hop < 16; _hop = _hop + 1 {
    match link_map.get(cur) {
      Some(next) => if next == cur { break } else { cur = next }
      None => break
    }
  }
  cur
}

///|
fn is_workspace_member_path(p : String) -> Bool {
  p.length() > 0 &&
  !p.has_prefix("node_modules/") &&
  find_last_substr(p, "/node_modules/") < 0
}

///|
fn resolve_npm_dep_path(
  packages : Map[String, Json],
  link_map : Map[String, String],
  from_path : String,
  dep_name : String,
) -> String? {
  let eff_from = follow_link_path(link_map, from_path)
  if eff_from.length() == 0 {
    let direct = "node_modules/" + dep_name
    if packages.contains(direct) {
      return Some(follow_link_path(link_map, direct))
    }
    return None
  }
  let mut cur = eff_from
  while true {
    let cand = cur + "/node_modules/" + dep_name
    if packages.contains(cand) {
      return Some(follow_link_path(link_map, cand))
    }
    let slash_idx = find_last_substr(cur, "/")
    if slash_idx <= 0 {
      break
    }
    cur = cur.clamped_view(start=0, end=slash_idx).to_owned()
  }
  let top = "node_modules/" + dep_name
  if packages.contains(top) {
    Some(follow_link_path(link_map, top))
  } else {
    None
  }
}

///|
fn seed_license_policies(
  eng : @latticelog.Engine,
) -> Unit raise @latticelog.DatalogError {
  let strong = [
    "GPL-2.0", "GPL-2.0-only", "GPL-2.0-or-later", "GPL-3.0", "GPL-3.0-only", "GPL-3.0-or-later",
    "AGPL-3.0", "AGPL-3.0-only", "AGPL-3.0-or-later", "SSPL-1.0", "GPL", "AGPL",
  ]
  for l in strong {
    ignore(eng.add_fact("StrongCopyleft", [Str(l)]))
  }
  let perm = [
    "MIT", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "ISC", "0BSD", "Unlicense",
  ]
  for l in perm {
    ignore(eng.add_fact("Permissive", [Str(l)]))
  }
}

///|
fn match_builtin_sample_advisories(
  name : String,
  ver : String,
) -> Array[(String, String, String)] {
  let out : Array[(String, String, String)] = []
  if name == "crypto-utils" && ver == "0.9.3" {
    out.push(
      (
        "CVE-2026-4102", "critical", "Weak nonce reuse in legacy AES-GCM wrapper",
      ),
    )
  } else if name == "legacy-xml" && ver == "1.2.0" {
    out.push(
      ("CVE-2025-8814", "high", "XXE entity expansion in default XML parser"),
    )
  } else if name == "fast-zip" && ver == "0.4.1" {
    out.push(("CVE-2026-1903", "high", "Zip Slip path traversal on extract"))
  } else if name == "lodash" &&
    (ver.has_prefix("4.17.1") || ver.has_prefix("3.")) {
    out.push(("CVE-2021-23337", "high", "Command injection via template()"))
  } else if name == "minimist" &&
    (ver.has_prefix("0.") || ver == "1.2.0" || ver == "1.2.5") {
    out.push(
      ("CVE-2021-44906", "critical", "Prototype pollution in argument parser"),
    )
  } else if name == "qs" && ver.has_prefix("6.5.") {
    out.push(
      ("CVE-2022-24999", "high", "Prototype pollution via __proto__ key"),
    )
  } else if name == "axios" && ver.has_prefix("0.21.") {
    out.push(("CVE-2021-3749", "high", "ReDoS in trim utility"))
  }
  out
}

///|
fn str_field(
  obj : Map[String, Json],
  key : String,
  fallback : String,
) -> String {
  match obj.get(key) {
    Some(String(s)) => s
    _ => fallback
  }
}

///|
fn bool_field(obj : Map[String, Json], key : String, fallback : Bool) -> Bool {
  match obj.get(key) {
    Some(True) => true
    Some(False) => false
    _ => fallback
  }
}

///|
fn extract_licenses_from_obj(obj : Map[String, Json]) -> Array[String] {
  match obj.get("license") {
    Some(String(s)) => return split_spdx_licenses(s)
    Some(Object(lm)) =>
      match lm.get("type") {
        Some(String(s)) => return split_spdx_licenses(s)
        _ => ()
      }
    _ => ()
  }
  match obj.get("licenses") {
    Some(Array(arr)) => {
      let out : Array[String] = []
      for item in arr {
        match item {
          String(s) =>
            for t in split_spdx_licenses(s) {
              out.push(t)
            }
          Object(im) =>
            match im.get("expression") {
              Some(String(s)) =>
                for t in split_spdx_licenses(s) {
                  out.push(t)
                }
              _ =>
                match im.get("license") {
                  Some(Object(inner)) =>
                    match inner.get("id") {
                      Some(String(s)) =>
                        for t in split_spdx_licenses(s) {
                          out.push(t)
                        }
                      _ =>
                        match inner.get("name") {
                          Some(String(s)) =>
                            for t in split_spdx_licenses(s) {
                              out.push(t)
                            }
                          _ => ()
                        }
                    }
                  _ =>
                    match im.get("type") {
                      Some(String(s)) =>
                        for t in split_spdx_licenses(s) {
                          out.push(t)
                        }
                      _ => ()
                    }
                }
            }
          _ => ()
        }
      }
      if out.length() > 0 {
        return out
      }
    }
    _ => ()
  }
  ["UNKNOWN"]
}

///|
fn ingest_package_lock(
  eng : @latticelog.Engine,
  doc : Map[String, Json],
) -> (String, Array[(String, String)], Array[(String, String, String, String)]) raise @latticelog.DatalogError {
  guard doc.get("packages") is Some(Object(packages)) else {
    raise @latticelog.DatalogError::make(
      InvalidJson,
      "package-lock.json must contain a `packages` object (npm lockfileVersion 2 or 3)",
    )
  }
  let top_name = str_field(doc, "name", "app-root")
  let top_ver = str_field(doc, "version", "1.0.0")

  // Pass 0: collect workspace symlink entries (`link: true` + `resolved`) so
  // ghost `@0.0.0` nodes are never emitted and link targets keep real names.
  let link_map : Map[String, String] = Map([])
  let reverse_link_name : Map[String, String] = Map([])

  let paths : Array[String] = []
  packages.each((k, _) => paths.push(k))
  paths.sort_by((a, b) => a.lexical_compare(b))

  for p in paths {
    guard packages[p] is Object(entry) else { continue }
    if bool_field(entry, "link", false) {
      match entry.get("resolved") {
        Some(String(target)) if target.length() > 0 && packages.contains(target) => {
          link_map[p] = target
          if !reverse_link_name.contains(target) {
            reverse_link_name[target] = extract_npm_pkg_name(p)
          }
        }
        _ => ()
      }
    }
  }

  // Pass 1: build canonical `pkg_id` per non-link lockfile path & merge `is_dev` (prod wins)
  let path_to_id : Map[String, String] = Map([])
  let pkg_meta : Map[String, (String, String, Bool)] = Map([])
  let pkg_lics : Map[String, Map[String, Bool]] = Map([])
  let mut root_id = "\{top_name}@\{top_ver}"

  for p in paths {
    if link_map.contains(p) {
      continue
    }
    guard packages[p] is Object(entry) else { continue }
    let (pname, pver, is_dev) = if p.length() == 0 {
      let n = str_field(entry, "name", top_name)
      let v = str_field(entry, "version", top_ver)
      (n, v, false)
    } else {
      let fallback_name = match reverse_link_name.get(p) {
        Some(rn) => rn
        None => extract_npm_pkg_name(p)
      }
      let n = str_field(entry, "name", fallback_name)
      let v = str_field(entry, "version", "0.0.0")
      let d = bool_field(entry, "dev", false) ||
        bool_field(entry, "devOptional", false)
      (n, v, d)
    }
    let pid = "\{pname}@\{pver}"
    if p.length() == 0 {
      root_id = pid
    }
    path_to_id[p] = pid
    match pkg_meta.get(pid) {
      Some((en, ev, ed)) => pkg_meta[pid] = (en, ev, ed && is_dev)
      None => pkg_meta[pid] = (pname, pver, is_dev)
    }
    let lmap = match pkg_lics.get(pid) {
      Some(m) => m
      None => {
        let m : Map[String, Bool] = Map([])
        pkg_lics[pid] = m
        m
      }
    }
    for lic in extract_licenses_from_obj(entry) {
      lmap[lic] = true
    }
  }

  // Batch-load Root, Pkg, PkgLic via JSON rows
  ignore(eng.add_fact("Root", [Str(root_id)]))
  let pkg_rows : Array[Json] = []
  let lic_rows : Array[Json] = []
  let cves : Array[(String, String, String, String)] = []
  let seen_cve : Map[String, Bool] = Map([])

  let pids : Array[String] = []
  pkg_meta.each((pid, _) => pids.push(pid))
  pids.sort_by((a, b) => a.lexical_compare(b))
  for pid in pids {
    let (name, ver, is_dev) = pkg_meta[pid]
    let po : Map[String, Json] = Map([])
    po["pkg"] = Json::string(pid)
    po["name"] = Json::string(name)
    po["version"] = Json::string(ver)
    po["is_dev"] = Json::boolean(is_dev)
    pkg_rows.push(Json::object(po))

    match pkg_lics.get(pid) {
      Some(lm) => {
        let ls : Array[String] = []
        lm.each((l, _) => ls.push(l))
        ls.sort_by((a, b) => a.lexical_compare(b))
        for l in ls {
          let lo : Map[String, Json] = Map([])
          lo["pkg"] = Json::string(pid)
          lo["lic"] = Json::string(l)
          lic_rows.push(Json::object(lo))
        }
      }
      None => ()
    }
    for adv in match_builtin_sample_advisories(name, ver) {
      let ck = "\{pid}::\{adv.0}"
      if !seen_cve.contains(ck) {
        seen_cve[ck] = true
        cves.push((pid, adv.0, adv.1, adv.2))
      }
    }
  }
  ignore(eng.load_json_rows("Pkg", Json::array(pkg_rows)))
  ignore(eng.load_json_rows("PkgLic", Json::array(lic_rows)))

  // Pass 2: resolve dependency edges (`dependencies`, `optionalDependencies`,
  // non-optional `peerDependencies`, `devDependencies`, and Monorepo workspace roots)
  let dep_rows : Array[Json] = []
  let prod_edges : Array[(String, String)] = []
  let seen_edge : Map[String, Bool] = Map([])
  let record_edge = fn(
    src_id : String,
    dst_id : String,
    is_dev_edge : Bool,
  ) -> Unit {
    let ek = "\{src_id}=>\{dst_id}:\{is_dev_edge}"
    if !seen_edge.contains(ek) {
      seen_edge[ek] = true
      let eo : Map[String, Json] = Map([])
      eo["src"] = Json::string(src_id)
      eo["dst"] = Json::string(dst_id)
      eo["is_dev_edge"] = Json::boolean(is_dev_edge)
      dep_rows.push(Json::object(eo))
      if !is_dev_edge {
        prod_edges.push((src_id, dst_id))
      }
    }
  }
  let add_dep_map = fn(
    from_path : String,
    src_id : String,
    dmap : Map[String, Json],
    is_dev_edge : Bool,
    peer_meta : Map[String, Json]?,
  ) -> Unit {
    let dkeys : Array[String] = []
    dmap.each((k, _) => dkeys.push(k))
    dkeys.sort_by((a, b) => a.lexical_compare(b))
    for dn in dkeys {
      if peer_meta is Some(pm) {
        if pm.get(dn) is Some(Object(pentry)) &&
          bool_field(pentry, "optional", false) {
          continue
        }
      }
      match resolve_npm_dep_path(packages, link_map, from_path, dn) {
        Some(target_path) =>
          match path_to_id.get(target_path) {
            Some(dst_id) => record_edge(src_id, dst_id, is_dev_edge)
            None => ()
          }
        None => ()
      }
    }
  }
  for p in paths {
    if link_map.contains(p) {
      continue
    }
    guard packages[p] is Object(entry) else { continue }
    let src_id = path_to_id[p]
    let src_dev = pkg_meta[src_id].2
    if is_workspace_member_path(p) && !src_dev && src_id != root_id {
      record_edge(root_id, src_id, false)
    }
    if entry.get("dependencies") is Some(Object(dm)) {
      add_dep_map(p, src_id, dm, src_dev, None)
    }
    if entry.get("optionalDependencies") is Some(Object(om)) {
      add_dep_map(p, src_id, om, src_dev, None)
    }
    if entry.get("peerDependencies") is Some(Object(pm)) {
      let peer_meta = match entry.get("peerDependenciesMeta") {
        Some(Object(meta)) => Some(meta)
        _ => None
      }
      add_dep_map(p, src_id, pm, src_dev, peer_meta)
    }
    if p.length() == 0 && entry.get("devDependencies") is Some(Object(devm)) {
      add_dep_map(p, src_id, devm, true, None)
    }
  }
  ignore(eng.load_json_rows("Dep", Json::array(dep_rows)))

  // Optional embedded `vulnerabilities` array (custom extension for lockfile samples)
  if doc.get("vulnerabilities") is Some(Array(varr)) {
    for vitem in varr {
      if vitem is Object(vm) {
        let pkg = str_field(vm, "pkg", "")
        let cve = str_field(vm, "cve", "")
        let sev = str_field(vm, "sev", "high")
        let sum = str_field(vm, "summary", "")
        if pkg.length() > 0 && cve.length() > 0 {
          let ck = "\{pkg}::\{cve}"
          if !seen_cve.contains(ck) {
            seen_cve[ck] = true
            cves.push((pkg, cve, sev, sum))
          }
        }
      }
    }
  }

  for c in cves {
    ignore(eng.add_fact("Cve", [Str(c.0), Str(c.1), Str(c.2), Str(c.3)]))
  }
  (root_id, prod_edges, cves)
}

///|
fn ingest_cyclonedx(
  eng : @latticelog.Engine,
  doc_json : Json,
  doc : Map[String, Json],
) -> (String, Array[(String, String)], Array[(String, String, String, String)]) raise @latticelog.DatalogError {
  // Auxiliary raw-license staging relation (only added for CycloneDX docs)
  eng.load_program("rel CdxLicRaw(pkg: Str, raw_lic: Str).")

  // Declaratively project CycloneDX `components` (with Coalesce fallbacks for
  // missing `name`/`version` and heterogeneous `licenses[]` shapes) & `dependencies`.
  let spec = @latticelog.ShredSpec::new([
    @latticelog.ShredRule::new(
      path=[Field("components"), EachElem],
      rel="Pkg",
      cols=[
        Field("bom-ref"),
        Coalesce([Field("name"), Field("bom-ref")]),
        Coalesce([Field("version"), Const(Str("0.0.0"))]),
        Const(Bool(false)),
      ],
      bind=[("pkg", Field("bom-ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("licenses"), EachElem],
          rel="CdxLicRaw",
          cols=[
            Ctx("pkg"),
            Coalesce([
              Path(["license", "id"]),
              Path(["license", "name"]),
              Field("expression"),
            ]),
          ],
          optional=true,
        ),
      ],
      optional=true,
    ),
    @latticelog.ShredRule::new(
      path=[Field("dependencies"), EachElem],
      bind=[("src", Field("ref"))],
      children=[
        @latticelog.ShredRule::new(
          path=[Field("dependsOn"), EachElem],
          rel="Dep",
          cols=[Ctx("src"), SelfVal, Const(Bool(false))],
          optional=true,
        ),
      ],
      optional=true,
    ),
  ])
  ignore(eng.load_json_shred(doc_json, spec))

  // Expand shredded SPDX expressions into normalized `PkgLic` facts
  let seen_lic_pkg : Map[String, Bool] = Map([])
  for row in eng.query("CdxLicRaw") {
    match (row[0], row[1]) {
      (Str(pkg), Str(raw_lic)) => {
        seen_lic_pkg[pkg] = true
        for tok in split_spdx_licenses(raw_lic) {
          ignore(eng.add_fact("PkgLic", [Str(pkg), Str(tok)]))
        }
      }
      _ => ()
    }
  }

  // Root from metadata.component (fallback: first component)
  let mut root_id = ""
  if doc.get("metadata") is Some(Object(mm)) &&
    mm.get("component") is Some(Object(rc)) {
    let rref = str_field(rc, "bom-ref", str_field(rc, "name", "sbom-root"))
    let rname = str_field(rc, "name", rref)
    let rver = str_field(rc, "version", "1.0.0")
    root_id = rref
    ignore(eng.add_fact("Root", [Str(rref)]))
    ignore(eng.add_fact("Pkg", [Str(rref), Str(rname), Str(rver), Bool(false)]))
    seen_lic_pkg[rref] = true
    for l in extract_licenses_from_obj(rc) {
      ignore(eng.add_fact("PkgLic", [Str(rref), Str(l)]))
    }
  }

  for row in eng.query("Pkg") {
    match row[0] {
      Str(cref) => {
        if root_id.length() == 0 {
          root_id = cref
          ignore(eng.add_fact("Root", [Str(cref)]))
        }
        if !seen_lic_pkg.contains(cref) {
          ignore(eng.add_fact("PkgLic", [Str(cref), Str("UNKNOWN")]))
        }
      }
      _ => ()
    }
  }

  let prod_edges : Array[(String, String)] = []
  for row in eng.query("Dep") {
    match (row[0], row[1], row[2]) {
      (Str(s), Str(d), Bool(false)) => prod_edges.push((s, d))
      _ => ()
    }
  }

  let cves : Array[(String, String, String, String)] = []
  if doc.get("vulnerabilities") is Some(Array(varr)) {
    for vitem in varr {
      if vitem is Object(vm) {
        let cid = str_field(vm, "id", "")
        if cid.length() == 0 {
          continue
        }
        let mut sev = "high"
        if vm.get("ratings") is Some(Array(rats)) &&
          rats.length() > 0 &&
          rats[0] is Object(rm) {
          sev = str_field(rm, "severity", "high")
        } else if vm.get("rating") is Some(Object(rm)) {
          sev = str_field(rm, "severity", "high")
        }
        let summary = str_field(vm, "description", "")
        if vm.get("affects") is Some(Array(affs)) {
          for af in affs {
            if af is Object(am) {
              let pref = str_field(am, "ref", "")
              if pref.length() > 0 {
                ignore(
                  eng.add_fact("Cve", [
                    Str(pref),
                    Str(cid),
                    Str(sev),
                    Str(summary),
                  ]),
                )
                cves.push((pref, cid, sev, summary))
              }
            }
          }
        }
      }
    }
  }
  (root_id, prod_edges, cves)
}

///|
fn build_audit_snapshot(
  sess : AuditSession,
  st : @latticelog.RunStats,
) -> String raise @latticelog.DatalogError {
  let eng = sess.eng
  let out : Map[String, Json] = Map([])
  out["ok"] = Json::boolean(true)
  out["format"] = Json::string(sess.format)
  out["root"] = Json::string(sess.root_pkg)
  out["stats"] = stats_to_json(st)
  out["plan"] = ToJson::to_json(eng.explain_plan())

  // Use safe AsNumber for small hop counts in `ProdDist`
  out["prod_dist"] = eng.query_json("ProdDist", int_encoding=AsNumber)
  out["trans_lic"] = eng.query_json("TransLic")
  out["copyleft_risks"] = eng.query_json("CopyleftRisk")
  out["license_conflicts"] = eng.query_json("LicenseConflict")
  out["vuln_impacts"] = eng.query_json("VulnImpact")
  out["all_pkgs"] = eng.query_json("Pkg")

  let edge_arr : Array[Json] = []
  for pair in sess.all_prod_edges {
    let ek = "\{pair.0}=>\{pair.1}"
    let eo : Map[String, Json] = Map([])
    eo["src"] = Json::string(pair.0)
    eo["dst"] = Json::string(pair.1)
    eo["removed"] = Json::boolean(sess.removed_edges.contains(ek))
    edge_arr.push(Json::object(eo))
  }
  out["edges"] = Json::array(edge_arr)

  let cve_arr : Array[Json] = []
  for c in sess.all_cves {
    let vk = "\{c.0}::\{c.1}"
    let co : Map[String, Json] = Map([])
    co["pkg"] = Json::string(c.0)
    co["cve"] = Json::string(c.1)
    co["sev"] = Json::string(c.2)
    co["summary"] = Json::string(c.3)
    co["exempt"] = Json::boolean(sess.vex_set.contains(vk))
    cve_arr.push(Json::object(co))
  }
  out["cves"] = Json::array(cve_arr)

  Json::object(out).stringify()
}

///|
/// Returns the underlying `wehhew/latticelog` semantic version string.
#export_name("engine_version")
pub fn engine_version() -> String {
  @latticelog.version()
}

///|
/// Returns the built-in Lattice Datalog ruleset used by the offline SBOM and lockfile auditor.
#export_name("audit_rules_dsl")
pub fn audit_rules_dsl() -> String {
  AUDIT_RULES_DSL
}

///|
/// Loads an npm `package-lock.json` (v2/v3) or CycloneDX SBOM JSON string together with optional
/// extra CVE advisories JSON, runs the full supply-chain audit fixpoint, and returns a JSON snapshot.
#export_name("audit_load")
pub fn audit_load(json_str : String, extra_cves_json : String) -> String {
  try {
    let parsed = @json.parse(json_str, preserve_number_repr=true) catch {
      err => return make_msg_err("E012", "JSON parse error: \{err.to_string()}")
    }
    guard parsed is Object(doc) else {
      return make_msg_err("E012", "Top-level document must be a JSON object")
    }
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(
        max_facts=2_000_000,
        max_arena_cells=8_000_000,
        max_index_entries=8_000_000,
        max_proof_nodes=2_000_000,
        enable_provenance=true,
      ),
    )
    eng.load_program(AUDIT_RULES_DSL)
    seed_license_policies(eng)

    let (format, root_pkg, prod_edges, cves) = if doc.contains("packages") {
      let (r, es, cs) = ingest_package_lock(eng, doc)
      ("npm-package-lock", r, es, cs)
    } else if doc.contains("components") ||
      doc.get("bomFormat") == Some(Json::string("CycloneDX")) {
      let (r, es, cs) = ingest_cyclonedx(eng, parsed, doc)
      ("cyclonedx-sbom", r, es, cs)
    } else {
      return make_msg_err(
        "E012", "Unrecognized document format: expected npm package-lock.json (`packages`) or CycloneDX SBOM (`components`)",
      )
    }

    // Optional user-supplied extra CVEs
    if extra_cves_json.length() > 2 {
      let extra_parsed = @json.parse(extra_cves_json, preserve_number_repr=true) catch {
        err =>
          return make_msg_err(
            "E012",
            "Invalid extra CVEs JSON: \{err.to_string()}",
          )
      }
      if extra_parsed is Array(arr) {
        for item in arr {
          if item is Object(cm) {
            let pkg = str_field(cm, "pkg", "")
            let cve = str_field(cm, "cve", "")
            let sev = str_field(cm, "sev", "high")
            let sum = str_field(cm, "summary", "")
            if pkg.length() > 0 && cve.length() > 0 {
              if eng.add_fact("Cve", [Str(pkg), Str(cve), Str(sev), Str(sum)]) {
                cves.push((pkg, cve, sev, sum))
              }
            }
          }
        }
      }
    }

    let st = eng.run()
    let sess : AuditSession = {
      eng,
      format,
      root_pkg,
      all_prod_edges: prod_edges,
      removed_edges: Map([]),
      all_cves: cves,
      vex_set: Map([]),
    }
    audit_session.val = Some(sess)
    build_audit_snapshot(sess, st)
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Toggles a production dependency edge (`Dep(src, dst, false)`) in the active audit session
/// via `retract` or `add_fact`, recomputes the fixpoint, and returns the updated JSON snapshot.
#export_name("audit_toggle_edge")
pub fn audit_toggle_edge(src : String, dst : String, remove : Bool) -> String {
  match audit_session.val {
    None =>
      make_msg_err(
        "E018", "No active audit session; load a lockfile or SBOM first.",
      )
    Some(sess) =>
      try {
        let ek = "\{src}=>\{dst}"
        if remove {
          ignore(sess.eng.retract("Dep", [Str(src), Str(dst), Bool(false)]))
          sess.removed_edges[ek] = true
        } else {
          ignore(sess.eng.add_fact("Dep", [Str(src), Str(dst), Bool(false)]))
          sess.removed_edges.remove(ek)
        }
        let st = sess.eng.run()
        build_audit_snapshot(sess, st)
      } catch {
        e => make_err_json(e)
      }
  }
}

///|
/// Toggles a stratified VEX exemption (`VexExempt(pkg, cve)`) in the active audit session,
/// recomputes the fixpoint, and returns the updated JSON snapshot.
#export_name("audit_toggle_vex")
pub fn audit_toggle_vex(pkg : String, cve : String, exempt : Bool) -> String {
  match audit_session.val {
    None =>
      make_msg_err(
        "E018", "No active audit session; load a lockfile or SBOM first.",
      )
    Some(sess) =>
      try {
        let vk = "\{pkg}::\{cve}"
        if exempt {
          ignore(sess.eng.add_fact("VexExempt", [Str(pkg), Str(cve)]))
          sess.vex_set[vk] = true
        } else {
          ignore(sess.eng.retract("VexExempt", [Str(pkg), Str(cve)]))
          sess.vex_set.remove(vk)
        }
        let st = sess.eng.run()
        build_audit_snapshot(sess, st)
      } catch {
        e => make_err_json(e)
      }
  }
}

///|
/// Injects a custom CVE advisory (`Cve(pkg, cve, sev, summary)`) into the active audit session,
/// recomputes the fixpoint, and returns the updated JSON snapshot.
#export_name("audit_add_cve")
pub fn audit_add_cve(
  pkg : String,
  cve : String,
  sev : String,
  summary : String,
) -> String {
  match audit_session.val {
    None =>
      make_msg_err(
        "E018", "No active audit session; load a lockfile or SBOM first.",
      )
    Some(sess) =>
      try {
        if sess.eng.add_fact("Cve", [Str(pkg), Str(cve), Str(sev), Str(summary)]) {
          sess.all_cves.push((pkg, cve, sev, summary))
        }
        let st = sess.eng.run()
        build_audit_snapshot(sess, st)
      } catch {
        e => make_err_json(e)
      }
  }
}

///|
fn bytes_to_lower_hex(bs : Bytes) -> String {
  let buf = StringBuilder()
  for i = 0; i < bs.length(); i = i + 1 {
    let b = bs[i].to_int()
    let hi = (b >> 4) & 0xF
    let lo = b & 0xF
    buf.write_char(
      Int32::unsafe_to_char(if hi < 10 { 48 + hi } else { 87 + hi }),
    )
    buf.write_char(
      Int32::unsafe_to_char(if lo < 10 { 48 + lo } else { 87 + lo }),
    )
  }
  buf.to_string()
}

///|
fn int64_matches_json_as_string(v : Int64, j : Json) -> Bool {
  match j {
    String(s) => s == v.to_string()
    Number(_, repr=Some(raw)) => raw == v.to_string()
    Number(d, repr=None) => d == v.to_double() && d == d.trunc()
    _ => false
  }
}

///|
fn value_matches_as_string_json(v : @latticelog.Value, j : Json) -> Bool {
  match v {
    Int(i) => int64_matches_json_as_string(i, j)
    Float(d) =>
      match j {
        Number(jn, ..) => jn == d
        _ => false
      }
    Bool(b) =>
      match j {
        True => b
        False => !b
        _ => false
      }
    Str(s) =>
      match j {
        String(js) => js == s
        _ => false
      }
    Set(xs) =>
      match j {
        Array(arr) => {
          if xs.length() != arr.length() {
            return false
          }
          for i = 0; i < xs.length(); i = i + 1 {
            if !value_matches_as_string_json(xs[i], arr[i]) {
              return false
            }
          }
          true
        }
        _ => false
      }
    IntervalEmpty =>
      match j {
        Object(m) =>
          m.length() == 1 && m.get("$interval") == Some(Json::string("empty"))
        _ => false
      }
    Interval(lo~, hi~) =>
      match j {
        Object(m) if m.length() == 1 =>
          match m.get("$interval") {
            Some(Object(inner)) if inner.length() == 2 => {
              let lo_ok = match (lo, inner.get("lo")) {
                (None, Some(Null)) => true
                (Some(a), Some(lj)) => int64_matches_json_as_string(a, lj)
                _ => false
              }
              let hi_ok = match (hi, inner.get("hi")) {
                (None, Some(Null)) => true
                (Some(b), Some(hj)) => int64_matches_json_as_string(b, hj)
                _ => false
              }
              lo_ok && hi_ok
            }
            _ => false
          }
        _ => false
      }
    Top =>
      match j {
        Object(m) =>
          m.length() == 1 && m.get("$top") == Some(Json::boolean(true))
        _ => false
      }
    Custom(tag~, payload~) =>
      match j {
        Object(m) if m.length() == 2 =>
          match (m.get("$custom"), m.get("payload")) {
            (Some(tj), Some(String(hex))) =>
              int64_matches_json_as_string(tag.to_int64(), tj) &&
              hex == bytes_to_lower_hex(payload)
            _ => false
          }
        _ => false
      }
  }
}

///|
fn explain_any_as_string_fallback(
  eng : @latticelog.Engine,
  rel : String,
  key_json_str : String,
) -> Json? raise @latticelog.DatalogError {
  let plan = eng.explain_plan()
  let mut target_schema : @latticelog.RelSchema? = None
  for sch in plan.relations {
    if sch.name == rel {
      target_schema = Some(sch)
      break
    }
  }
  guard target_schema is Some(sch) else { return None }
  let mut has_any_or_set = false
  for kc in sch.key_cols {
    match kc.1 {
      Any | Set => {
        has_any_or_set = true
        break
      }
      _ => ()
    }
  }
  if !has_any_or_set {
    return None
  }
  let parsed = @json.parse(key_json_str, preserve_number_repr=true) catch {
    _ => return None
  }
  let klen = sch.key_cols.length()
  let key_json_elems : Array[Json] = match parsed {
    Array(arr) => {
      if arr.length() != klen {
        return None
      }
      arr
    }
    Object(obj) => {
      let arr : Array[Json] = []
      for kc in sch.key_cols {
        match obj.get(kc.0) {
          Some(v) => arr.push(v)
          None => return None
        }
      }
      arr
    }
    _ => return None
  }
  for row in eng.query(rel) {
    if row.length() < klen {
      continue
    }
    let mut matched = true
    for i = 0; i < klen; i = i + 1 {
      if !value_matches_as_string_json(row[i], key_json_elems[i]) {
        matched = false
        break
      }
    }
    if matched {
      let key_vals : Array[@latticelog.Value] = []
      for i = 0; i < klen; i = i + 1 {
        key_vals.push(row[i])
      }
      return eng.explain(rel, key_vals)
    }
  }
  None
}

///|
fn explain_on_engine(
  eng : @latticelog.Engine,
  rel : String,
  key_json_str : String,
) -> String {
  try {
    let m : Map[String, Json] = Map([])
    let dag_opt = match eng.explain_json_str(rel, key_json_str) {
      Some(dag) => Some(dag)
      None => explain_any_as_string_fallback(eng, rel, key_json_str)
    }
    match dag_opt {
      Some(dag) => {
        m["ok"] = Json::boolean(true)
        m["found"] = Json::boolean(true)
        m["dag"] = dag
      }
      None => {
        m["ok"] = Json::boolean(true)
        m["found"] = Json::boolean(false)
        m["dag"] = Json::null()
      }
    }
    Json::object(m).stringify()
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Explains the why-provenance Proof DAG for a derived tuple in the active audit session,
/// given a relation name and a JSON-encoded primary key array or object.
#export_name("audit_explain")
pub fn audit_explain(rel : String, key_json_str : String) -> String {
  match audit_session.val {
    None => make_msg_err("E018", "No active audit session.")
    Some(sess) => explain_on_engine(sess.eng, rel, key_json_str)
  }
}

///|
fn is_threshold_sep(c : UInt16) -> Bool {
  c == ' ' || c == ',' || c == '\t' || c == '\r' || c == '\n'
}

///|
fn parse_thresholds_csv(csv : String) -> Array[Int64] {
  let out : Array[Int64] = []
  let len = csv.length()
  let min_div_10 = -922_337_203_685_477_580L
  let int64_min = min_div_10 * 10L - 8L
  let mut i = 0
  while i < len {
    while i < len && is_threshold_sep(csv.unsafe_get(i)) {
      i += 1
    }
    if i >= len {
      break
    }
    let mut neg = false
    if csv.unsafe_get(i) == '-' {
      neg = true
      i += 1
    } else if csv.unsafe_get(i) == '+' {
      i += 1
    }
    let start = i
    let mut acc = 0L
    let mut valid = true
    while i < len && !is_threshold_sep(csv.unsafe_get(i)) {
      let c = csv.unsafe_get(i)
      if c < '0' || c > '9' {
        valid = false
      } else if valid {
        let d = (c.to_int() - 48).to_int64()
        if acc < min_div_10 || (acc == min_div_10 && d > 8L) {
          valid = false
        } else {
          acc = acc * 10L - d
        }
      }
      i += 1
    }
    if valid && i > start {
      if neg {
        out.push(acc)
      } else if acc != int64_min {
        out.push(-acc)
      }
    }
  }
  out
}

///|
/// Compiles and runs an arbitrary Lattice Datalog program with configurable provenance tracking,
/// bounded narrowing iterations, and CSV widening thresholds, returning stats, plan, and all tables as JSON.
#export_name("playground_run_opts")
pub fn playground_run_opts(
  dsl_src : String,
  enable_prov : Bool,
  narrow_iters : Int32,
  thresholds_csv : String,
) -> String {
  try {
    let thresholds = parse_thresholds_csv(thresholds_csv)
    let eng = @latticelog.Engine::new(
      config=@latticelog.EngineConfig::new(
        widen_delay=2,
        narrow_iterations=narrow_iters,
        widen_thresholds=thresholds,
        enable_provenance=enable_prov,
      ),
    )
    eng.load_program(dsl_src)
    let st = eng.run()
    playground_engine.val = Some(eng)
    let plan = eng.explain_plan()

    let rels_arr : Array[Json] = []
    for sch in plan.relations {
      let cols : Array[Json] = []
      for kc in sch.key_cols {
        cols.push(Json::string(kc.0))
      }
      let is_lat = match sch.lattice {
        Some((vn, _)) => {
          cols.push(Json::string(vn))
          true
        }
        None => false
      }
      let ro : Map[String, Json] = Map([])
      ro["name"] = Json::string(sch.name)
      ro["cols"] = Json::array(cols)
      ro["key_arity"] = Json::number(sch.key_cols.length().to_double())
      ro["is_lat"] = Json::boolean(is_lat)
      ro["rows"] = eng.query_json(sch.name, int_encoding=AsString)
      rels_arr.push(Json::object(ro))
    }

    let out : Map[String, Json] = Map([])
    out["ok"] = Json::boolean(true)
    out["stats"] = stats_to_json(st)
    out["plan"] = ToJson::to_json(plan)
    out["relations"] = Json::array(rels_arr)
    Json::object(out).stringify()
  } catch {
    e => make_err_json(e)
  }
}

///|
/// Compiles and runs a Lattice Datalog program in Playground mode with default narrowing (`4`)
/// and default widening thresholds (`"0,8,64,128"`).
#export_name("playground_run")
pub fn playground_run(dsl_src : String, enable_prov : Bool) -> String {
  playground_run_opts(dsl_src, enable_prov, 4, "0,8,64,128")
}

///|
/// Queries a single relation from the last successful Playground run and returns its rows as JSON
/// (or a formatted diagnostic with suggestions if the relation name is unknown).
#export_name("playground_query_rel")
pub fn playground_query_rel(rel : String) -> String {
  match playground_engine.val {
    None => make_msg_err("E018", "Run a playground program first.")
    Some(eng) =>
      try {
        let rows = eng.query_json(rel, int_encoding=AsString)
        let out : Map[String, Json] = Map([])
        out["ok"] = Json::boolean(true)
        out["rel"] = Json::string(rel)
        out["rows"] = rows
        Json::object(out).stringify()
      } catch {
        e => make_err_json(e)
      }
  }
}

///|
/// Explains the why-provenance Proof DAG for a tuple in the last successful Playground run,
/// given a relation name and a JSON-encoded primary key array or object.
#export_name("playground_explain")
pub fn playground_explain(rel : String, key_json_str : String) -> String {
  match playground_engine.val {
    None => make_msg_err("E018", "Run a playground program first.")
    Some(eng) => explain_on_engine(eng, rel, key_json_str)
  }
}
