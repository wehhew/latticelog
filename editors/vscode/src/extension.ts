/**
 * Zero-dependency in-process VS Code / Open VSX extension host entrypoint
 * for LatticeLog (`.llog`, `.latticelog`, `.dl`).
 *
 * Embeds `@latticelog/core` + `LatticeLogLanguageService` directly in-process
 * with zero external runtime npm dependencies, delivering live `E001–E019`
 * diagnostics, hover schemas, completion, go-to-definition, and range-filtered
 * token-safe quick-fixes.
 */

import * as vscode from "vscode";
import { validateProgramDiagnostics } from "@latticelog/core";
import {
  LatticeLogLanguageService,
  type LspDiagnostic,
} from "../../../tools/lsp/src/service.js";
import type { LspRange } from "../../../tools/lsp/src/utf16.js";

const LANGUAGE_ID = "latticelog";

let activeSession: vscode.Disposable | null = null;

function toVsRange(r: LspRange): vscode.Range {
  return new vscode.Range(
    new vscode.Position(r.start.line, r.start.character),
    new vscode.Position(r.end.line, r.end.character),
  );
}

function fromVsRange(r: vscode.Range): LspRange {
  return {
    start: { line: r.start.line, character: r.start.character },
    end: { line: r.end.line, character: r.end.character },
  };
}

function extractDiagCode(code: vscode.Diagnostic["code"]): string {
  if (code === undefined) return "";
  if (typeof code === "object" && code !== null && "value" in code) {
    return String(code.value);
  }
  return String(code);
}

function toVsDiagnostic(d: LspDiagnostic): vscode.Diagnostic {
  const diag = new vscode.Diagnostic(
    toVsRange(d.range),
    d.message,
    vscode.DiagnosticSeverity.Error,
  );
  diag.code = d.code;
  diag.source = d.source;
  return diag;
}

function mapCompletionKind(lspKind: number): vscode.CompletionItemKind {
  switch (lspKind) {
    case 3:
      return vscode.CompletionItemKind.Function;
    case 5:
      return vscode.CompletionItemKind.Field;
    case 7:
      return vscode.CompletionItemKind.Class;
    case 14:
      return vscode.CompletionItemKind.Keyword;
    case 22:
      return vscode.CompletionItemKind.Struct;
    case 24:
      return vscode.CompletionItemKind.Operator;
    case 25:
      return vscode.CompletionItemKind.TypeParameter;
    default:
      return vscode.CompletionItemKind.Text;
  }
}

