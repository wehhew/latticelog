///|
/// Zero-import universal linear WebAssembly ABI (`--target wasm`) for `wehhew/latticelog`.
///
/// Memory pinning protocol (Perceus RC-safe):
/// - `ll_alloc(len)` allocates a `FixedArray[Byte]`, pins it in `pinned_in` keyed
///   by its linear data pointer (offset 0 in MoonBit's `--target wasm` heap layout),
///   and returns that pointer.
/// - `ll_exec(op, handle, ptr, len)` validates `(ptr, len)` against `pinned_in`,
///   dispatches one of the 23 bridge operations, encodes the UTF-8 response into a
///   pinned `Bytes` buffer stored in `pinned_out`, and returns packed
///   `(out_ptr << 32) | out_len` as an unsigned 64-bit integer (`Int64`).
/// - `ll_free(ptr, len)` unpins `ptr` from `pinned_in` / `pinned_out`, allowing
///   Perceus RC to immediately reclaim the buffer with 0 B steady-state growth.
///
/// Input binary framing (`ptr..ptr+len`):
/// - `str`  : `[u32le byte_len][utf8_bytes]`
/// - `bool` : `[u8 0 | 1]`
/// - `i32`  : `[i32le 4 bytes]`
/// - 0-argument ops accept `(ptr = 0, len = 0)` with zero allocation.

///|
const ABI_VERSION : Int = 1

///|
/// Upper bound on a single host I/O buffer allocation (64 MiB) to fail closed
/// instead of trapping on absurd host allocation requests.
const MAX_IO_BYTES : Int = 67_108_864

///|
const OP_VERSION : Int = 0

///|
const OP_VALIDATE_PROGRAM : Int = 1

///|
const OP_VALIDATE_PROGRAM_WITH : Int = 2

///|
const OP_ENGINE_NEW : Int = 3

///|
const OP_ENGINE_DISPOSE : Int = 4

///|
const OP_ENGINE_LOAD_PROGRAM : Int = 5

///|
const OP_ENGINE_ADD_FACT : Int = 6

///|
const OP_ENGINE_ADD_FACTS : Int = 7

///|
const OP_ENGINE_LOAD_JSON_ROWS : Int = 8

///|
const OP_ENGINE_LOAD_JSON_SHRED : Int = 9

///|
const OP_ENGINE_LOAD_JSON_DOC : Int = 10

///|
const OP_ENGINE_RETRACT : Int = 11

///|
const OP_ENGINE_RETRACT_KEY : Int = 12

///|
const OP_ENGINE_RUN : Int = 13

///|
const OP_ENGINE_QUERY : Int = 14

///|
const OP_ENGINE_EXPLAIN : Int = 15

///|
const OP_ENGINE_FORK : Int = 16

///|
const OP_ENGINE_CLEAR_DERIVED : Int = 17

///|
const OP_ENGINE_RESET : Int = 18

///|
const OP_ENGINE_STATS : Int = 19

///|
const OP_ENGINE_EXPLAIN_PLAN : Int = 20

///|
const OP_ENGINE_IS_ABORTED : Int = 21

///|
const OP_VALIDATE_PROGRAM_DIAGNOSTICS : Int = 22

///|
#borrow(b)
extern "wasm" fn arr_data_ptr(b : FixedArray[Byte]) -> Int =
  #|(func (param $arr i32) (result i32)
  #|  (local.get $arr))

///|
#borrow(b)
extern "wasm" fn bytes_data_ptr(b : Bytes) -> Int =
  #|(func (param $b i32) (result i32)
  #|  (local.get $b))

///|
let pinned_in : Map[Int, FixedArray[Byte]] = Map([])

///|
let pinned_out : Map[Int, Bytes] = Map([])

///|
let empty_in_buf : FixedArray[Byte] = FixedArray::make(0, b'\x00')

///|
/// Returns the universal linear Wasm ABI version (`1`).
#export_name("ll_abi_version")
pub fn ll_abi_version() -> Int {
  ABI_VERSION
}

///|
/// Allocates and pins a `len`-byte linear memory buffer for host-to-guest input.
/// Returns `0` when `len <= 0` or `len > MAX_IO_BYTES`.
#export_name("ll_alloc")
pub fn ll_alloc(len : Int) -> Int {
  if len <= 0 || len > MAX_IO_BYTES {
    return 0
  }
  let buf = FixedArray::make(len, b'\x00')
  let ptr = arr_data_ptr(buf)
  pinned_in[ptr] = buf
  ptr
}

