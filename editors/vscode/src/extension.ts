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

let activeCollection: vscode.DiagnosticCollection | null = null;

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

export function activate(context: vscode.ExtensionContext): void {
  const cfg = vscode.workspace.getConfiguration("latticelog");
  if (!cfg.get<boolean>("lsp.enable", true)) {
    return;
  }

  const service = new LatticeLogLanguageService(validateProgramDiagnostics);
  const collection = vscode.languages.createDiagnosticCollection(LANGUAGE_ID);
  activeCollection = collection;
  context.subscriptions.push(collection);

  const syncDocument = (doc: vscode.TextDocument): void => {
    if (doc.languageId !== LANGUAGE_ID) return;
    const uri = doc.uri.toString();
    const diags = service.openDocument(uri, doc.getText(), doc.version);
    collection.set(doc.uri, diags.map(toVsDiagnostic));
  };

  for (const doc of vscode.workspace.textDocuments) {
    syncDocument(doc);
  }

  context.subscriptions.push(
    vscode.workspace.onDidOpenTextDocument((doc) => syncDocument(doc)),
    vscode.workspace.onDidChangeTextDocument((ev) => {
      const doc = ev.document;
      if (doc.languageId !== LANGUAGE_ID) return;
      const uri = doc.uri.toString();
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
      if (doc.languageId !== LANGUAGE_ID) return;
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
      ".",
      ":",
      "<",
      "@",
      "(",
    ),
    vscode.languages.registerDefinitionProvider(LANGUAGE_ID, {
      provideDefinition(doc, pos) {
        if (service.getDocumentText(doc.uri.toString()) === undefined) {
          syncDocument(doc);
        }
        const loc = service.definition(doc.uri.toString(), {
          line: pos.line,
          character: pos.character,
        });
        if (!loc) return null;
        return new vscode.Location(vscode.Uri.parse(loc.uri), toVsRange(loc.range));
      },
    }),
    vscode.languages.registerCodeActionsProvider(
      LANGUAGE_ID,
      {
        provideCodeActions(doc, range, ctx) {
          if (service.getDocumentText(doc.uri.toString()) === undefined) {
            syncDocument(doc);
          }
          const ctxDiags: LspDiagnostic[] = ctx.diagnostics.map((d) => ({
            range: fromVsRange(d.range),
            severity: 1,
            code: d.code !== undefined ? String(d.code) : "",
            source: "latticelog",
            message: d.message,
          }));
          const uriStr = doc.uri.toString();
          const actions = service.codeActions(uriStr, fromVsRange(range), ctxDiags);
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
}

export function deactivate(): void {
  activeCollection?.dispose();
  activeCollection = null;
}
