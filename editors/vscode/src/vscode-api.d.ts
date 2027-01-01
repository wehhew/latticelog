/**
 * Minimal structural TypeScript declarations for the subset of VS Code's
 * runtime host API consumed by `editors/vscode/src/extension.ts`.
 *
 * Keeps `editors/vscode/` strictly zero-dependency (no `@types/vscode` or
 * `vscode-languageclient` package required at build or runtime).
 */
declare module "vscode" {
  export interface Disposable {
    dispose(): unknown;
  }

  export interface ExtensionContext {
    readonly subscriptions: Disposable[];
  }

  export interface Uri {
    readonly scheme: string;
    readonly path: string;
    toString(): string;
  }

  export namespace Uri {
    export function parse(value: string): Uri;
  }

  export class Position {
    readonly line: number;
    readonly character: number;
    constructor(line: number, character: number);
  }

  export class Range {
    readonly start: Position;
    readonly end: Position;
    constructor(start: Position, end: Position);
  }

  export class Location {
    readonly uri: Uri;
    readonly range: Range;
    constructor(uri: Uri, range: Range);
  }

  export class MarkdownString {
    value: string;
    constructor(value?: string);
  }

  export class Hover {
    readonly contents: MarkdownString;
    readonly range?: Range;
    constructor(contents: MarkdownString, range?: Range);
  }

  export enum DiagnosticSeverity {
    Error = 0,
    Warning = 1,
    Information = 2,
    Hint = 3,
  }

  export class Diagnostic {
    range: Range;
    message: string;
    severity: DiagnosticSeverity;
    code?: string | number | { readonly value: string | number; readonly target: Uri };
    source?: string;
    constructor(range: Range, message: string, severity?: DiagnosticSeverity);
  }

  export interface DiagnosticCollection extends Disposable {
    set(uri: Uri, diagnostics: ReadonlyArray<Diagnostic> | undefined): void;
    delete(uri: Uri): void;
    clear(): void;
  }

  export enum CompletionItemKind {
    Text = 0,
    Method = 1,
    Function = 2,
    Constructor = 3,
    Field = 4,
    Variable = 5,
    Class = 6,
    Interface = 7,
    Module = 8,
    Property = 9,
    Unit = 10,
    Value = 11,
    Enum = 12,
    Keyword = 13,
    Snippet = 14,
    Color = 15,
    File = 16,
    Reference = 17,
    Folder = 18,
    EnumMember = 19,
    Constant = 20,
    Struct = 21,
    Event = 22,
    Operator = 23,
    TypeParameter = 24,
  }

  export class CompletionItem {
    label: string;
    kind?: CompletionItemKind;
    detail?: string;
    documentation?: MarkdownString | string;
    insertText?: string;
    constructor(label: string, kind?: CompletionItemKind);
  }

  export class CodeActionKind {
    static readonly QuickFix: CodeActionKind;
    readonly value: string;
    contains?(other: CodeActionKind): boolean;
  }

  export class WorkspaceEdit {
    replace(uri: Uri, range: Range, newText: string): void;
  }

  export class CodeAction {
    title: string;
    kind?: CodeActionKind;
    diagnostics?: Diagnostic[];
    isPreferred?: boolean;
    edit?: WorkspaceEdit;
    constructor(title: string, kind?: CodeActionKind);
  }

  export interface TextDocument {
    readonly uri: Uri;
    readonly languageId: string;
    readonly version: number;
    getText(): string;
  }

  export interface TextDocumentChangeEvent {
    readonly document: TextDocument;
    readonly contentChanges?: ReadonlyArray<unknown>;
  }

  export interface CodeActionContext {
    readonly diagnostics: ReadonlyArray<Diagnostic>;
    readonly only?: CodeActionKind;
  }

  export interface ConfigurationChangeEvent {
    affectsConfiguration(section: string): boolean;
  }

  export interface WorkspaceConfiguration {
    get<T>(section: string, defaultValue: T): T;
  }

  export namespace workspace {
    export const textDocuments: ReadonlyArray<TextDocument>;
    export function getConfiguration(section?: string): WorkspaceConfiguration;
    export function onDidChangeConfiguration(
      listener: (ev: ConfigurationChangeEvent) => unknown,
    ): Disposable;
    export function onDidOpenTextDocument(listener: (doc: TextDocument) => unknown): Disposable;
    export function onDidChangeTextDocument(listener: (ev: TextDocumentChangeEvent) => unknown): Disposable;
    export function onDidSaveTextDocument(listener: (doc: TextDocument) => unknown): Disposable;
    export function onDidCloseTextDocument(listener: (doc: TextDocument) => unknown): Disposable;
  }

  export namespace languages {
    export function createDiagnosticCollection(name?: string): DiagnosticCollection;
    export function registerHoverProvider(
      selector: string,
      provider: { provideHover(doc: TextDocument, pos: Position): Hover | null },
    ): Disposable;
    export function registerCompletionItemProvider(
      selector: string,
      provider: { provideCompletionItems(doc: TextDocument, pos: Position): CompletionItem[] },
      ...triggerCharacters: string[]
    ): Disposable;
    export function registerDefinitionProvider(
      selector: string,
      provider: { provideDefinition(doc: TextDocument, pos: Position): Location | null },
    ): Disposable;
    export function registerCodeActionsProvider(
      selector: string,
      provider: {
        provideCodeActions(
          doc: TextDocument,
          range: Range,
          context: CodeActionContext,
        ): CodeAction[];
      },
      metadata?: { readonly providedCodeActionKinds?: ReadonlyArray<CodeActionKind> },
    ): Disposable;
  }
}