///|
/// Releases a previously pinned input (`ll_alloc`) or output (`ll_exec`) buffer.
/// Safe no-op for `ptr == 0` or already-freed pointers; `_len` is accepted for
/// standard C/Wasm allocator signature compatibility.
#export_name("ll_free")
pub fn ll_free(ptr : Int, _len : Int) -> Unit {
  if ptr == 0 {
    return
  }
  pinned_in.remove(ptr)
  pinned_out.remove(ptr)
}

///|
/// Encodes a MoonBit UTF-16 `String` into strictly valid UTF-8 `Bytes`
/// (replacing unpaired UTF-16 surrogates with `U+FFFD`).
fn encode_utf8_bytes(s : String) -> Bytes {
  let n = s.length()
  if n == 0 {
    return b""
  }
  // Pass 1: compute exact UTF-8 byte length (fast ASCII detection: byte_len == n).
  let mut byte_len = 0
  let mut i = 0
  while i < n {
    let cu = s.unsafe_get(i).to_int()
    if cu < 0x80 {
      byte_len = byte_len + 1
      i = i + 1
    } else if cu < 0x800 {
      byte_len = byte_len + 2
      i = i + 1
    } else if cu >= 0xD800 && cu <= 0xDBFF {
      if i + 1 < n {
        let lo = s.unsafe_get(i + 1).to_int()
        if lo >= 0xDC00 && lo <= 0xDFFF {
          byte_len = byte_len + 4
          i = i + 2
          continue
        }
      }
      byte_len = byte_len + 3 // U+FFFD
      i = i + 1
    } else {
      // BMP >= 0x800 or lone low surrogate (encoded as U+FFFD, 3 bytes)
      byte_len = byte_len + 3
      i = i + 1
    }
  }
  let out = FixedArray::make(byte_len, b'\x00')
  if byte_len == n {
    // Pure ASCII fast path
    for j = 0; j < n; j = j + 1 {
      out.unsafe_set(j, s.unsafe_get(j).to_byte())
    }
    return out.unsafe_reinterpret_as_bytes()
  }
  let mut w = 0
  i = 0
  while i < n {
    let cu = s.unsafe_get(i).to_int()
    if cu < 0x80 {
      out.unsafe_set(w, cu.to_byte())
      w = w + 1
      i = i + 1
    } else if cu < 0x800 {
      out.unsafe_set(w, (0xC0 | (cu >> 6)).to_byte())
      out.unsafe_set(w + 1, (0x80 | (cu & 0x3F)).to_byte())
      w = w + 2
      i = i + 1
    } else if cu >= 0xD800 && cu <= 0xDBFF {
      if i + 1 < n {
        let lo = s.unsafe_get(i + 1).to_int()
        if lo >= 0xDC00 && lo <= 0xDFFF {
          let cp = 0x10000 + (((cu - 0xD800) << 10) | (lo - 0xDC00))
          out.unsafe_set(w, (0xF0 | (cp >> 18)).to_byte())
          out.unsafe_set(w + 1, (0x80 | ((cp >> 12) & 0x3F)).to_byte())
          out.unsafe_set(w + 2, (0x80 | ((cp >> 6) & 0x3F)).to_byte())
          out.unsafe_set(w + 3, (0x80 | (cp & 0x3F)).to_byte())
          w = w + 4
          i = i + 2
          continue
        }
      }
      // Unpaired high surrogate -> U+FFFD (EF BF BD)
      out.unsafe_set(w, b'\xEF')
      out.unsafe_set(w + 1, b'\xBF')
      out.unsafe_set(w + 2, b'\xBD')
      w = w + 3
      i = i + 1
    } else if cu >= 0xDC00 && cu <= 0xDFFF {
      // Unpaired low surrogate -> U+FFFD (EF BF BD)
      out.unsafe_set(w, b'\xEF')
      out.unsafe_set(w + 1, b'\xBF')
      out.unsafe_set(w + 2, b'\xBD')
      w = w + 3
      i = i + 1
    } else {
      out.unsafe_set(w, (0xE0 | (cu >> 12)).to_byte())
      out.unsafe_set(w + 1, (0x80 | ((cu >> 6) & 0x3F)).to_byte())
      out.unsafe_set(w + 2, (0x80 | (cu & 0x3F)).to_byte())
      w = w + 3
      i = i + 1
    }
  }
  out.unsafe_reinterpret_as_bytes()
}

