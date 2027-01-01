/**
 * Zero-dependency JSON-RPC 2.0 / LSP 3.17 message framing and dispatcher
 * (`tools/lsp/src/protocol.ts`).
 *
 * Implements standard `Content-Length` framing over byte streams, full +
 * incremental document synchronization, hover, completion, go-to-definition,
 * range-filtered codeAction, clean shutdown/exit lifecycle, and spec-compliant
 * JSON-RPC error codes (`-32700`, `-32600`, `-32601 MethodNotFound`, `-32602`).
 */

import {
  LatticeLogLanguageService,
  type LspDiagnostic,
} from "./service.js";
import type {
  LspPosition,
  LspRange,
  LspTextDocumentContentChangeEvent,
} from "./utf16.js";

export const JSONRPC_PARSE_ERROR = -32700;
export const JSONRPC_INVALID_REQUEST = -32600;
export const JSONRPC_METHOD_NOT_FOUND = -32601;
export const JSONRPC_INVALID_PARAMS = -32602;
export const JSONRPC_INTERNAL_ERROR = -32603;

const MAX_CONTENT_LENGTH = 16 * 1024 * 1024; // 16 MiB
const MAX_HEADER_BYTES = 16 * 1024; // 16 KiB

export interface JsonRpcMessage {
  readonly jsonrpc?: string;
  readonly id?: number | string | null;
  readonly method?: string;
  readonly params?: unknown;
  readonly result?: unknown;
  readonly error?: {
    readonly code: number;
    readonly message: string;
    readonly data?: unknown;
  };
}

export interface LspServerOptions {
  readonly serverVersion: string;
  readonly sendMessage: (msg: JsonRpcMessage) => void;
  readonly onExit?: (exitCode: number) => void;
}

function isObjectRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === "object" && v !== null && !Array.isArray(v);
}

function parsePosition(v: unknown): LspPosition | null {
  if (!isObjectRecord(v)) return null;
  const { line, character } = v;
  if (
    typeof line !== "number" ||
    !Number.isInteger(line) ||
    line < 0 ||
    typeof character !== "number" ||
    !Number.isInteger(character) ||
    character < 0
  ) {
    return null;
  }
  return { line, character };
}

function parseRange(v: unknown): LspRange | null {
  if (!isObjectRecord(v)) return null;
  const start = parsePosition(v.start);
  const end = parsePosition(v.end);
  if (!start || !end) return null;
  return { start, end };
}

function parseContentChanges(
  v: unknown,
): LspTextDocumentContentChangeEvent[] | null {
  if (!Array.isArray(v)) return null;
  const out: LspTextDocumentContentChangeEvent[] = [];
  for (const item of v) {
    if (!isObjectRecord(item) || typeof item.text !== "string") return null;
    if (item.range !== undefined) {
      const range = parseRange(item.range);
      if (!range) return null;
      out.push({ range, text: item.text });
    } else {
      out.push({ text: item.text });
    }
  }
  return out;
}

function parseContextDiagnostics(v: unknown): LspDiagnostic[] | undefined {
  if (!Array.isArray(v)) return undefined;
  const out: LspDiagnostic[] = [];
  for (const item of v) {
    if (!isObjectRecord(item)) continue;
    const range = parseRange(item.range);
    if (!range || typeof item.message !== "string") continue;
    out.push({
      range,
      severity: 1,
      code: item.code !== undefined ? String(item.code) : "",
      source: "latticelog",
      message: item.message,
    });
  }
  return out;
}

function parseContextOnly(v: unknown): string[] | undefined {
  if (!Array.isArray(v)) return undefined;
  const out: string[] = [];
  for (const item of v) {
    if (typeof item === "string") {
      out.push(item);
    }
  }
  return out;
}

export class LspProtocolDispatcher {
  private shutdownRequested = false;

  constructor(
    private readonly service: LatticeLogLanguageService,
    private readonly opts: LspServerOptions,
  ) {}

  get isShutdownRequested(): boolean {
    return this.shutdownRequested;
  }

  private sendResult(id: number | string | null, result: unknown): void {
    this.opts.sendMessage({ jsonrpc: "2.0", id, result });
  }

