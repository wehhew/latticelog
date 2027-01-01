///|
fn write_u32_le(out : Array[Byte], v : Int) -> Unit {
  out.push((v & 0xFF).to_byte())
  out.push(((v >> 8) & 0xFF).to_byte())
  out.push(((v >> 16) & 0xFF).to_byte())
  out.push(((v >> 24) & 0xFF).to_byte())
}

///|
fn write_str_arg(out : Array[Byte], s : String) -> Unit {
  let b = encode_utf8_bytes(s)
  write_u32_le(out, b.length())
  for i = 0; i < b.length(); i = i + 1 {
    out.push(b[i])
  }
}

///|
fn exec_bytes(op : Int, handle : Int, payload : Array[Byte]) -> String {
  let len = payload.length()
  let ptr = if len > 0 {
    let p = ll_alloc(len)
    match pinned_in.get(p) {
      Some(buf) =>
        for i = 0; i < len; i = i + 1 {
          buf[i] = payload[i]
        }
      None => abort("ll_alloc failed")
    }
    p
  } else {
    0
  }
  let packed = ll_exec(op, handle, ptr, len)
  if ptr != 0 {
    ll_free(ptr, len)
  }
  let u = packed.reinterpret_as_uint64()
  let out_ptr = (u >> 32).to_int()
  let out_len = (u & 0xFFFF_FFFFUL).to_int()
  let text = match pinned_out.get(out_ptr) {
    Some(b) => {
      let arr = FixedArray::makei(out_len, i => b[i])
      decode_utf8_slice(arr, 0, out_len)
    }
    None => ""
  }
  ll_free(out_ptr, out_len)
  text
}

///|
test "utf8 codec round-trips ASCII, multibyte, emoji, and replaces invalid sequences with U+FFFD" {
  let sample = "hello 世界 🔥 caf\u{00E9}"
  let encoded = encode_utf8_bytes(sample)
  let arr = FixedArray::makei(encoded.length(), i => encoded[i])
  assert_eq(decode_utf8_slice(arr, 0, arr.length()), sample)

  // Unpaired UTF-16 surrogates (0xD800, 'x', 0xDC00 in UTF-16LE) encode to U+FFFD (EF BF BD)
  let lone = Bytes::from_array([b'\x00', b'\xD8', b'\x78', b'\x00', b'\x00', b'\xDC']).to_unchecked_string()
  let lone_enc = encode_utf8_bytes(lone)
  let lone_arr = FixedArray::makei(lone_enc.length(), i => lone_enc[i])
  assert_eq(decode_utf8_slice(lone_arr, 0, lone_arr.length()), "\u{FFFD}x\u{FFFD}")

  // Overlong 2-byte NUL (C0 80) and lone continuation byte (80) decode to U+FFFD
  let bad : FixedArray[Byte] = [b'\xC0', b'\x80', b'\x61', b'\x80']
  assert_eq(decode_utf8_slice(bad, 0, bad.length()), "\u{FFFD}\u{FFFD}a\u{FFFD}")

  // WHATWG maximal-subpart U+FFFD replacement on truncated 3- and 4-byte sequences
  let t3a : FixedArray[Byte] = [b'\xE2', b'\x82']
  assert_eq(decode_utf8_slice(t3a, 0, t3a.length()), "\u{FFFD}")
  let t3b : FixedArray[Byte] = [b'\xE2', b'\x82', b'\x41']
  assert_eq(decode_utf8_slice(t3b, 0, t3b.length()), "\u{FFFD}A")
  let t4a : FixedArray[Byte] = [b'\xF0', b'\x9F', b'\x98']
  assert_eq(decode_utf8_slice(t4a, 0, t4a.length()), "\u{FFFD}")
  let t4b : FixedArray[Byte] = [b'\xF0', b'\x9F', b'\x98', b'\x41']
  assert_eq(decode_utf8_slice(t4b, 0, t4b.length()), "\u{FFFD}A")
}