///|
/// Decodes UTF-8 bytes from `buf[start .. start + len)` into a MoonBit UTF-16LE
/// `String` directly via a single pre-sized byte buffer (`UTF-16 bytes <= 2 * len`),
/// replacing each ill-formed maximal subpart with a single `U+FFFD` per WHATWG rules.
fn decode_utf8_slice(
  buf : FixedArray[Byte],
  start : Int,
  len : Int,
) -> String {
  if len <= 0 {
    return ""
  }
  let out_cap = len * 2
  let out = FixedArray::make(out_cap, b'\x00')
  let end = start + len
  let mut i = start
  let mut w = 0
  while i < end {
    let b0 = buf.unsafe_get(i).to_int()
    if b0 < 0x80 {
      // High byte of UTF-16LE code unit is already 0x00 from FixedArray::make.
      out.unsafe_set(w, b0.to_byte())
      w = w + 2
      i = i + 1
    } else if b0 >= 0xC2 && b0 <= 0xDF {
      if i + 1 < end {
        let b1 = buf.unsafe_get(i + 1).to_int()
        if (b1 & 0xC0) == 0x80 {
          let cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F)
          out.unsafe_set(w, (cp & 0xFF).to_byte())
          out.unsafe_set(w + 1, (cp >> 8).to_byte())
          w = w + 2
          i = i + 2
          continue
        }
      }
      out.unsafe_set(w, b'\xFD')
      out.unsafe_set(w + 1, b'\xFF')
      w = w + 2
      i = i + 1
    } else if b0 >= 0xE0 && b0 <= 0xEF {
      if i + 1 < end {
        let b1 = buf.unsafe_get(i + 1).to_int()
        let valid_b1 = if b0 == 0xE0 {
          b1 >= 0xA0 && b1 <= 0xBF
        } else if b0 == 0xED {
          b1 >= 0x80 && b1 <= 0x9F
        } else {
          (b1 & 0xC0) == 0x80
        }
        if valid_b1 {
          if i + 2 < end {
            let b2 = buf.unsafe_get(i + 2).to_int()
            if (b2 & 0xC0) == 0x80 {
              let cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
              out.unsafe_set(w, (cp & 0xFF).to_byte())
              out.unsafe_set(w + 1, (cp >> 8).to_byte())
              w = w + 2
              i = i + 3
              continue
            }
          }
          // Maximal valid 2-byte prefix of an incomplete/broken 3-byte sequence
          out.unsafe_set(w, b'\xFD')
          out.unsafe_set(w + 1, b'\xFF')
          w = w + 2
          i = i + 2
          continue
        }
      }
      out.unsafe_set(w, b'\xFD')
      out.unsafe_set(w + 1, b'\xFF')
      w = w + 2
      i = i + 1
    } else if b0 >= 0xF0 && b0 <= 0xF4 {
      if i + 1 < end {
        let b1 = buf.unsafe_get(i + 1).to_int()
        let valid_b1 = if b0 == 0xF0 {
          b1 >= 0x90 && b1 <= 0xBF
        } else if b0 == 0xF4 {
          b1 >= 0x80 && b1 <= 0x8F
        } else {
          (b1 & 0xC0) == 0x80
        }
        if valid_b1 {
          if i + 2 < end {
            let b2 = buf.unsafe_get(i + 2).to_int()
            if (b2 & 0xC0) == 0x80 {
              if i + 3 < end {
                let b3 = buf.unsafe_get(i + 3).to_int()
                if (b3 & 0xC0) == 0x80 {
                  let cp = ((b0 & 0x07) << 18) |
                    ((b1 & 0x3F) << 12) |
                    ((b2 & 0x3F) << 6) |
                    (b3 & 0x3F)
                  let adj = cp - 0x10000
                  let hi = 0xD800 + (adj >> 10)
                  let lo = 0xDC00 + (adj & 0x3FF)
                  out.unsafe_set(w, (hi & 0xFF).to_byte())
                  out.unsafe_set(w + 1, (hi >> 8).to_byte())
                  out.unsafe_set(w + 2, (lo & 0xFF).to_byte())
                  out.unsafe_set(w + 3, (lo >> 8).to_byte())
                  w = w + 4
                  i = i + 4
                  continue
                }
              }
              // Maximal valid 3-byte prefix of an incomplete/broken 4-byte sequence
              out.unsafe_set(w, b'\xFD')
              out.unsafe_set(w + 1, b'\xFF')
              w = w + 2
              i = i + 3
              continue
            }
          }
          // Maximal valid 2-byte prefix of an incomplete/broken 4-byte sequence
          out.unsafe_set(w, b'\xFD')
          out.unsafe_set(w + 1, b'\xFF')
          w = w + 2
          i = i + 2
          continue
        }
      }
      out.unsafe_set(w, b'\xFD')
      out.unsafe_set(w + 1, b'\xFF')
      w = w + 2
      i = i + 1
    } else {
      out.unsafe_set(w, b'\xFD')
      out.unsafe_set(w + 1, b'\xFF')
      w = w + 2
      i = i + 1
    }
  }
  out.unsafe_reinterpret_as_bytes().to_unchecked_string(offset=0, len=w)
}

