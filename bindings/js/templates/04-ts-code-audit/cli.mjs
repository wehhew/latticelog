#!/usr/bin/env node
/**
 * Runnable CLI for Template 04 (TypeScript Architecture & Taint Audit) with SARIF 2.1.0 output.
 *
 * Example GitHub Actions integration:
 * ```yaml
 * - name: Run LatticeLog TS Code Audit
 *   run: node bindings/js/templates/04-ts-code-audit/cli.mjs \
 *     --dir src --tsconfig tsconfig.json --sarif ts-audit.sarif
 * - name: Upload SARIF to GitHub Code Scanning
 *   if: always()
 *   uses: github/codeql-action/upload-sarif@v3
 *   with:
 *     sarif_file: ts-audit.sarif
 * ```
 */

import fs from "node:fs";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";

import { serializeSarifReport } from "../../dist/sarif.js";
import {
  auditTypeScriptArchitecture,
  auditTypeScriptTaint,
  buildTsAuditSarifReport,
} from "./index.mjs";

function parseArgs(argv) {
  const opts = {
    dir: null,
    root: null,
    tsconfig: null,
    mode: "all",
    sarif: null,
    includeRawProofDag: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--dir" && argv[i + 1]) opts.dir = argv[++i];
    else if (a === "--root" && argv[i + 1]) opts.root = argv[++i];
    else if (a === "--tsconfig" && argv[i + 1]) opts.tsconfig = argv[++i];
    else if (a === "--mode" && argv[i + 1]) opts.mode = argv[++i];
    else if (a === "--sarif" && argv[i + 1]) opts.sarif = argv[++i];
    else if (a === "--include-raw-proof-dag") opts.includeRawProofDag = true;
    else {
      throw new Error(`Unknown or incomplete argument: ${a}`);
    }
  }
  if (!opts.dir) {
    throw new Error("Specify --dir <directory-with-ts-files>");
  }
  if (!["arch", "taint", "all"].includes(opts.mode)) {
    throw new Error(`Invalid --mode ${opts.mode} (expected arch | taint | all)`);
  }
  return opts;
}

function isInsideOrEqual(parentDir, childDir) {
  const rel = path.relative(parentDir, childDir);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

function resolveBaseRoot(absDir, opts) {
  if (opts.root) return path.resolve(opts.root);
  if (opts.tsconfig) {
    const tsDir = path.dirname(path.resolve(opts.tsconfig));
    if (isInsideOrEqual(tsDir, absDir)) return tsDir;
  }
  const cwd = path.resolve(process.cwd());
  if (absDir !== cwd && isInsideOrEqual(cwd, absDir)) {
    return cwd;
  }
  return absDir;
}

function collectTsFiles(scanDir, baseRoot) {
  const files = {};
  const absScan = path.resolve(scanDir);
  const absBase = path.resolve(baseRoot);
  function walk(cur) {
    for (const ent of fs.readdirSync(cur, { withFileTypes: true })) {
      if (ent.name === "node_modules" || ent.name === "dist" || ent.name.startsWith(".")) {
        continue;
      }
      const full = path.join(cur, ent.name);
      if (ent.isDirectory()) {
        walk(full);
      } else if (/\.(?:ts|tsx|mts|js|mjs|jsx)$/.test(ent.name)) {
        const rel = path.relative(absBase, full).replace(/\\/g, "/");
        files[rel] = fs.readFileSync(full, "utf8");
      }
    }
  }
  walk(absScan);
  return files;
}

export function runTsAuditCli(argv) {
  const opts = parseArgs(argv);
  const absDir = path.resolve(opts.dir);
  const baseRoot = resolveBaseRoot(absDir, opts);
  const files = collectTsFiles(absDir, baseRoot);
  const tsconfigText = opts.tsconfig ? fs.readFileSync(opts.tsconfig, "utf8") : "{}";

  const archReport =
    opts.mode === "arch" || opts.mode === "all"
      ? auditTypeScriptArchitecture({ files, tsconfigText })
      : null;

  const taintResult =
    opts.mode === "taint" || opts.mode === "all"
      ? auditTypeScriptTaint(files)
      : null;

  try {
    const sarif = buildTsAuditSarifReport({
      archReport,
      taintResult,
      includeRawProofDag: opts.includeRawProofDag,
    });
    if (opts.sarif) {
      fs.mkdirSync(path.dirname(path.resolve(opts.sarif)), { recursive: true });
      fs.writeFileSync(opts.sarif, serializeSarifReport(sarif), "utf8");
    }
    const findingsCount = sarif.runs[0].results.length;
    return findingsCount === 0 ? 0 : 1;
  } finally {
    if (taintResult) taintResult.dispose();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  try {
    process.exitCode = runTsAuditCli(process.argv.slice(2));
  } catch (err) {
    console.error(err instanceof Error ? err.message : String(err));
    process.exitCode = 2;
  }
}
