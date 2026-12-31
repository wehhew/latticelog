///|
/// Escape-safe, zero-JSON typed cursor over a single queried row.
///
/// Holds an immutable `FixedArray[ValId]` snapshot and its owning `ValTable`,
/// so escaped `RowView` instances stay valid even after `clear_derived()` or `reset()`.
struct RowView {
  vt : ValTable
  vals : FixedArray[ValId]
  col_names : Array[String]
}

///|
/// Number of columns in this row (includes the lattice value column for `lat` relations).
pub fn RowView::len(self : RowView) -> Int32 {
  self.vals.length()
}

///|
/// Resolves a column name to its 0-based column index, or `None` if not found.
pub fn RowView::col_index(self : RowView, name : String) -> Int32? {
  for i = 0; i < self.col_names.length(); i = i + 1 {
    if self.col_names[i] == name {
      return Some(i)
    }
  }
  None
}

///|
/// Returns the column name at 0-based index `col`, or `None` if `col` is out of bounds.
pub fn RowView::col_name(self : RowView, col : Int32) -> String? {
  if col >= 0 && col < self.col_names.length() {
    Some(self.col_names[col])
  } else {
    None
  }
}

///|
/// Returns a fresh copy of all column names in positional order
/// (key columns followed by the lattice value column for `lat` relations).
pub fn RowView::col_names(self : RowView) -> Array[String] {
  self.col_names.copy()
}

///|
fn RowView::vid_at(self : RowView, col : Int32) -> ValId raise DatalogError {
  if col < 0 || col >= self.vals.length() {
    raise DatalogError::make(
      DecodeError,
      "column index \{col} out of bounds (row width \{self.vals.length()})",
    )
  }
  self.vals.unsafe_get(col)
}

///|
/// Decodes column `col` as a range-checked `Int32` (`[-2147483648, 2147483647]`).
pub fn RowView::get_int32(
  self : RowView,
  col : Int32,
) -> Int32 raise DatalogError {
  let vid = self.vid_at(col)
  if vid.is_int() {
    let v = self.vt.int_val_unchecked(vid)
    if v < -2147483648L || v > 2147483647L {
      raise DatalogError::make(
        DecodeError,
        "column \{col} value \{v} out of Int32 range",
      )
    } else {
      v.to_int()
    }
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Int for `get_int32`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Decodes column `col` as an exact `Int64`.
pub fn RowView::get_int64(
  self : RowView,
  col : Int32,
) -> Int64 raise DatalogError {
  let vid = self.vid_at(col)
  if vid.is_int() {
    self.vt.int_val_unchecked(vid)
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Int for `get_int64`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Decodes column `col` as a finite `Double`.
pub fn RowView::get_float(
  self : RowView,
  col : Int32,
) -> Double raise DatalogError {
  let vid = self.vid_at(col)
  if vid.is_float() {
    self.vt.float_val_unchecked(vid)
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Float for `get_float`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Decodes column `col` as a `Bool`.
pub fn RowView::get_bool(
  self : RowView,
  col : Int32,
) -> Bool raise DatalogError {
  let vid = self.vid_at(col)
  if vid == val_true {
    true
  } else if vid == val_false {
    false
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Bool for `get_bool`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Decodes column `col` as a `String`.
pub fn RowView::get_str(
  self : RowView,
  col : Int32,
) -> String raise DatalogError {
  let vid = self.vid_at(col)
  if vid.is_str() {
    self.vt.str_val_unchecked(vid)
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Str for `get_str`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Returns `true` iff column `col` holds `Value::Top` (from a `Flat<T>` lattice).
pub fn RowView::is_top(self : RowView, col : Int32) -> Bool raise DatalogError {
  self.vid_at(col) == val_top
}

///|
/// Decodes column `col` as a canonically sorted `Set` (`Array[Value]`).
///
/// Raises `DecodeError` if `col` is out of bounds or does not hold a `Value::Set`,
/// and `ResourceLimitExceeded` if materializing nested sets exceeds node budgets.
pub fn RowView::get_set(
  self : RowView,
  col : Int32,
) -> Array[Value] raise DatalogError {
  let vid = self.vid_at(col)
  if vid.tag() == TAG_SET {
    match self.vt.materialize_checked(vid) {
      Set(xs) => xs
      _ =>
        raise DatalogError::make(
          DecodeError,
          "column \{col} expected Set for `get_set`, got \{self.vt.format_val(vid)}",
        )
    }
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Set for `get_set`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Decodes column `col` as an `Interval` without boxing into `Value`:
/// - `None` represents `Value::IntervalEmpty`
/// - `Some((lo, hi))` represents `Value::Interval(lo~, hi~)` (`None` means `±infinity`)
///
/// Raises `DecodeError` if `col` is out of bounds or does not hold an interval value.
pub fn RowView::get_interval(
  self : RowView,
  col : Int32,
) -> (Int64?, Int64?)? raise DatalogError {
  let vid = self.vid_at(col)
  if vid == val_interval_empty {
    None
  } else if vid.tag() == TAG_INTERVAL {
    let lo : Int64? = if self.vt.iv_lo_is_neg_inf(vid) {
      None
    } else {
      Some(self.vt.iv_lo_unchecked(vid))
    }
    let hi : Int64? = if self.vt.iv_hi_is_pos_inf(vid) {
      None
    } else {
      Some(self.vt.iv_hi_unchecked(vid))
    }
    Some((lo, hi))
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Interval for `get_interval`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Decodes column `col` as a `Value::Custom(tag~, payload~)` pair `(tag, payload)`
/// without boxing into `Value`.
///
/// Raises `DecodeError` if `col` is out of bounds or does not hold a custom value.
pub fn RowView::get_custom(
  self : RowView,
  col : Int32,
) -> (Int32, Bytes) raise DatalogError {
  let vid = self.vid_at(col)
  if vid.tag() == TAG_EXT {
    let e = self.vt.exts[vid.payload()]
    (e.tag, e.payload)
  } else {
    raise DatalogError::make(
      DecodeError,
      "column \{col} expected Custom for `get_custom`, got \{self.vt.format_val(vid)}",
    )
  }
}

///|
/// Materializes column `col` as a public `Value`.
pub fn RowView::get_value(
  self : RowView,
  col : Int32,
) -> Value raise DatalogError {
  self.vt.materialize_checked(self.vid_at(col))
}

///|
/// Materializes the entire row as a newly allocated `Array[Value]`.
///
/// Columns appear in positional declaration order (key columns followed by the
/// lattice value column for `lat` relations), and any `Value::Set` column is
/// materialized in canonical deterministic order. Because this allocates a fresh
/// `Array[Value]` (and nested set arrays) on every call without raising on
/// materialization budgets, prefer typed getters (`get_int32`, `get_int64`,
/// `get_str`, `get_interval`, `get_custom`) on hot paths or `get_value` /
/// `get_set` when budget-checked decoding of untrusted nested sets is required.
pub fn RowView::to_values(self : RowView) -> Array[Value] {
  let n = self.vals.length()
  let out : Array[Value] = Array(capacity=n)
  for i = 0; i < n; i = i + 1 {
    out.push(self.vt.materialize(self.vals.unsafe_get(i)))
  }
  out
}

///|
/// Trait implemented by user structs for zero-JSON typed querying via `Engine::query_typed_rows`.
pub(open) trait FromRow {
  fn from_row(RowView) -> Self raise DatalogError
}