///|
priv struct FrameReader {
  buf : FixedArray[Byte]
  mut pos : Int
  end : Int
}

///|
fn FrameReader::read_i32(
  self : FrameReader,
) -> Int raise @latticelog.DatalogError {
  if self.pos + 4 > self.end {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "linear Wasm input frame truncated while reading Int32",
    )
  }
  let p = self.pos
  let v = self.buf[p].to_int() |
    (self.buf[p + 1].to_int() << 8) |
    (self.buf[p + 2].to_int() << 16) |
    (self.buf[p + 3].to_int() << 24)
  self.pos = p + 4
  v
}

///|
fn FrameReader::read_str(
  self : FrameReader,
) -> String raise @latticelog.DatalogError {
  let byte_len = self.read_i32()
  if byte_len < 0 || byte_len > self.end - self.pos {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "linear Wasm input frame has invalid string length",
    )
  }
  let s = decode_utf8_slice(self.buf, self.pos, byte_len)
  self.pos = self.pos + byte_len
  s
}

///|
fn FrameReader::read_bool(
  self : FrameReader,
) -> Bool raise @latticelog.DatalogError {
  if self.pos + 1 > self.end {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "linear Wasm input frame truncated while reading Bool",
    )
  }
  let b = self.buf[self.pos].to_int()
  self.pos = self.pos + 1
  if b == 0 {
    false
  } else if b == 1 {
    true
  } else {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "linear Wasm input frame boolean byte must be 0 or 1",
    )
  }
}

///|
fn FrameReader::expect_eof(
  self : FrameReader,
) -> Unit raise @latticelog.DatalogError {
  if self.pos != self.end {
    raise @latticelog.DatalogError::make(
      DecodeError,
      "linear Wasm input frame has unexpected trailing bytes",
    )
  }
}

///|
fn pin_and_pack_response(resp : String) -> Int64 {
  let out = encode_utf8_bytes(resp)
  let out_len = out.length()
  if out_len == 0 {
    return 0L
  }
  let out_ptr = bytes_data_ptr(out)
  pinned_out[out_ptr] = out
  let hi = (out_ptr.reinterpret_as_uint().to_uint64() << 32).reinterpret_as_int64()
  let lo = out_len.reinterpret_as_uint().to_uint64().reinterpret_as_int64()
  hi | lo
}

///|
fn make_abi_err_json(msg : String) -> String {
  make_err_json(@latticelog.DatalogError::make(DecodeError, msg))
}

