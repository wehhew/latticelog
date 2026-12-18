# LatticeLog VS Code Syntax Highlighting

Zero-dependency static TextMate grammar for [`wehhew/latticelog`](https://github.com/wehhew/latticelog) Lattice Datalog files (`.llog`, `.latticelog`, `.dl`).

## Coverage

- Declarations & clauses: `rel`, `lat`, `;` lattice value separator, `:-`, `not`, `let`, `agg ... over`, `in`, `not in`, `set[...]`
- All 7 column types (`Int`, `Float`, `Bool`, `Str`, `Set`, `Interval`, `Any`) and 10 lattice families (`Min<Int>`, `Max<Int>`, `Min<Float>`, `Max<Float>`, `BoolOr`, `BoolAnd`, `SetUnion`, `Flat<T>`, `Interval`, custom lattices)
- All 6 aggregation operators (`count`, `count_distinct`, `sum`, `min`, `max`, `collect_set`)
- All 51 built-in functions (interval, set, flat, numeric, string, conversion)
- Literals & comments: `true`, `false`, `Top`, `IntervalEmpty`, `-9223372036854775808`, ints/floats, `"..."` escapes (`\uXXXX`), `//`, and `/* ... */`

## Local Installation (Sideload)

Copy or symlink `editors/vscode/` into your VS Code extensions folder and reload VS Code:

- **Linux / macOS**: `~/.vscode/extensions/wehhew.latticelog-vscode-0.2.0`
- **Windows (PowerShell)**: `%USERPROFILE%\.vscode\extensions\wehhew.latticelog-vscode-0.2.0`