  private sendError(
    id: number | string | null,
    code: number,
    message: string,
  ): void {
    this.opts.sendMessage({
      jsonrpc: "2.0",
      id,
      error: { code, message },
    });
  }

  private publishDiagnostics(
    uri: string,
    diagnostics: ReadonlyArray<LspDiagnostic>,
  ): void {
    this.opts.sendMessage({
      jsonrpc: "2.0",
      method: "textDocument/publishDiagnostics",
      params: { uri, diagnostics },
    });
  }

  handleMessage(raw: unknown): void {
    if (!isObjectRecord(raw)) {
      this.sendError(null, JSONRPC_INVALID_REQUEST, "JSON-RPC message must be an object");
      return;
    }
    const hasId = Object.prototype.hasOwnProperty.call(raw, "id") && raw.id !== undefined;
    const id = hasId ? (raw.id as number | string | null) : undefined;
    if (raw.jsonrpc !== "2.0") {
      this.sendError(id ?? null, JSONRPC_INVALID_REQUEST, 'JSON-RPC message requires `"jsonrpc": "2.0"`');
      return;
    }
    if (typeof raw.method !== "string") {
      // Silently ignore valid JSON-RPC responses from the client (`result` or `error` with `id`)
      const isResponse =
        hasId &&
        (Object.prototype.hasOwnProperty.call(raw, "result") ||
          Object.prototype.hasOwnProperty.call(raw, "error"));
      if (isResponse) {
        return;
      }
      this.sendError(id ?? null, JSONRPC_INVALID_REQUEST, "Missing string `method`");
      return;
    }
    const method = raw.method;
    const params = raw.params;

    if (method === "exit") {
      this.opts.onExit?.(this.shutdownRequested ? 0 : 1);
      return;
    }

    if (this.shutdownRequested) {
      if (hasId) {
        this.sendError(id ?? null, JSONRPC_INVALID_REQUEST, "Server is shutting down");
      }
      return;
    }

    try {
      switch (method) {
        case "initialize": {
          if (hasId) {
            this.sendResult(id ?? null, {
              capabilities: {
                positionEncoding: "utf-16",
                textDocumentSync: {
                  openClose: true,
                  change: 2, // Incremental
                  save: { includeText: true },
                },
                hoverProvider: true,
                completionProvider: {
                  triggerCharacters: [":", "("],
                },
                definitionProvider: true,
                codeActionProvider: {
                  codeActionKinds: ["quickfix"],
                },
              },
              serverInfo: {
                name: "latticelog-lsp",
                version: this.opts.serverVersion,
              },
            });
          }
          return;
        }
        case "initialized":
        case "$/cancelRequest":
        case "$/setTrace":
          return;
        case "shutdown": {
          this.shutdownRequested = true;
          if (hasId) {
            this.sendResult(id ?? null, null);
          }
          return;
        }
        case "textDocument/didOpen": {
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            if (hasId) this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "Invalid didOpen params");
            return;
          }
          const td = params.textDocument;
          if (typeof td.uri !== "string" || typeof td.text !== "string") {
            if (hasId) this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "didOpen requires uri and text");
            return;
          }
          const ver = typeof td.version === "number" ? td.version : 1;
          const diags = this.service.openDocument(td.uri, td.text, ver);
          this.publishDiagnostics(td.uri, diags);
          return;
        }
        case "textDocument/didChange": {
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            if (hasId) this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "Invalid didChange params");
            return;
          }
          const td = params.textDocument;
          const changes = parseContentChanges(params.contentChanges);
          if (typeof td.uri !== "string" || !changes) {
            if (hasId) this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "didChange requires uri and contentChanges");
            return;
          }
          const ver = typeof td.version === "number" ? td.version : undefined;
          const diags = this.service.changeDocument(td.uri, changes, ver);
          this.publishDiagnostics(td.uri, diags);
          return;
        }
        case "textDocument/didSave": {
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            return;
          }
          const td = params.textDocument;
          if (typeof td.uri !== "string") return;
          const text = typeof params.text === "string" ? params.text : undefined;
          const diags = this.service.saveDocument(td.uri, text);
          this.publishDiagnostics(td.uri, diags);
          return;
        }
        case "textDocument/didClose": {
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            return;
          }
          const td = params.textDocument;
          if (typeof td.uri !== "string") return;
          this.service.closeDocument(td.uri);
          this.publishDiagnostics(td.uri, []);
          return;
        }
        case "textDocument/hover": {
          if (!hasId) return;
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "Invalid hover params");
            return;
          }
          const uri = params.textDocument.uri;
          const pos = parsePosition(params.position);
          if (typeof uri !== "string" || !pos) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "hover requires textDocument.uri and position");
            return;
          }
          this.sendResult(id ?? null, this.service.hover(uri, pos));
          return;
        }
        case "textDocument/completion": {
          if (!hasId) return;
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "Invalid completion params");
            return;
          }
          const uri = params.textDocument.uri;
          const pos = parsePosition(params.position);
          if (typeof uri !== "string" || !pos) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "completion requires textDocument.uri and position");
            return;
          }
          this.sendResult(id ?? null, this.service.completion(uri, pos));
          return;
        }
        case "textDocument/definition": {
          if (!hasId) return;
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "Invalid definition params");
            return;
          }
          const uri = params.textDocument.uri;
          const pos = parsePosition(params.position);
          if (typeof uri !== "string" || !pos) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "definition requires textDocument.uri and position");
            return;
          }
          this.sendResult(id ?? null, this.service.definition(uri, pos));
          return;
        }
        case "textDocument/codeAction": {
          if (!hasId) return;
          if (!isObjectRecord(params) || !isObjectRecord(params.textDocument)) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "Invalid codeAction params");
            return;
          }
          const uri = params.textDocument.uri;
          const range = parseRange(params.range);
          if (typeof uri !== "string" || !range) {
            this.sendError(id ?? null, JSONRPC_INVALID_PARAMS, "codeAction requires textDocument.uri and range");
            return;
          }
          const ctxDiags = isObjectRecord(params.context)
            ? parseContextDiagnostics(params.context.diagnostics)
            : undefined;
          const only = isObjectRecord(params.context)
            ? parseContextOnly(params.context.only)
            : undefined;
          this.sendResult(
            id ?? null,
            this.service.codeActions(uri, range, ctxDiags, only),
          );
          return;
        }
        default: {
          // JSON-RPC 2.0: requests get -32601 MethodNotFound; unknown notifications are silently ignored
          if (hasId) {
            this.sendError(
              id ?? null,
              JSONRPC_METHOD_NOT_FOUND,
              `Method not found: ${method}`,
            );
          }
          return;
        }
      }
    } catch (err) {
      if (hasId) {
        this.sendError(
          id ?? null,
          JSONRPC_INTERNAL_ERROR,
          err instanceof Error ? err.message : String(err),
        );
      }
    }
  }
}

