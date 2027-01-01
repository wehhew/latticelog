/**
 * Standalone zero-dependency stdio JSON-RPC 2.0 Language Server for LatticeLog.
 *
 * Powered in-process by `@latticelog/core` (`validateProgramDiagnostics`).
 */

import { validateProgramDiagnostics, version } from "@latticelog/core";
import {
  type JsonRpcMessage,
  LspFrameParser,
  LspProtocolDispatcher,
  encodeLspFrame,
} from "./protocol.js";
import { LatticeLogLanguageService } from "./service.js";

interface NodeStdioProcess {
  readonly stdin: {
    on(event: "data", cb: (chunk: Uint8Array) => void): void;
    on(event: "end", cb: () => void): void;
    resume(): void;
  };
  readonly stdout: {
    write(chunk: Uint8Array): boolean;
  };
  exit(code?: number): never;
}

export function startStdioServer(): void {
  const proc = (globalThis as unknown as { process: NodeStdioProcess }).process;
  const service = new LatticeLogLanguageService(validateProgramDiagnostics);
  const sendMessage = (msg: JsonRpcMessage): void => {
    proc.stdout.write(encodeLspFrame(msg));
  };
  const dispatcher = new LspProtocolDispatcher(service, {
    serverVersion: version(),
    sendMessage,
    onExit: (code) => {
      proc.exit(code);
    },
  });
  const parser = new LspFrameParser(
    (msg) => dispatcher.handleMessage(msg),
    (code, message) => {
      sendMessage({ jsonrpc: "2.0", id: null, error: { code, message } });
    },
  );

  proc.stdin.on("data", (chunk: Uint8Array) => {
    parser.feed(chunk);
  });
  proc.stdin.on("end", () => {
    proc.exit(dispatcher.isShutdownRequested ? 0 : 1);
  });
  proc.stdin.resume();
}

startStdioServer();