function startLspSession(): vscode.Disposable {
  const service = new LatticeLogLanguageService(validateProgramDiagnostics);
  const collection = vscode.languages.createDiagnosticCollection(LANGUAGE_ID);
  const sessionDisposables: vscode.Disposable[] = [collection];

  const syncDocument = (doc: vscode.TextDocument): void => {
    const uri = doc.uri.toString();
    if (doc.languageId !== LANGUAGE_ID) {
      if (service.getDocumentText(uri) !== undefined) {
        service.closeDocument(uri);
        collection.delete(doc.uri);
      }
      return;
    }
    const diags = service.openDocument(uri, doc.getText(), doc.version);
    collection.set(doc.uri, diags.map(toVsDiagnostic));
  };

  for (const doc of vscode.workspace.textDocuments) {
    syncDocument(doc);
  }

  sessionDisposables.push(
    vscode.workspace.onDidOpenTextDocument((doc) => syncDocument(doc)),
    vscode.workspace.onDidChangeTextDocument((ev) => {
      if (ev.contentChanges !== undefined && ev.contentChanges.length === 0) {
        return;
      }
      const doc = ev.document;
      const uri = doc.uri.toString();
      if (doc.languageId !== LANGUAGE_ID) {
        if (service.getDocumentText(uri) !== undefined) {
          service.closeDocument(uri);
          collection.delete(doc.uri);
        }
        return;
      }
      const diags = service.changeDocument(
        uri,
        [{ text: doc.getText() }],
        doc.version,
      );
      collection.set(doc.uri, diags.map(toVsDiagnostic));
    }),
    vscode.workspace.onDidSaveTextDocument((doc) => {
      if (doc.languageId !== LANGUAGE_ID) return;
      const diags = service.saveDocument(doc.uri.toString(), doc.getText());
      collection.set(doc.uri, diags.map(toVsDiagnostic));
    }),
    vscode.workspace.onDidCloseTextDocument((doc) => {
      // Always clean up regardless of languageId (covers language-mode switches to plaintext)
      service.closeDocument(doc.uri.toString());
      collection.delete(doc.uri);
    }),
    vscode.languages.registerHoverProvider(LANGUAGE_ID, {
      provideHover(doc, pos) {
        if (service.getDocumentText(doc.uri.toString()) === undefined) {
          syncDocument(doc);
        }
        const h = service.hover(doc.uri.toString(), {
          line: pos.line,
          character: pos.character,
        });
        if (!h) return null;
        return new vscode.Hover(
          new vscode.MarkdownString(h.contents.value),
          h.range ? toVsRange(h.range) : undefined,
        );
      },
    }),
    vscode.languages.registerCompletionItemProvider(
      LANGUAGE_ID,
      {
        provideCompletionItems(doc, pos) {
          if (service.getDocumentText(doc.uri.toString()) === undefined) {
            syncDocument(doc);
          }
          const items = service.completion(doc.uri.toString(), {
            line: pos.line,
            character: pos.character,
          });
          return items.map((it) => {
            const ci = new vscode.CompletionItem(
              it.label,
              mapCompletionKind(it.kind),
            );
            if (it.detail !== undefined) ci.detail = it.detail;
            if (it.documentation !== undefined) {
              ci.documentation = new vscode.MarkdownString(it.documentation.value);
            }
            if (it.insertText !== undefined) ci.insertText = it.insertText;
            return ci;
          });
        },
      },
      ":",
      "(",
    ),
    vscode.languages.registerDefinitionProvider(LANGUAGE_ID, {
      provideDefinition(doc, pos) {
        const uriStr = doc.uri.toString();
        if (service.getDocumentText(uriStr) === undefined) {
          syncDocument(doc);
        }
        const loc = service.definition(uriStr, {
          line: pos.line,
          character: pos.character,
        });
        if (!loc) return null;
        const targetUri = loc.uri === uriStr ? doc.uri : vscode.Uri.parse(loc.uri);
        return new vscode.Location(targetUri, toVsRange(loc.range));
      },
    }),
    vscode.languages.registerCodeActionsProvider(
      LANGUAGE_ID,
      {
        provideCodeActions(doc, range, ctx) {
          if (ctx.only !== undefined) {
            const onlyMatches =
              typeof ctx.only.contains === "function"
                ? ctx.only.contains(vscode.CodeActionKind.QuickFix)
                : ctx.only.value === "" ||
                  ctx.only.value === "quickfix" ||
                  "quickfix".startsWith(`${ctx.only.value}.`);
            if (!onlyMatches) return [];
          }
          const uriStr = doc.uri.toString();
          if (service.getDocumentText(uriStr) === undefined) {
            syncDocument(doc);
          }
          const ctxDiags: LspDiagnostic[] = ctx.diagnostics.map((d) => ({
            range: fromVsRange(d.range),
            severity: 1,
            code: extractDiagCode(d.code),
            source: "latticelog",
            message: d.message,
          }));
          const onlyFilter = ctx.only !== undefined ? [ctx.only.value] : undefined;
          const actions = service.codeActions(
            uriStr,
            fromVsRange(range),
            ctxDiags,
            onlyFilter,
          );
          return actions.map((act) => {
            const vsAct = new vscode.CodeAction(
              act.title,
              vscode.CodeActionKind.QuickFix,
            );
            if (act.isPreferred !== undefined) vsAct.isPreferred = act.isPreferred;
            const edit = new vscode.WorkspaceEdit();
            const fileEdits = act.edit.changes[uriStr] ?? [];
            for (const te of fileEdits) {
              edit.replace(doc.uri, toVsRange(te.range), te.newText);
            }
            vsAct.edit = edit;
            vsAct.diagnostics = act.diagnostics.map(toVsDiagnostic);
            return vsAct;
          });
        },
      },
      { providedCodeActionKinds: [vscode.CodeActionKind.QuickFix] },
    ),
  );

  let disposed = false;
  return {
    dispose() {
      if (disposed) return;
      disposed = true;
      collection.clear();
      for (const d of sessionDisposables) {
        d.dispose();
      }
    },
  };
}

function isLspEnabled(): boolean {
  return vscode.workspace
    .getConfiguration("latticelog")
    .get<boolean>("lsp.enable", true);
}

export function activate(context: vscode.ExtensionContext): void {
  const reconcile = (): void => {
    const enabled = isLspEnabled();
    if (enabled && activeSession === null) {
      activeSession = startLspSession();
    } else if (!enabled && activeSession !== null) {
      activeSession.dispose();
      activeSession = null;
    }
  };

  reconcile();

  context.subscriptions.push(
    vscode.workspace.onDidChangeConfiguration((ev) => {
      if (ev.affectsConfiguration("latticelog.lsp.enable")) {
        reconcile();
      }
    }),
    {
      dispose() {
        deactivate();
      },
    },
  );
}

export function deactivate(): void {
  activeSession?.dispose();
  activeSession = null;
}