interface TextEncoderLike {
  encode(input?: string): Uint8Array;
}

interface TextDecoderLike {
  decode(input?: Uint8Array): string;
}

function createTextEncoder(): TextEncoderLike {
  const Ctor = (
    globalThis as unknown as { TextEncoder: new () => TextEncoderLike }
  ).TextEncoder;
  return new Ctor();
}

function createTextDecoder(): TextDecoderLike {
  const Ctor = (
    globalThis as unknown as { TextDecoder: new (encoding?: string) => TextDecoderLike }
  ).TextDecoder;
  return new Ctor("utf-8");
}

const sharedEncoder = createTextEncoder();

/** Encodes a JSON-RPC message with exact UTF-8 byte `Content-Length` header. */
export function encodeLspFrame(msg: JsonRpcMessage): Uint8Array {
  const body = sharedEncoder.encode(JSON.stringify(msg));
  const header = sharedEncoder.encode(`Content-Length: ${body.byteLength}\r\n\r\n`);
  const frame = new Uint8Array(header.byteLength + body.byteLength);
  frame.set(header, 0);
  frame.set(body, header.byteLength);
  return frame;
}

/** Incremental byte-accurate `Content-Length` LSP frame parser with header & body DoS caps. */
export class LspFrameParser {
  private buf: Uint8Array = new Uint8Array(0);
  private skipBytes = 0;
  private readonly decoder = createTextDecoder();

  constructor(
    private readonly onMessage: (msg: unknown) => void,
    private readonly onParseError: (code: number, message: string) => void,
  ) {}

