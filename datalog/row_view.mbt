///|
/// Escape-safe, zero-JSON typed cursor over a single queried row.
///
/// Holds an immutable `FixedArray[ValId]` snapshot and its owning `ValTable`,
/// so escaped `RowView` instances stay valid even after `clear_derived()` or `reset()`.
pub struct RowView {
  priv vt : ValTable
  priv vals : FixedArray[ValId]
  priv col_names : Array[String]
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
  match self.vt.as_int(vid) {
    Some(v) =>
      if v < -2147483648L || v > 2147483647L {
        raise DatalogError::make(
          DecodeError,
          "column \{col} value \{v} out of Int32 range",
        )
      } else {
        v.to_int()
      }
    None =>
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
  match self.vt.as_int(vid) {
    Some(v) => v
    None =>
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
  match self.vt.as_float(vid) {
    Some(d) => d
    None =>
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
  match ValTable::as_bool(vid) {
    Some(b) => b
    None =>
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
  match self.vt.as_str(vid) {
    Some(s) => s
    None =>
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
/// Materializes column `col` as a public `Value`.
pub fn RowView::get_value(
  self : RowView,
  col : Int32,
) -> Value raise DatalogError {
  self.vt.materialize_checked(self.vid_at(col))
}

///|
/// Materializes the entire row as an `Array[Value]`.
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
