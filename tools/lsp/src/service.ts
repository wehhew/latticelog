/**
 * Pure in-process LatticeLog Language Service (`tools/lsp/src/service.ts`).
 *
 * Zero external runtime dependencies and zero Node I/O; powered directly by
 * `@latticelog/core`'s `validateProgramDiagnostics()`. Shared cleanly by both
 * the standalone JSON-RPC 2.0 stdio server (`server.ts`) and the in-process
 * VS Code extension host (`editors/vscode/src/extension.ts`).
 */

import type {
  DiagnosticItem,
  DiagnosticReport,
  LatticeKind,
  PlanSummary,
  RelDeclSpan,
  RelSchema,
  ValidateProgramOptions,
} from "@latticelog/core";
import {
  AGG_OPS,
  BUILTIN_BY_NAME,
  BUILTIN_DOCS,
  COL_TYPES,
  DSL_KEYWORDS,
  LATTICE_KIND_DOCS,
} from "./builtins.js";
import {
  type ScanToken,
  type ScannedDecl,
  findWordTokenWithIndex,
  inferCallArity,
  scanDeclarations,
  scanTokens,
} from "./scanner.js";
import {
  type LspPosition,
  type LspRange,
  type LspTextDocumentContentChangeEvent,
  Utf16LineIndex,
  applyContentChanges,
  rangesOverlap,
} from "./utf16.js";

export type ValidateDiagnosticsFn = (
  src: string,
  options?: ValidateProgramOptions,
) => DiagnosticReport;

export interface LspDiagnostic {
  readonly range: LspRange;
  readonly severity: 1 | 2 | 3 | 4;
  readonly code: string;
  readonly source: "latticelog";
  readonly message: string;
  readonly data?: {
    readonly code: string;
    readonly kind: string;
    readonly hint?: string;
  };
}

export interface LspHover {
  readonly contents: {
    readonly kind: "markdown";
    readonly value: string;
  };
  readonly range?: LspRange;
}

export interface LspCompletionItem {
  readonly label: string;
  readonly kind: number;
  readonly detail?: string;
  readonly documentation?: { readonly kind: "markdown"; readonly value: string };
  readonly insertText?: string;
}

export interface LspLocation {
  readonly uri: string;
  readonly range: LspRange;
}

export interface LspTextEdit {
  readonly range: LspRange;
  readonly newText: string;
}

export interface LspCodeAction {
  readonly title: string;
  readonly kind: "quickfix";
  readonly diagnostics: ReadonlyArray<LspDiagnostic>;
  readonly isPreferred?: boolean;
  readonly edit: {
    readonly changes: Readonly<Record<string, ReadonlyArray<LspTextEdit>>>;
  };
}

interface DocumentState {
  readonly uri: string;
  version: number;
  text: string;
  lineIndex: Utf16LineIndex;
  tokens: ScanToken[];
  scannedDecls: ScannedDecl[];
  diagnostics: LspDiagnostic[];
  rawDiagnostics: ReadonlyArray<DiagnosticItem>;
  currentDeclSpans: ReadonlyArray<RelDeclSpan>;
  /** Retained across mid-edit syntax/type errors so hover & completion stay live. */
  lastGoodPlan: PlanSummary | null;
}

const TYPE_TYPO_FIXES: ReadonlyMap<string, string> = new Map([
  ["String", "Str"],
  ["string", "Str"],
  ["str", "Str"],
  ["Boolean", "Bool"],
  ["boolean", "Bool"],
  ["bool", "Bool"],
  ["Int64", "Int"],
  ["Int32", "Int"],
  ["Integer", "Int"],
  ["int", "Int"],
  ["i64", "Int"],
  ["Float64", "Float"],
  ["Double", "Float"],
  ["float", "Float"],
  ["f64", "Float"],
]);