///|
fn dispatch_op(
  op : Int,
  handle : Int,
  reader : FrameReader,
) -> String raise @latticelog.DatalogError {
  match op {
    OP_VERSION => {
      reader.expect_eof()
      op_version()
    }
    OP_VALIDATE_PROGRAM => {
      let src = reader.read_str()
      reader.expect_eof()
      op_validate_program(src)
    }
    OP_VALIDATE_PROGRAM_WITH => {
      let src = reader.read_str()
      let options_json = reader.read_str()
      reader.expect_eof()
      op_validate_program_with(src, options_json)
    }
    OP_ENGINE_NEW => {
      let config_json = reader.read_str()
      reader.expect_eof()
      op_engine_new(config_json)
    }
    OP_ENGINE_DISPOSE => {
      reader.expect_eof()
      op_engine_dispose(handle)
      ok_json([])
    }
    OP_ENGINE_LOAD_PROGRAM => {
      let src = reader.read_str()
      reader.expect_eof()
      op_engine_load_program(handle, src)
    }
    OP_ENGINE_ADD_FACT => {
      let rel = reader.read_str()
      let tuple_json = reader.read_str()
      reader.expect_eof()
      op_engine_add_fact(handle, rel, tuple_json)
    }
    OP_ENGINE_ADD_FACTS => {
      let rel = reader.read_str()
      let tuples_json = reader.read_str()
      reader.expect_eof()
      op_engine_add_facts(handle, rel, tuples_json)
    }
    OP_ENGINE_LOAD_JSON_ROWS => {
      let rel = reader.read_str()
      let rows_json = reader.read_str()
      let strict_keys = reader.read_bool()
      reader.expect_eof()
      op_engine_load_json_rows(handle, rel, rows_json, strict_keys)
    }
    OP_ENGINE_LOAD_JSON_SHRED => {
      let data_json = reader.read_str()
      let spec_json = reader.read_str()
      reader.expect_eof()
      op_engine_load_json_shred(handle, data_json, spec_json)
    }
    OP_ENGINE_LOAD_JSON_DOC => {
      let data_json = reader.read_str()
      let prefix = reader.read_str()
      let max_depth = reader.read_i32()
      reader.expect_eof()
      op_engine_load_json_doc(handle, data_json, prefix, max_depth)
    }
    OP_ENGINE_RETRACT => {
      let rel = reader.read_str()
      let tuple_json = reader.read_str()
      reader.expect_eof()
      op_engine_retract(handle, rel, tuple_json)
    }
    OP_ENGINE_RETRACT_KEY => {
      let rel = reader.read_str()
      let key_json = reader.read_str()
      let strict_keys = reader.read_bool()
      reader.expect_eof()
      op_engine_retract_key(handle, rel, key_json, strict_keys)
    }
    OP_ENGINE_RUN => {
      reader.expect_eof()
      op_engine_run(handle)
    }
    OP_ENGINE_QUERY => {
      let rel = reader.read_str()
      let int_encoding = reader.read_str()
      let col_encodings_json = reader.read_str()
      reader.expect_eof()
      op_engine_query(handle, rel, int_encoding, col_encodings_json)
    }
    OP_ENGINE_EXPLAIN => {
      let rel = reader.read_str()
      let key_json = reader.read_str()
      let strict_keys = reader.read_bool()
      reader.expect_eof()
      op_engine_explain(handle, rel, key_json, strict_keys)
    }
    OP_ENGINE_FORK => {
      reader.expect_eof()
      op_engine_fork(handle)
    }
    OP_ENGINE_CLEAR_DERIVED => {
      reader.expect_eof()
      op_engine_clear_derived(handle)
    }
    OP_ENGINE_RESET => {
      reader.expect_eof()
      op_engine_reset(handle)
    }
    OP_ENGINE_STATS => {
      reader.expect_eof()
      op_engine_stats(handle)
    }
    OP_ENGINE_EXPLAIN_PLAN => {
      reader.expect_eof()
      op_engine_explain_plan(handle)
    }
    OP_ENGINE_IS_ABORTED => {
      reader.expect_eof()
      op_engine_is_aborted(handle)
    }
    OP_VALIDATE_PROGRAM_DIAGNOSTICS => {
      let src = reader.read_str()
      let options_json = reader.read_str()
      reader.expect_eof()
      op_validate_program_diagnostics(src, options_json)
    }
    _ =>
      raise @latticelog.DatalogError::make(
        DecodeError,
        "unknown linear Wasm ABI operation code `\{op}`",
      )
  }
}

///|
/// Dispatches one of the 23 universal linear Wasm bridge operations.
///
/// Reads `len` bytes from the pinned input buffer at `ptr` (or accepts
/// `ptr == 0 && len == 0` for 0-argument operations), executes the operation,
/// pins the UTF-8 response buffer, and returns `(out_ptr << 32) | out_len`.
/// The caller must release the returned `out_ptr` with `ll_free(out_ptr, out_len)`.
#export_name("ll_exec")
pub fn ll_exec(op : Int, handle : Int, ptr : Int, len : Int) -> Int64 {
  if len < 0 {
    return pin_and_pack_response(
      make_abi_err_json("linear Wasm input length must be non-negative"),
    )
  }
  let buf : FixedArray[Byte] = if len == 0 {
    if ptr != 0 && pinned_in.get(ptr) is None {
      return pin_and_pack_response(
        make_abi_err_json("unpinned non-zero pointer passed to ll_exec"),
      )
    }
    empty_in_buf
  } else {
    match pinned_in.get(ptr) {
      Some(b) =>
        if len > b.length() {
          return pin_and_pack_response(
            make_abi_err_json(
              "linear Wasm input length exceeds allocated buffer size",
            ),
          )
        } else {
          b
        }
      None =>
        return pin_and_pack_response(
          make_abi_err_json(
            "invalid or unpinned linear Wasm input pointer passed to ll_exec",
          ),
        )
    }
  }
  let reader : FrameReader = { buf, pos: 0, end: len }
  let resp = dispatch_op(op, handle, reader) catch { e => make_err_json(e) }
  pin_and_pack_response(resp)
}