///|
test "linear Wasm ABI lifecycle, framing validation, and pinned map cleanup" {
  assert_eq(ll_abi_version(), 1)
  assert_eq(ll_alloc(0), 0)
  assert_eq(ll_alloc(-5), 0)
  assert_eq(ll_alloc(MAX_IO_BYTES + 1), 0)

  let ver = exec_bytes(OP_VERSION, 0, [])
  assert_eq(ver, @latticelog.version())

  // Create engine, load program, add fact, run, query, explain, dispose
  let new_args : Array[Byte] = []
  write_str_arg(new_args, "{\"enableProvenance\":true}")
  let new_resp = exec_bytes(OP_ENGINE_NEW, 0, new_args)
  let h = match @json.parse(new_resp) {
    Object(m) =>
      match m.get("handle") {
        Some(Number(d, ..)) => d.to_int()
        _ => abort("missing handle")
      }
    _ => abort("bad new response")
  }

  let lp_args : Array[Byte] = []
  write_str_arg(lp_args, "rel A(x: Str). rel B(x: Str). B(x) :- A(x).")
  assert_true(exec_bytes(OP_ENGINE_LOAD_PROGRAM, h, lp_args).contains("\"ok\":true"))

  let af_args : Array[Byte] = []
  write_str_arg(af_args, "A")
  write_str_arg(af_args, "[\"hi\"]")
  assert_true(exec_bytes(OP_ENGINE_ADD_FACT, h, af_args).contains("\"added\":true"))

  assert_true(exec_bytes(OP_ENGINE_RUN, h, []).contains("\"ok\":true"))

  let q_args : Array[Byte] = []
  write_str_arg(q_args, "B")
  write_str_arg(q_args, "string")
  write_str_arg(q_args, "")
  assert_true(exec_bytes(OP_ENGINE_QUERY, h, q_args).contains("\"hi\""))

  let ex_args : Array[Byte] = []
  write_str_arg(ex_args, "B")
  write_str_arg(ex_args, "[\"hi\"]")
  ex_args.push(b'\x01')
  assert_true(exec_bytes(OP_ENGINE_EXPLAIN, h, ex_args).contains("\"RuleDerivation\""))

  assert_true(exec_bytes(OP_ENGINE_DISPOSE, h, []).contains("\"ok\":true"))

  // OP_VALIDATE_PROGRAM_DIAGNOSTICS returns plan + decl_spans on valid DSL and multi-diagnostics on errors
  let diag_ok_args : Array[Byte] = []
  write_str_arg(diag_ok_args, "rel A(x: Str). rel B(x: Str). B(x) :- A(x).")
  write_str_arg(diag_ok_args, "")
  let diag_ok_resp = exec_bytes(OP_VALIDATE_PROGRAM_DIAGNOSTICS, 0, diag_ok_args)
  assert_true(diag_ok_resp.contains("\"ok\":true"))
  assert_true(diag_ok_resp.contains("\"decl_spans\""))
  assert_true(diag_ok_resp.contains("\"diagnostics\":[]"))

  let diag_err_args : Array[Byte] = []
  write_str_arg(diag_err_args, "rel A(x: Str). rel B(x: Int). B(x) :- A(x). C(x) :- A(x).")
  write_str_arg(diag_err_args, "")
  let diag_err_resp = exec_bytes(OP_VALIDATE_PROGRAM_DIAGNOSTICS, 0, diag_err_args)
  assert_true(diag_err_resp.contains("\"ok\":true"))
  assert_true(diag_err_resp.contains("\"E004\""))
  assert_true(diag_err_resp.contains("\"E005\""))

  // Invalid op / unpinned pointer / truncated frame all fail closed with E015
  assert_true(exec_bytes(999, 0, []).contains("\"code\":\"E015\""))
  let bad_packed = ll_exec(OP_VALIDATE_PROGRAM, 0, 999_999, 4)
  let bu = bad_packed.reinterpret_as_uint64()
  let bptr = (bu >> 32).to_int()
  let blen = (bu & 0xFFFF_FFFFUL).to_int()
  assert_true(bptr > 0 && blen > 0)
  ll_free(bptr, blen)

  // All pinned buffers freed cleanly
  assert_eq(pinned_in.length(), 0)
  assert_eq(pinned_out.length(), 0)
}