const GENERIC_LATTICE_DOCS: ReadonlyMap<string, { readonly name: string; readonly detail: string }> =
  new Map([
    [
      "Min",
      {
        name: "Min<Int | Float>",
        detail: "Minimum-value lattice constructor (`Min<Int>` or `Min<Float>`; lower is stronger).",
      },
    ],
    [
      "Max",
      {
        name: "Max<Int | Float>",
        detail: "Maximum-value lattice constructor (`Max<Int>` or `Max<Float>`; higher is stronger).",
      },
    ],
    [
      "Flat",
      {
        name: "Flat<Int | Str | Bool | Float>",
        detail: "Flat constant-propagation lattice constructor (`Bottom < c < Top`).",
      },
    ],
  ]);

function formatLatticeKind(kind: LatticeKind): string {
  if (typeof kind === "string") {
    switch (kind) {
      case "MinInt":
        return "Min<Int>";
      case "MaxInt":
        return "Max<Int>";
      case "MinFloat":
        return "Min<Float>";
      case "MaxFloat":
        return "Max<Float>";
      default:
        return kind;
    }
  }
  if (Array.isArray(kind) && kind.length === 2) {
    if (kind[0] === "Flat") return `Flat<${String(kind[1])}>`;
    if (kind[0] === "Custom") return String(kind[1]);
  }
  return String(kind);
}

function formatRelSignature(sch: RelSchema): string {
  const keys = sch.key_cols.map(([c, ty]) => `${c}: ${ty}`).join(", ");
  if (sch.lattice !== undefined) {
    const [lcol, lkind] = sch.lattice;
    const prefix = keys.length > 0 ? `${keys}; ` : "; ";
    return `lat ${sch.name}(${prefix}${lcol}: ${formatLatticeKind(lkind)}).`;
  }
  return `rel ${sch.name}(${keys}).`;
}

function isRelationContext(tokens: ReadonlyArray<ScanToken>, index: number): boolean {
  const next = tokens[index + 1];
  if (next && next.kind === "punct" && next.text === "(") {
    return true;
  }
  const prev = index > 0 ? tokens[index - 1] : undefined;
  if (prev && prev.kind === "ident" && (prev.text === "rel" || prev.text === "lat")) {
    return true;
  }
  return false;
}

function findEnclosingDeclName(state: DocumentState, offset: number): string | null {
  for (const ds of state.currentDeclSpans) {
    const start = ds.span.offset;
    const end = start + ds.span.length;
    if (offset >= start && offset <= end) {
      return ds.name;
    }
  }
  for (const d of state.scannedDecls) {
    const start = d.declOffset;
    const end = start + d.declLength;
    if (offset >= start && offset <= end) {
      return d.name;
    }
  }
  return null;
}

function formatDeclaredColumnType(tokens: ReadonlyArray<ScanToken>, colonIndex: number): string | null {
  const first = tokens[colonIndex + 1];
  if (!first || first.kind !== "ident") return null;
  const lt = tokens[colonIndex + 2];
  const inner = tokens[colonIndex + 3];
  const gt = tokens[colonIndex + 4];
  if (lt?.text === "<" && inner?.kind === "ident" && gt?.text === ">") {
    return `${first.text}<${inner.text}>`;
  }
  return first.text;
}

function matchesQuickFixOnly(only?: ReadonlyArray<string>): boolean {
  if (!only || only.length === 0) return true;
  return only.some((k) => k === "" || k === "quickfix" || "quickfix".startsWith(`${k}.`));
}

export class LatticeLogLanguageService {
  private readonly docs = new Map<string, DocumentState>();

  constructor(private readonly validateDiagnostics: ValidateDiagnosticsFn) {}

  openDocument(uri: string, text: string, version = 1): ReadonlyArray<LspDiagnostic> {
    const state: DocumentState = {
      uri,
      version,
      text,
      lineIndex: new Utf16LineIndex(text),
      tokens: [],
      scannedDecls: [],
      diagnostics: [],
      rawDiagnostics: [],
      currentDeclSpans: [],
      lastGoodPlan: null,
    };
    this.docs.set(uri, state);
    return this.reanalyze(state);
  }