  feed(chunk: Uint8Array): void {
    let incoming = chunk;
    if (this.skipBytes > 0) {
      if (incoming.byteLength <= this.skipBytes) {
        this.skipBytes -= incoming.byteLength;
        return;
      }
      incoming = incoming.subarray(this.skipBytes);
      this.skipBytes = 0;
    }

    const combined = new Uint8Array(this.buf.byteLength + incoming.byteLength);
    combined.set(this.buf, 0);
    combined.set(incoming, this.buf.byteLength);
    this.buf = combined;

    while (true) {
      if (this.skipBytes > 0) {
        if (this.buf.byteLength <= this.skipBytes) {
          this.skipBytes -= this.buf.byteLength;
          this.buf = new Uint8Array(0);
          return;
        }
        this.buf = this.buf.subarray(this.skipBytes);
        this.skipBytes = 0;
      }

      const sep = this.findHeaderEnd();
      if (sep < 0) {
        if (this.buf.byteLength > MAX_HEADER_BYTES) {
          this.buf = new Uint8Array(0);
          this.onParseError(
            JSONRPC_INVALID_REQUEST,
            `Header block exceeds ${MAX_HEADER_BYTES} bytes`,
          );
        }
        return;
      }

      if (sep > MAX_HEADER_BYTES) {
        this.buf = this.buf.subarray(sep + 4);
        this.onParseError(
          JSONRPC_INVALID_REQUEST,
          `Header block exceeds ${MAX_HEADER_BYTES} bytes`,
        );
        continue;
      }

      const headerText = this.decoder.decode(this.buf.subarray(0, sep));
      let contentLength = -1;
      let seenContentLength = false;
      let malformedHeader = false;
      for (const rawLine of headerText.split("\r\n")) {
        const colon = rawLine.indexOf(":");
        if (colon < 0) {
          malformedHeader = true;
          continue;
        }
        const name = rawLine.slice(0, colon).trim().toLowerCase();
        if (name === "content-length") {
          const valStr = rawLine.slice(colon + 1).trim();
          if (seenContentLength || !/^\d+$/.test(valStr)) {
            malformedHeader = true;
          } else {
            seenContentLength = true;
            contentLength = Number.parseInt(valStr, 10);
            if (!Number.isSafeInteger(contentLength) || contentLength < 0) {
              malformedHeader = true;
            }
          }
        }
      }

      if (malformedHeader || !seenContentLength || contentLength < 0) {
        this.buf = this.buf.subarray(sep + 4);
        this.onParseError(
          JSONRPC_INVALID_REQUEST,
          "Invalid or duplicate Content-Length header",
        );
        continue;
      }

      if (contentLength > MAX_CONTENT_LENGTH) {
        // Drain the oversized body bytes cleanly so subsequent frames never desync
        this.buf = this.buf.subarray(sep + 4);
        this.skipBytes = contentLength;
        this.onParseError(
          JSONRPC_INVALID_REQUEST,
          `Oversized Content-Length (${contentLength} > ${MAX_CONTENT_LENGTH})`,
        );
        continue;
      }

      const totalLen = sep + 4 + contentLength;
      if (this.buf.byteLength < totalLen) {
        return; // Wait for remaining body bytes
      }

      const bodyBytes = this.buf.subarray(sep + 4, totalLen);
      this.buf =
        totalLen === this.buf.byteLength
          ? new Uint8Array(0)
          : this.buf.subarray(totalLen);

      let parsed: unknown;
      try {
        parsed = JSON.parse(this.decoder.decode(bodyBytes));
      } catch (err) {
        this.onParseError(
          JSONRPC_PARSE_ERROR,
          `JSON parse error: ${err instanceof Error ? err.message : String(err)}`,
        );
        continue;
      }
      this.onMessage(parsed);
    }
  }

  private findHeaderEnd(): number {
    const b = this.buf;
    for (let i = 0; i + 3 < b.byteLength; i += 1) {
      if (
        b[i] === 0x0d &&
        b[i + 1] === 0x0a &&
        b[i + 2] === 0x0d &&
        b[i + 3] === 0x0a
      ) {
        return i;
      }
    }
    return -1;
  }
}
