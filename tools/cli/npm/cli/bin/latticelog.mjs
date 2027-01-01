#!/usr/bin/env node
/**
 * Thin launcher for `@latticelog/cli`.
 *
 * Resolves the prebuilt native platform binary from optionalDependencies
 * (`@latticelog/cli-{linux-x64,linux-arm64,darwin-arm64,win32-x64}`) or an
 * explicit `LATTICELOG_CLI_BIN` override and forwards stdio & exit code cleanly.
 */

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";

const PLATFORM_PACKAGES = Object.freeze({
  "linux:x64": { pkg: "@latticelog/cli-linux-x64", bin: "bin/latticelog" },
  "linux:arm64": { pkg: "@latticelog/cli-linux-arm64", bin: "bin/latticelog" },
  "darwin:arm64": { pkg: "@latticelog/cli-darwin-arm64", bin: "bin/latticelog" },
  "win32:x64": { pkg: "@latticelog/cli-win32-x64", bin: "bin/latticelog.exe" },
});

function resolveBinary() {
  const override = process.env.LATTICELOG_CLI_BIN?.trim();
  if (override && override.length > 0) {
    if (!fs.existsSync(override)) {
      throw new Error(`LATTICELOG_CLI_BIN does not exist: ${override}`);
    }
    return override;
  }
  const key = `${process.platform}:${process.arch}`;
  const entry = PLATFORM_PACKAGES[key];
  if (!entry) {
    throw new Error(
      `Unsupported platform ${process.platform}-${process.arch}. ` +
        `Supported prebuilt targets: linux-x64, linux-arm64, darwin-arm64, win32-x64. ` +
        `You can also run via MoonBit: \`moon -C tools/cli run --target native .\`.`,
    );
  }
  const req = createRequire(import.meta.url);
  let pkgJsonPath;
  try {
    pkgJsonPath = req.resolve(`${entry.pkg}/package.json`);
  } catch {
    throw new Error(
      `Optional native binary package \`${entry.pkg}\` is not installed. ` +
        `Reinstall without --omit=optional or download the binary from GitHub Releases.`,
    );
  }
  const binPath = path.join(path.dirname(pkgJsonPath), entry.bin);
  if (!fs.existsSync(binPath)) {
    throw new Error(`Expected native binary missing at ${binPath}`);
  }
  return binPath;
}

let binPath;
try {
  binPath = resolveBinary();
} catch (err) {
  process.stderr.write(`latticelog: ${err instanceof Error ? err.message : String(err)}\n`);
  process.exit(1);
}

const res = spawnSync(binPath, process.argv.slice(2), { stdio: "inherit" });
if (res.error) {
  process.stderr.write(`latticelog: failed to execute ${binPath}: ${res.error.message}\n`);
  process.exit(1);
}
if (res.signal) {
  process.kill(process.pid, res.signal);
}
process.exit(res.status ?? 1);
