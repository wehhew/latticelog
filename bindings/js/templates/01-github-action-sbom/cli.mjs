#!/usr/bin/env node
/**
 * Runnable CLI for Template 01 (SBOM Policy Gate) with OASIS SARIF 2.1.0 output.
 *
 * Example GitHub Actions integration:
 * ```yaml
 * - name: Run LatticeLog SBOM Gate
 *   run: node bindings/js/templates/01-github-action-sbom/cli.mjs \
 *     --lockfile package-lock.json --advisories osv.json --sarif sbom.sarif
 * - name: Upload SARIF to GitHub Code Scanning
 *   if: always()
 *   uses: github/codeql-action/upload-sarif@v3
 *   with:
 *     sarif_file: sbom.sarif
 * ```
 */

import fs from "node:fs";
import path from "node:path";
import process from "node:process";
import { pathToFileURL } from "node:url";

import { serializeSarifReport } from "../../dist/sarif.js";
import {
  buildSbomSarifReport,
  collectSbomReport,
  createSbomGateEngine,
  extractCycloneDxLocations,
  extractNpmLockfileLocations,
  renderGitHubStepSummary,
} from "./index.mjs";

function parseArgs(argv) {
  const opts = {
    lockfile: null,
    cyclonedx: null,
    advisories: null,
    vex: null,
    sarif: null,
    summary: null,
    includeRawProofDag: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--lockfile" && argv[i + 1]) opts.lockfile = argv[++i];
    else if (a === "--cyclonedx" && argv[i + 1]) opts.cyclonedx = argv[++i];
    else if (a === "--advisories" && argv[i + 1]) opts.advisories = argv[++i];
    else if (a === "--vex" && argv[i + 1]) opts.vex = argv[++i];
    else if (a === "--sarif" && argv[i + 1]) opts.sarif = argv[++i];
    else if (a === "--summary" && argv[i + 1]) opts.summary = argv[++i];
    else if (a === "--include-raw-proof-dag") opts.includeRawProofDag = true;
    else {
      throw new Error(`Unknown or incomplete argument: ${a}`);
    }
  }
  if (!opts.lockfile && !opts.cyclonedx) {
    throw new Error("Specify --lockfile <package-lock.json> or --cyclonedx <sbom.cdx.json>");
  }
  return opts;
}

export function runSbomCli(argv) {
  const opts = parseArgs(argv);
  const rawLock = opts.lockfile ? fs.readFileSync(opts.lockfile, "utf8") : null;
  const npmLockfile = rawLock ? JSON.parse(rawLock) : undefined;
  const rawCdx = opts.cyclonedx ? fs.readFileSync(opts.cyclonedx, "utf8") : null;
  const cyclonedxBom = rawCdx ? JSON.parse(rawCdx) : undefined;
  const osvAdvisories = opts.advisories
    ? JSON.parse(fs.readFileSync(opts.advisories, "utf8"))
    : [];
  const vexExemptions = opts.vex
    ? JSON.parse(fs.readFileSync(opts.vex, "utf8"))
    : [];

  const eng = createSbomGateEngine({
    npmLockfile,
    cyclonedxBom,
    osvAdvisories,
    vexExemptions,
  });
  try {
    const report = collectSbomReport(eng);
    if (opts.sarif) {
      const manifestUri = opts.lockfile
        ? path.basename(opts.lockfile)
        : path.basename(opts.cyclonedx);
      const pkgLocations = npmLockfile
        ? extractNpmLockfileLocations(npmLockfile, { manifestUri })
        : extractCycloneDxLocations(cyclonedxBom, {
            manifestUri,
            rawBomText: rawCdx,
          });
      const sarif = buildSbomSarifReport(report, {
        manifestUri,
        pkgLocations,
        includeRawProofDag: opts.includeRawProofDag,
      });
      fs.mkdirSync(path.dirname(path.resolve(opts.sarif)), { recursive: true });
      fs.writeFileSync(opts.sarif, serializeSarifReport(sarif), "utf8");
    }
    if (opts.summary) {
      fs.mkdirSync(path.dirname(path.resolve(opts.summary)), { recursive: true });
      fs.writeFileSync(opts.summary, renderGitHubStepSummary(report) + "\n", "utf8");
    }
    return report.verdict === "PASS" ? 0 : 1;
  } finally {
    eng.dispose();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  try {
    process.exitCode = runSbomCli(process.argv.slice(2));
  } catch (err) {
    console.error(err instanceof Error ? err.message : String(err));
    process.exitCode = 2;
  }
}
