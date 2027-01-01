#!/usr/bin/env node
/**
 * Stages the 4 platform-specific `@latticelog/cli-<platform>` packages and the
 * meta `@latticelog/cli` launcher package from prebuilt native binaries.
 *
 * Strictly supports 4 native release platforms:
 *   linux-x64, linux-arm64, darwin-arm64, win32-x64
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const TEMPLATE_DIR = path.join(REPO_ROOT, "tools", "cli", "npm", "cli");

export const CLI_PLATFORMS = Object.freeze([
  { id: "linux-x64", os: ["linux"], cpu: ["x64"], bin: "latticelog" },
  { id: "linux-arm64", os: ["linux"], cpu: ["arm64"], bin: "latticelog" },
  { id: "darwin-arm64", os: ["darwin"], cpu: ["arm64"], bin: "latticelog" },
  { id: "win32-x64", os: ["win32"], cpu: ["x64"], bin: "latticelog.exe" },
]);

function parseArgs(argv) {
  const opts = { version: "", binariesDir: "", outDir: "", checkOnly: false };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--version" && i + 1 < argv.length) {
      opts.version = argv[++i];
    } else if (a === "--binaries-dir" && i + 1 < argv.length) {
      opts.binariesDir = argv[++i];
    } else if (a === "--out-dir" && i + 1 < argv.length) {
      opts.outDir = argv[++i];
    } else if (a === "--check") {
      opts.checkOnly = true;
    } else {
      throw new Error(`Unknown argument: ${a}`);
    }
  }
  return opts;
}

function readCoreVersion() {
  const text = fs.readFileSync(path.join(REPO_ROOT, "datalog", "moon.mod"), "utf8");
  const m = text.match(/^version\s*=\s*"([^"]+)"/m);
  if (!m) throw new Error("Failed to read version from datalog/moon.mod");
  return m[1];
}

function validateLauncherManifest(expectedVer) {
  const pkg = JSON.parse(
    fs.readFileSync(path.join(TEMPLATE_DIR, "package.json"), "utf8"),
  );
  if (pkg.name !== "@latticelog/cli") {
    throw new Error(`Unexpected package name: ${pkg.name}`);
  }
  if (pkg.version !== expectedVer) {
    throw new Error(
      `tools/cli/npm/cli/package.json version (${pkg.version}) != expected (${expectedVer})`,
    );
  }
  const opt = pkg.optionalDependencies || {};
  const expectedKeys = CLI_PLATFORMS.map((p) => `@latticelog/cli-${p.id}`);
  if (Object.keys(opt).length !== expectedKeys.length) {
    throw new Error(
      `optionalDependencies count (${Object.keys(opt).length}) != ${expectedKeys.length}`,
    );
  }
  for (const key of expectedKeys) {
    if (opt[key] !== expectedVer) {
      throw new Error(`optionalDependencies[${key}] (${opt[key]}) != ${expectedVer}`);
    }
  }
  return pkg;
}

function stagePackages(version, binariesDir, outDir) {
  const metaPkg = validateLauncherManifest(version);
  fs.rmSync(outDir, { recursive: true, force: true });
  fs.mkdirSync(outDir, { recursive: true });
  const licensePath = path.join(REPO_ROOT, "LICENSE");

  for (const plat of CLI_PLATFORMS) {
    const srcBin = path.join(binariesDir, plat.id, plat.bin);
    if (!fs.existsSync(srcBin)) {
      throw new Error(`Missing native binary for ${plat.id}: ${srcBin}`);
    }
    const pkgDir = path.join(outDir, `cli-${plat.id}`);
    const binDir = path.join(pkgDir, "bin");
    fs.mkdirSync(binDir, { recursive: true });
    const dstBin = path.join(binDir, plat.bin);
    fs.copyFileSync(srcBin, dstBin);
    if (plat.id !== "win32-x64") {
      fs.chmodSync(dstBin, 0o755);
    }
    if (fs.existsSync(licensePath)) {
      fs.copyFileSync(licensePath, path.join(pkgDir, "LICENSE"));
    }
    const platPkg = {
      name: `@latticelog/cli-${plat.id}`,
      version,
      description: `Prebuilt ${plat.id} native binary for @latticelog/cli`,
      license: "Apache-2.0",
      os: plat.os,
      cpu: plat.cpu,
      files: ["bin/", "LICENSE"],
      repository: metaPkg.repository,
    };
    fs.writeFileSync(
      path.join(pkgDir, "package.json"),
      JSON.stringify(platPkg, null, 2) + "\n",
      "utf8",
    );
  }

  // Stage meta launcher package
  const metaOut = path.join(outDir, "cli");
  fs.mkdirSync(path.join(metaOut, "bin"), { recursive: true });
  fs.copyFileSync(
    path.join(TEMPLATE_DIR, "package.json"),
    path.join(metaOut, "package.json"),
  );
  fs.copyFileSync(
    path.join(TEMPLATE_DIR, "README.md"),
    path.join(metaOut, "README.md"),
  );
  fs.copyFileSync(
    path.join(TEMPLATE_DIR, "bin", "latticelog.mjs"),
    path.join(metaOut, "bin", "latticelog.mjs"),
  );
  fs.chmodSync(path.join(metaOut, "bin", "latticelog.mjs"), 0o755);
  if (fs.existsSync(licensePath)) {
    fs.copyFileSync(licensePath, path.join(metaOut, "LICENSE"));
  }
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const version = opts.version || readCoreVersion();
  if (opts.checkOnly) {
    validateLauncherManifest(version);
    console.log(
      `[OK] @latticelog/cli launcher manifest valid (version=${version}, platforms=${CLI_PLATFORMS.map((p) => p.id).join(", ")})`,
    );
    return;
  }
  if (!opts.binariesDir || !opts.outDir) {
    throw new Error(
      "Usage: node scripts/package_npm_cli.mjs [--check] | [--version <ver>] --binaries-dir <dir> --out-dir <dir>",
    );
  }
  stagePackages(version, path.resolve(opts.binariesDir), path.resolve(opts.outDir));
  console.log(
    `[OK] Staged 5 @latticelog/cli npm packages (4 platform + 1 meta) for v${version} in ${opts.outDir}`,
  );
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