  changeDocument(
    uri: string,
    changes: ReadonlyArray<LspTextDocumentContentChangeEvent>,
    version?: number,
  ): ReadonlyArray<LspDiagnostic> {
    const existing = this.docs.get(uri);
    if (!existing) {
      const fullText = applyContentChanges("", changes);
      return this.openDocument(uri, fullText, version ?? 1);
    }
    existing.text = applyContentChanges(existing.text, changes);
    if (version !== undefined) {
      existing.version = version;
    }
    return this.reanalyze(existing);
  }

  saveDocument(uri: string, text?: string): ReadonlyArray<LspDiagnostic> {
    const existing = this.docs.get(uri);
    if (!existing) {
      return text !== undefined ? this.openDocument(uri, text, 1) : [];
    }
    if (text !== undefined && text !== existing.text) {
      existing.text = text;
    }
    return this.reanalyze(existing);
  }

  closeDocument(uri: string): void {
    this.docs.delete(uri);
  }

  getDocumentText(uri: string): string | undefined {
    return this.docs.get(uri)?.text;
  }

  getDiagnostics(uri: string): ReadonlyArray<LspDiagnostic> {
    return this.docs.get(uri)?.diagnostics ?? [];
  }

  getLastGoodPlan(uri: string): PlanSummary | null {
    return this.docs.get(uri)?.lastGoodPlan ?? null;
  }

