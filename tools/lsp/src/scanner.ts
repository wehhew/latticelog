/**
 * Comment-aware and string-aware LatticeLog scanner for LSP.
 *
 * Strips `// ...` line comments, `/* ... *\/` block comments, and double-quoted
 * string literals (`"..."` with `\"` / `\\` escapes) cleanly so declaration
 * lookup, word-under-cursor extraction, and token-safe quick-fix spans NEVER
 * match inside comments or strings.
 */

export type ScanTokenKind = "ident" | "number" | "string" | "punct" | "annotation";

export interface ScanToken {
  readonly kind: ScanTokenKind;
  readonly text: string;
  readonly offset: number;
  readonly length: number;
}

export interface ScannedDecl {
  readonly name: string;
  readonly isLattice: boolean;
  readonly declOffset: number;
  readonly declLength: number;
  readonly nameOffset: number;
  readonly nameLength: number;
}

function isIdentStart(ch: number): boolean {
  return (
    (ch >= 0x41 && ch <= 0x5a) || // A-Z
    (ch >= 0x61 && ch <= 0x7a) || // a-z
    ch === 0x5f // _
  );
}

function isIdentCont(ch: number): boolean {
  return isIdentStart(ch) || (ch >= 0x30 && ch <= 0x39);
}

function isDigit(ch: number): boolean {
  return ch >= 0x30 && ch <= 0x39;
}

/** Tokenizes `src` skipping whitespace, `//` line comments, and `/* ... *\/` block comments. */
export function scanTokens(src: string): ScanToken[] {
  const tokens: ScanToken[] = [];
  const n = src.length;
  let i = 0;

  while (i < n) {
    const ch = src.charCodeAt(i);
    // Whitespace
    if (ch === 0x20 || ch === 0x09 || ch === 0x0a || ch === 0x0d) {
      i += 1;
      continue;
    }
    // Line comment `// ...` (stops on \n or \r)
    if (ch === 0x2f /* / */ && i + 1 < n && src.charCodeAt(i + 1) === 0x2f) {
      i += 2;
      while (i < n && src.charCodeAt(i) !== 0x0a && src.charCodeAt(i) !== 0x0d) {
        i += 1;
      }
      continue;
    }
    // Block comment `/* ... */`
    if (ch === 0x2f /* / */ && i + 1 < n && src.charCodeAt(i + 1) === 0x2a /* * */) {
      i += 2;
      while (i < n) {
        if (src.charCodeAt(i) === 0x2a && i + 1 < n && src.charCodeAt(i + 1) === 0x2f) {
          i += 2;
          break;
        }
        i += 1;
      }
      continue;
    }
    // String literal `"..."` (never swallows \n or \r across lines on trailing `\`)
    if (ch === 0x22 /* " */) {
      const start = i;
      i += 1;
      while (i < n) {
        const c = src.charCodeAt(i);
        if (c === 0x5c /* \ */) {
          if (
            i + 1 < n &&
            src.charCodeAt(i + 1) !== 0x0a &&
            src.charCodeAt(i + 1) !== 0x0d
          ) {
            i += 2;
          } else {
            i += 1;
          }
          continue;
        }
        if (c === 0x22 /* " */) {
          i += 1;
          break;
        }
        if (c === 0x0a || c === 0x0d) {
          break;
        }
        i += 1;
      }
      tokens.push({
        kind: "string",
        text: src.slice(start, i),
        offset: start,
        length: i - start,
      });
      continue;
    }
    // Annotation `@rule`
    if (ch === 0x40 /* @ */) {
      const start = i;
      i += 1;
      while (i < n && isIdentCont(src.charCodeAt(i))) {
        i += 1;
      }
      tokens.push({
        kind: "annotation",
        text: src.slice(start, i),
        offset: start,
        length: i - start,
      });
      continue;
    }
    // Identifier
    if (isIdentStart(ch)) {
      const start = i;
      i += 1;
      while (i < n && isIdentCont(src.charCodeAt(i))) {
        i += 1;
      }
      tokens.push({
        kind: "ident",
        text: src.slice(start, i),
        offset: start,
        length: i - start,
      });
      continue;
    }
    // Number
    if (isDigit(ch)) {
      const start = i;
      i += 1;
      while (i < n && isDigit(src.charCodeAt(i))) {
        i += 1;
      }
      if (
        i + 1 < n &&
        src.charCodeAt(i) === 0x2e /* . */ &&
        isDigit(src.charCodeAt(i + 1))
      ) {
        i += 1;
        while (i < n && isDigit(src.charCodeAt(i))) {
          i += 1;
        }
      }
      if (i < n && (src.charCodeAt(i) === 0x65 || src.charCodeAt(i) === 0x45)) {
        const expStart = i;
        i += 1;
        if (i < n && (src.charCodeAt(i) === 0x2b || src.charCodeAt(i) === 0x2d)) {
          i += 1;
        }
        if (i < n && isDigit(src.charCodeAt(i))) {
          while (i < n && isDigit(src.charCodeAt(i))) {
            i += 1;
          }
        } else {
          i = expStart;
        }
      }
      tokens.push({
        kind: "number",
        text: src.slice(start, i),
        offset: start,
        length: i - start,
      });
      continue;
    }
    // Two-char punctuation (`:-`, `==`, `!=`, `<=`, `>=`, `&&`, `||`)
    if (i + 1 < n) {
      const two = src.slice(i, i + 2);
      if (
        two === ":-" ||
        two === "==" ||
        two === "!=" ||
        two === "<=" ||
        two === ">=" ||
        two === "&&" ||
        two === "||"
      ) {
        tokens.push({ kind: "punct", text: two, offset: i, length: 2 });
        i += 2;
        continue;
      }
    }
    tokens.push({ kind: "punct", text: src.charAt(i), offset: i, length: 1 });
    i += 1;
  }

  return tokens;
}

