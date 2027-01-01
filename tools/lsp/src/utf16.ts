/**
 * Exact UTF-16 code-unit position mapper for LatticeLog LSP.
 *
 * `datalog/` `Span.offset` and `Span.length` are UTF-16 code unit indices into
 * the MoonBit/JS `String`, matching LSP 3.17's default UTF-16 `PositionEncodingKind`.
 * Computing `(line, character)` directly from `Span.offset` guarantees 0-unit
 * drift after multi-byte Unicode characters and astral surrogate pairs (e.g., `🚀`).
 */

import type { Span } from "@latticelog/core";

export interface LspPosition {
  readonly line: number;
  readonly character: number;
}

export interface LspRange {
  readonly start: LspPosition;
  readonly end: LspPosition;
}

export interface LspTextDocumentContentChangeEvent {
  readonly range?: LspRange;
  readonly text: string;
}

export class Utf16LineIndex {
  private readonly lineStarts: number[];
  readonly length: number;

  constructor(private readonly text: string) {
    this.length = text.length;
    const starts: number[] = [0];
    for (let i = 0; i < text.length; i += 1) {
      const cu = text.charCodeAt(i);
      if (cu === 0x0a /* \n */) {
        starts.push(i + 1);
      } else if (cu === 0x0d /* \r */) {
        if (i + 1 < text.length && text.charCodeAt(i + 1) === 0x0a) {
          i += 1; // CRLF counts as a single line break
        }
        starts.push(i + 1);
      }
    }
    this.lineStarts = starts;
  }

  get lineCount(): number {
    return this.lineStarts.length;
  }

  /** Converts a UTF-16 code-unit offset into a 0-based LSP `{ line, character }`. */
  offsetToPosition(rawOffset: number): LspPosition {
    const offset = Math.max(0, Math.min(rawOffset, this.length));
    let lo = 0;
    let hi = this.lineStarts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >> 1;
      if (this.lineStarts[mid]! <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    const lineStart = this.lineStarts[lo]!;
    return { line: lo, character: offset - lineStart };
  }

  /** Converts a 0-based LSP `{ line, character }` into a clamped UTF-16 code-unit offset. */
  positionToOffset(pos: LspPosition): number {
    if (pos.line < 0) {
      return 0;
    }
    if (pos.line >= this.lineStarts.length) {
      return this.length;
    }
    const start = this.lineStarts[pos.line]!;
    const end = this.lineEndOffset(pos.line);
    const ch = Math.max(0, pos.character);
    return Math.min(start + ch, end);
  }

  /** Offset of the end of `line` (excluding trailing `\r\n`, `\n`, or lone `\r`). */
  private lineEndOffset(line: number): number {
    const start = this.lineStarts[line]!;
    let end =
      line + 1 < this.lineStarts.length ? this.lineStarts[line + 1]! : this.length;
    if (end > start && this.text.charCodeAt(end - 1) === 0x0a /* \n */) {
      end -= 1;
    }
    if (end > start && this.text.charCodeAt(end - 1) === 0x0d /* \r */) {
      end -= 1;
    }
    return end;
  }

  /** Converts a `Span` (UTF-16 `offset` + `length`) directly to an LSP `LspRange`. */
  spanToRange(span: Span): LspRange {
    const startOff = Math.max(0, Math.min(span.offset, this.length));
    const rawLen = span.length > 0 ? span.length : 1;
    let endOff = Math.min(startOff + rawLen, this.length);
    // Avoid spanning across a line break for zero-length fallback squiggles
    if (span.length <= 0 && startOff < this.length) {
      const cu = this.text.charCodeAt(startOff);
      if (cu === 0x0a || cu === 0x0d) {
        endOff = startOff;
      } else if (cu >= 0xd800 && cu <= 0xdbff && startOff + 1 < this.length) {
        const lo = this.text.charCodeAt(startOff + 1);
        if (lo >= 0xdc00 && lo <= 0xdfff) {
          endOff = startOff + 2;
        }
      }
    }
    return {
      start: this.offsetToPosition(startOff),
      end: this.offsetToPosition(endOff),
    };
  }

  offsetRangeToLspRange(startOffset: number, endOffset: number): LspRange {
    return {
      start: this.offsetToPosition(startOffset),
      end: this.offsetToPosition(Math.max(startOffset, endOffset)),
    };
  }
}

export function comparePositions(a: LspPosition, b: LspPosition): number {
  if (a.line !== b.line) return a.line - b.line;
  return a.character - b.character;
}

/** True iff two LSP ranges touch or overlap (including empty point selection inside a range). */
export function rangesOverlap(a: LspRange, b: LspRange): boolean {
  return (
    comparePositions(a.start, b.end) <= 0 &&
    comparePositions(b.start, a.end) <= 0
  );
}

/** Applies full or incremental LSP `didChange` edits deterministically in order. */
export function applyContentChanges(
  initialText: string,
  changes: ReadonlyArray<LspTextDocumentContentChangeEvent>,
): string {
  let text = initialText;
  for (const ch of changes) {
    if (ch.range === undefined) {
      text = ch.text;
    } else {
      const idx = new Utf16LineIndex(text);
      const startOff = idx.positionToOffset(ch.range.start);
      const endOff = idx.positionToOffset(ch.range.end);
      const lo = Math.min(startOff, endOff);
      const hi = Math.max(startOff, endOff);
      text = text.slice(0, lo) + ch.text + text.slice(hi);
    }
  }
  return text;
}