  private reanalyze(state: DocumentState): ReadonlyArray<LspDiagnostic> {
    state.lineIndex = new Utf16LineIndex(state.text);
    state.tokens = scanTokens(state.text);
    state.scannedDecls = scanDeclarations(state.tokens);

    let report: DiagnosticReport;
    try {
      report = this.validateDiagnostics(state.text);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      state.rawDiagnostics = [];
      state.currentDeclSpans = [];
      state.diagnostics = [
        {
          range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
          severity: 1,
          code: "E015",
          source: "latticelog",
          message: `Internal validation error: ${msg}`,
          data: { code: "E015", kind: "DecodeError" },
        },
      ];
      return state.diagnostics;
    }

    state.rawDiagnostics = report.diagnostics;
    state.currentDeclSpans = report.decl_spans;

    // Retain last-known-good PlanSummary across mid-edit syntax/type errors!
    if (report.plan !== undefined) {
      state.lastGoodPlan = report.plan;
    }

    state.diagnostics = report.diagnostics.map((d) => {
      const range: LspRange = d.span
        ? state.lineIndex.spanToRange(d.span)
        : { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } };
      const message = d.hint ? `${d.message}\nHint: ${d.hint}` : d.message;
      return {
        range,
        severity: 1,
        code: d.code,
        source: "latticelog",
        message,
        data: d.hint !== undefined
          ? { code: d.code, kind: d.kind, hint: d.hint }
          : { code: d.code, kind: d.kind },
      };
    });
    return state.diagnostics;
  }

  hover(uri: string, position: LspPosition): LspHover | null {
    const state = this.docs.get(uri);
    if (!state) return null;
    const offset = state.lineIndex.positionToOffset(position);
    const hit = findWordTokenWithIndex(state.tokens, offset);
    if (!hit) return null;
    const { tok, index } = hit;
    const tokRange = state.lineIndex.offsetRangeToLspRange(
      tok.offset,
      tok.offset + tok.length,
    );

    // 1. Declared column hover (`col: Type` inside `rel`/`lat` declaration)
    if (tok.kind === "ident" && state.tokens[index + 1]?.text === ":") {
      const relName = findEnclosingDeclName(state, tok.offset);
      if (relName !== null) {
        const sch = state.lastGoodPlan?.relations.find((r) => r.name === relName);
        if (sch) {
          const keyMatch = sch.key_cols.find(([c]) => c === tok.text);
          if (keyMatch) {
            return {
              range: tokRange,
              contents: {
                kind: "markdown",
                value: `\`\`\`latticelog\n${relName}.${keyMatch[0]}: ${keyMatch[1]}\n\`\`\`\nKey column of \`${relName}\`.`,
              },
            };
          }
          if (sch.lattice !== undefined && sch.lattice[0] === tok.text) {
            return {
              range: tokRange,
              contents: {
                kind: "markdown",
                value: `\`\`\`latticelog\n${relName}.${sch.lattice[0]}: ${formatLatticeKind(sch.lattice[1])}\n\`\`\`\nLattice column of \`${relName}\`.`,
              },
            };
          }
        }
        const rawType = formatDeclaredColumnType(state.tokens, index + 1);
        if (rawType !== null) {
          return {
            range: tokRange,
            contents: {
              kind: "markdown",
              value: `\`\`\`latticelog\n${relName}.${tok.text}: ${rawType}\n\`\`\`\nColumn of \`${relName}\`.`,
            },
          };
        }
      }
    }

    const inRelContext = tok.kind === "ident" && isRelationContext(state.tokens, index);

    // 2. Relation / lattice schema from last-known-good PlanSummary (only in relation position)
    if (inRelContext && state.lastGoodPlan) {
      const sch = state.lastGoodPlan.relations.find((r) => r.name === tok.text);
      if (sch) {
        const sig = formatRelSignature(sch);
        const stratum = state.lastGoodPlan.strata.find((s) =>
          s.relations.includes(sch.name),
        );
        const metaParts: string[] = [
          sch.lattice !== undefined ? "Lattice relation" : "Relation",
        ];
        if (stratum) {
          metaParts.push(
            `stratum ${stratum.stratum} (${stratum.is_recursive ? "recursive" : "non-recursive"}, ${stratum.rule_count} rule(s))`,
          );
        }
        return {
          range: tokRange,
          contents: {
            kind: "markdown",
            value: `\`\`\`latticelog\n${sig}\n\`\`\`\n${metaParts.join(" · ")}`,
          },
        };
      }
    }

    // 3. Fallback declaration hover from comment-aware scanner (only in relation position)
    if (inRelContext) {
      const scanned = state.scannedDecls.find((d) => d.name === tok.text);
      if (scanned) {
        const declSnippet = state.text.slice(
          scanned.declOffset,
          scanned.declOffset + scanned.declLength,
        );
        return {
          range: tokRange,
          contents: {
            kind: "markdown",
            value: `\`\`\`latticelog\n${declSnippet}\n\`\`\`\n${scanned.isLattice ? "Lattice relation" : "Relation"}`,
          },
        };
      }
    }

    // 4. All 51 built-in functions
    const builtin = BUILTIN_BY_NAME.get(tok.text);
    if (builtin) {
      return {
        range: tokRange,
        contents: {
          kind: "markdown",
          value:
            `\`\`\`latticelog\n${builtin.signature}\n\`\`\`\n` +
            `${builtin.detail}\n\n` +
            `_E006 monotonicity_: \`${builtin.monotone}\``,
        },
      };
    }

    // 5. @rule annotation
    if (tok.text === "@rule") {
      return {
        range: tokRange,
        contents: {
          kind: "markdown",
          value:
            '```latticelog\n@rule("rule_id")\n```\nAssigns a stable provenance & SARIF rule identifier to the following Datalog rule.',
        },
      };
    }

    // 6. Lattice constructors (exact parameterized lookup for Min<T>/Max<T>/Flat<T>)
    const next1 = state.tokens[index + 1];
    const next2 = state.tokens[index + 2];
    const next3 = state.tokens[index + 3];
    if (next1?.text === "<" && next2?.kind === "ident" && next3?.text === ">") {
      const fullName = `${tok.text}<${next2.text}>`;
      const exactLat = LATTICE_KIND_DOCS.find((l) => l.name === fullName);
      if (exactLat) {
        const fullRange = state.lineIndex.offsetRangeToLspRange(
          tok.offset,
          next3.offset + next3.length,
        );
        return {
          range: fullRange,
          contents: {
            kind: "markdown",
            value: `\`\`\`latticelog\n${exactLat.name}\n\`\`\`\n${exactLat.detail}`,
          },
        };
      }
    }
    const exactUnitLat = LATTICE_KIND_DOCS.find((l) => l.name === tok.text);
    if (exactUnitLat) {
      return {
        range: tokRange,
        contents: {
          kind: "markdown",
          value: `\`\`\`latticelog\n${exactUnitLat.name}\n\`\`\`\n${exactUnitLat.detail}`,
        },
      };
    }
    const genericLat = GENERIC_LATTICE_DOCS.get(tok.text);
    if (genericLat) {
      return {
        range: tokRange,
        contents: {
          kind: "markdown",
          value: `\`\`\`latticelog\n${genericLat.name}\n\`\`\`\n${genericLat.detail}`,
        },
      };
    }

    if (COL_TYPES.includes(tok.text)) {
      return {
        range: tokRange,
        contents: {
          kind: "markdown",
          value: `\`\`\`latticelog\ntype ${tok.text}\n\`\`\`\nBuilt-in LatticeLog column type.`,
        },
      };
    }

    const aggDoc = AGG_OPS.find((a) => a.name === tok.text);
    if (aggDoc) {
      return {
        range: tokRange,
        contents: {
          kind: "markdown",
          value: `\`\`\`latticelog\nagg ${aggDoc.name}(...) over ...\n\`\`\`\n${aggDoc.detail}`,
        },
      };
    }

    const kwDoc = DSL_KEYWORDS.find((k) => k.name === tok.text);
    if (kwDoc) {
      return {
        range: tokRange,
        contents: { kind: "markdown", value: kwDoc.detail },
      };
    }

    return null;
  }

  completion(uri: string, _position: LspPosition): LspCompletionItem[] {
    const state = this.docs.get(uri);
    const items: LspCompletionItem[] = [];
    const seen = new Set<string>();

    const push = (item: LspCompletionItem) => {
      const key = `${item.kind}:${item.label}`;
      if (seen.has(key)) return;
      seen.add(key);
      items.push(item);
    };

    // 1. Relations, lattices, and column names from last-known-good PlanSummary
    if (state?.lastGoodPlan) {
      for (const sch of state.lastGoodPlan.relations) {
        push({
          label: sch.name,
          kind: sch.lattice !== undefined ? 22 /* Struct */ : 7 /* Class */,
          detail: formatRelSignature(sch),
        });
        for (const [colName, colType] of sch.key_cols) {
          push({
            label: colName,
            kind: 5 /* Field */,
            detail: `${sch.name}.${colName}: ${colType}`,
          });
        }
        if (sch.lattice !== undefined) {
          push({
            label: sch.lattice[0],
            kind: 5 /* Field */,
            detail: `${sch.name}.${sch.lattice[0]}: ${formatLatticeKind(sch.lattice[1])}`,
          });
        }
      }
    }

    // 2. Any newly declared relations from comment-aware scanner not yet in lastGoodPlan
    if (state) {
      for (const decl of state.scannedDecls) {
        const already = state.lastGoodPlan?.relations.some(
          (r) => r.name === decl.name,
        );
        if (!already) {
          push({
            label: decl.name,
            kind: decl.isLattice ? 22 : 7,
            detail: decl.isLattice ? `lat ${decl.name}(...)` : `rel ${decl.name}(...)`,
          });
        }
      }
    }

    // 3. All 51 built-in functions
    for (const b of BUILTIN_DOCS) {
      push({
        label: b.name,
        kind: 3 /* Function */,
        detail: b.signature,
        documentation: {
          kind: "markdown",
          value: `${b.detail}\n\n_E006_: \`${b.monotone}\``,
        },
      });
    }

    // 4. Built-in lattice constructors
    for (const l of LATTICE_KIND_DOCS) {
      push({
        label: l.name,
        kind: 22 /* Struct */,
        detail: l.detail,
        insertText: l.insertText,
      });
    }

    // 5. Column types
    for (const ty of COL_TYPES) {
      push({
        label: ty,
        kind: 25 /* TypeParameter */,
        detail: "LatticeLog column type",
      });
    }

    // 6. Aggregation operators
    for (const agg of AGG_OPS) {
      push({
        label: agg.name,
        kind: 24 /* Operator */,
        detail: agg.detail,
      });
    }

    // 7. DSL keywords
    for (const kw of DSL_KEYWORDS) {
      push({
        label: kw.name,
        kind: 14 /* Keyword */,
        detail: kw.detail,
      });
    }

    return items;
  }

  definition(uri: string, position: LspPosition): LspLocation | null {
    const state = this.docs.get(uri);
    if (!state) return null;
    const offset = state.lineIndex.positionToOffset(position);
    const hit = findWordTokenWithIndex(state.tokens, offset);
    if (!hit || hit.tok.kind !== "ident") return null;
    if (!isRelationContext(state.tokens, hit.index)) return null;
    const { tok } = hit;

    // 1. Prefer live #102 compiler `decl_spans` for the current document
    const liveSpan = state.currentDeclSpans.find((ds) => ds.name === tok.text);
    if (liveSpan) {
      return {
        uri,
        range: state.lineIndex.spanToRange(liveSpan.name_span),
      };
    }

    // 2. Fallback to comment-aware & string-aware declaration scanner on current text
    const scanned = state.scannedDecls.find((d) => d.name === tok.text);
    if (scanned) {
      return {
        uri,
        range: state.lineIndex.offsetRangeToLspRange(
          scanned.nameOffset,
          scanned.nameOffset + scanned.nameLength,
        ),
      };
    }

    return null;
  }

  /**
   * Produces strictly range-filtered, token-safe `quickfix` code actions.
   * Never mutates tokens outside the diagnostic's exact overlapping token span
   * and respects LSP 3.17 `context.only` kind filtering.
   */
  codeActions(
    uri: string,
    requestedRange: LspRange,
    contextDiagnostics?: ReadonlyArray<LspDiagnostic>,
    only?: ReadonlyArray<string>,
  ): LspCodeAction[] {
    if (!matchesQuickFixOnly(only)) return [];
    const state = this.docs.get(uri);
    if (!state) return [];

    // Use live server diagnostics filtered strictly to `requestedRange`
    const matchingDiags = state.diagnostics.filter((d) => {
      if (!rangesOverlap(d.range, requestedRange)) return false;
      if (contextDiagnostics && contextDiagnostics.length > 0) {
        return contextDiagnostics.some(
          (cd) =>
            rangesOverlap(d.range, cd.range) &&
            (cd.code === undefined || String(cd.code) === d.code),
        );
      }
      return true;
    });

    const actions: LspCodeAction[] = [];
    const seenKeys = new Set<string>();

    const addAction = (key: string, action: LspCodeAction) => {
      if (seenKeys.has(key)) return;
      seenKeys.add(key);
      actions.push(action);
    };

    for (const diag of matchingDiags) {
      const diagStartOff = state.lineIndex.positionToOffset(diag.range.start);
      const diagEndOff = Math.max(
        diagStartOff,
        state.lineIndex.positionToOffset(diag.range.end),
      );

      // Find tokens strictly overlapping non-empty diagnostic spans (preventing adjacent token leaks)
      const overlapping: Array<{ readonly tok: ScanToken; readonly index: number }> =
        [];
      for (let i = 0; i < state.tokens.length; i += 1) {
        const tok = state.tokens[i]!;
        const tokEnd = tok.offset + tok.length;
        if (tok.offset > diagEndOff) break;
        const overlaps =
          diagEndOff > diagStartOff
            ? tokEnd > diagStartOff && tok.offset < diagEndOff
            : tokEnd >= diagStartOff && tok.offset <= diagEndOff;
        if (overlaps) {
          overlapping.push({ tok, index: i });
        }
      }

      // Quick-fix 1: Type name typos ONLY for `E001` "unknown column type `<name>`"
      if (diag.code === "E001" && diag.message.startsWith("unknown column type ")) {
        const badTypeMatch = /^unknown column type `([^`]+)`/.exec(diag.message);
        const badType = badTypeMatch?.[1];
        if (badType !== undefined) {
          const replacement = TYPE_TYPO_FIXES.get(badType);
          if (replacement !== undefined) {
            for (const { tok } of overlapping) {
              if (
                tok.kind !== "ident" ||
                tok.text !== badType ||
                tok.offset !== diagStartOff
              ) {
                continue;
              }
              const tokRange = state.lineIndex.offsetRangeToLspRange(
                tok.offset,
                tok.offset + tok.length,
              );
              if (rangesOverlap(tokRange, requestedRange)) {
                addAction(`typo:${tok.offset}:${replacement}`, {
                  title: `Replace \`${tok.text}\` with \`${replacement}\``,
                  kind: "quickfix",
                  diagnostics: [diag],
                  isPreferred: true,
                  edit: {
                    changes: {
                      [uri]: [{ range: tokRange, newText: replacement }],
                    },
                  },
                });
              }
            }
          }
        }
      }

      // Quick-fix 2: Single `=` instead of `==` in comparison (`E001` with `==` hint)
      if (diag.code === "E001" && diag.message.includes("==")) {
        for (const { tok, index } of overlapping) {
          if (tok.kind === "punct" && tok.text === "=") {
            // Do not rewrite `let x = ...` bindings
            const prev2 = index >= 2 ? state.tokens[index - 2] : undefined;
            if (prev2 && prev2.kind === "ident" && prev2.text === "let") {
              continue;
            }
            const tokRange = state.lineIndex.offsetRangeToLspRange(
              tok.offset,
              tok.offset + tok.length,
            );
            addAction(`eq:${tok.offset}`, {
              title: "Replace `=` with `==`",
              kind: "quickfix",
              diagnostics: [diag],
              isPreferred: true,
              edit: {
                changes: {
                  [uri]: [{ range: tokRange, newText: "==" }],
                },
              },
            });
          }
        }
      }

      // Quick-fix 3: Unknown relation `E005` -> insert `rel <Name>(...)` or `lat <Name>(...; ...)`
      if (diag.code === "E005") {
        let relMatch: { readonly tok: ScanToken; readonly index: number } | undefined;
        const msgMatch = /`([A-Za-z_][A-Za-z0-9_]*)`/.exec(diag.message);
        const expectedName = msgMatch?.[1];
        for (const entry of overlapping) {
          if (entry.tok.kind !== "ident") continue;
          if (expectedName && entry.tok.text !== expectedName) continue;
          relMatch = entry;
          break;
        }
        if (relMatch) {
          const arity = inferCallArity(state.tokens, relMatch.index);
          const keyCount = arity ? arity.keyCount : 1;
          const hasLat = arity ? arity.hasLattice : false;
          const cols = Array.from({ length: keyCount }, (_, idx) => `c${idx}: Any`).join(
            ", ",
          );
          const declLine = hasLat
            ? `lat ${relMatch.tok.text}(${cols.length > 0 ? `${cols}; ` : "; "}val: Max<Int>).\n`
            : `rel ${relMatch.tok.text}(${cols}).\n`;
          const insertPos: LspPosition = { line: 0, character: 0 };
          addAction(`decl:${relMatch.tok.text}:${declLine}`, {
            title: `Declare ${hasLat ? "lattice" : "relation"} \`${relMatch.tok.text}\``,
            kind: "quickfix",
            diagnostics: [diag],
            edit: {
              changes: {
                [uri]: [
                  {
                    range: { start: insertPos, end: insertPos },
                    newText: declLine,
                  },
                ],
              },
            },
          });
        }
      }
    }

    return actions;
  }
}