/**
 * Scans top-level `rel Name(...)` and `lat Name(...)` declarations from a
 * pre-tokenized stream (comment-aware and string-aware).
 *
 * Because `rel` and `lat` are reserved lexer keywords (`KwRel` / `KwLat` in
 * `datalog/lexer.mbt`), any `rel`/`lat` token followed by `Ident(` begins a
 * declaration even if the preceding line had a missing `.` or unclosed `(`.
 * Unclosed declarations stop cleanly before the next `rel`/`lat`/`@rule` or `.`.
 */
export function scanDeclarations(tokens: ReadonlyArray<ScanToken>): ScannedDecl[] {
  const decls: ScannedDecl[] = [];
  for (let i = 0; i < tokens.length; i += 1) {
    const kw = tokens[i]!;
    if (kw.kind !== "ident" || (kw.text !== "rel" && kw.text !== "lat")) {
      continue;
    }
    const nameTok = tokens[i + 1];
    const lparen = tokens[i + 2];
    if (!nameTok || nameTok.kind !== "ident" || !lparen || lparen.text !== "(") {
      continue;
    }
    // Walk to closing `)` and optional `.`, stopping before a new decl if unclosed
    let depth = 0;
    let endOffset = lparen.offset + lparen.length;
    let closed = false;
    let j = i + 2;
    while (j < tokens.length) {
      const t = tokens[j]!;
      if (
        j > i + 2 &&
        (t.kind === "annotation" ||
          (t.kind === "ident" && (t.text === "rel" || t.text === "lat")))
      ) {
        // Previous declaration was left unclosed; stop before the next top-level item
        break;
      }
      endOffset = t.offset + t.length;
      if (t.text === "(") {
        depth += 1;
      } else if (t.text === ")") {
        depth -= 1;
        if (depth === 0) {
          closed = true;
          const dot = tokens[j + 1];
          if (dot && dot.text === ".") {
            endOffset = dot.offset + dot.length;
            j += 1;
          }
          break;
        }
      } else if (t.text === ".") {
        break;
      }
      j += 1;
    }
    decls.push({
      name: nameTok.text,
      isLattice: kw.text === "lat",
      declOffset: kw.offset,
      declLength: endOffset - kw.offset,
      nameOffset: nameTok.offset,
      nameLength: nameTok.length,
    });
    if (closed) {
      i = j;
    } else {
      i = Math.max(i + 2, j - 1);
    }
  }
  return decls;
}

export interface WordTokenHit {
  readonly tok: ScanToken;
  readonly index: number;
}

/** Returns the identifier or annotation token and its index at `offset`, or `null` inside comments/strings. */
export function findWordTokenWithIndex(
  tokens: ReadonlyArray<ScanToken>,
  offset: number,
): WordTokenHit | null {
  for (let i = 0; i < tokens.length; i += 1) {
    const tok = tokens[i]!;
    if (tok.offset > offset) {
      break;
    }
    if (
      (tok.kind === "ident" || tok.kind === "annotation") &&
      offset >= tok.offset &&
      offset <= tok.offset + tok.length
    ) {
      return { tok, index: i };
    }
  }
  return null;
}

/** Returns the identifier or annotation token at `offset`, or `null` inside comments/strings. */
export function findWordTokenAtOffset(
  tokens: ReadonlyArray<ScanToken>,
  offset: number,
): ScanToken | null {
  return findWordTokenWithIndex(tokens, offset)?.tok ?? null;
}

/**
 * Given a relation call token `Name(...)` at `tokenIndex`, infers the number
 * of key arguments and whether a `; val` lattice slot is present.
 * Tracks `(` and `[` nesting independently so mismatched brackets inside
 * mid-edit expressions do not prematurely terminate argument counting.
 */
export function inferCallArity(
  tokens: ReadonlyArray<ScanToken>,
  tokenIndex: number,
): { readonly keyCount: number; readonly hasLattice: boolean } | null {
  const lp = tokens[tokenIndex + 1];
  if (!lp || lp.text !== "(") return null;
  let parenDepth = 0;
  let bracketDepth = 0;
  let keyCount = 0;
  let hasLattice = false;
  let sawExprInSlot = false;
  for (let i = tokenIndex + 1; i < tokens.length; i += 1) {
    const t = tokens[i]!;
    if (t.text === "(") {
      if (parenDepth > 0) sawExprInSlot = true;
      parenDepth += 1;
    } else if (t.text === ")") {
      parenDepth -= 1;
      if (parenDepth === 0) {
        if (!hasLattice && sawExprInSlot) {
          keyCount += 1;
        }
        return { keyCount, hasLattice };
      }
    } else if (t.text === "[") {
      if (parenDepth === 1 && bracketDepth === 0) sawExprInSlot = true;
      bracketDepth += 1;
    } else if (t.text === "]") {
      if (bracketDepth > 0) {
        bracketDepth -= 1;
      }
    } else if (parenDepth === 1 && bracketDepth === 0 && t.text === ",") {
      if (!hasLattice) {
        keyCount += 1;
        sawExprInSlot = false;
      }
    } else if (parenDepth === 1 && bracketDepth === 0 && t.text === ";") {
      if (sawExprInSlot) {
        keyCount += 1;
      }
      hasLattice = true;
      sawExprInSlot = false;
    } else if (parenDepth === 1 && bracketDepth === 0) {
      sawExprInSlot = true;
    }
  }
  return null;
}
