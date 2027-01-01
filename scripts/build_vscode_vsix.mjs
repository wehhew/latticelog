#!/usr/bin/env node
/**
 * Zero-dependency builder, strict typechecker, OPC `.vsix` packager, and E2E
 * verifier for `tools/lsp/` (`@latticelog/lsp`) and `editors/vscode/`.
 *
 * Usage:
 *   node scripts/build_vscode_vsix.mjs [--test] [--out-dir <path>]
 */

import { spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const JS_DIST = path.join(REPO_ROOT, "bindings", "js", "dist");
const LSP_DIR = path.join(REPO_ROOT, "tools", "lsp");
const VSCODE_DIR = path.join(REPO_ROOT, "editors", "vscode");

function runCmd(bin, args, cwd, extraEnv = {}) {
  const needsShell =
    process.platform === "win32" &&
    (/\.(cmd|bat)$/i.test(bin) || !path.isAbsolute(bin));
  const res = spawnSync(bin, args, {
    cwd,
    env: { ...process.env, ...extraEnv },
    stdio: "inherit",
    shell: needsShell,
  });
  if (res.error) throw res.error;
  if (res.status !== 0) {
    throw new Error(`Command failed (exit ${res.status}): ${bin} ${args.join(" ")}`);
  }
}

function resolveTool(name, envOverride, npxPkg) {
  if (envOverride && process.env[envOverride]) {
    const p = process.env[envOverride].trim();
    if (p && fs.existsSync(p)) return { bin: p, prefixArgs: [] };
  }
  const ext = process.platform === "win32" ? ".cmd" : "";
  const candidates = [];
  if (process.env.LATTICELOG_NPM_TOOLS_DIR) {
    candidates.push(
      path.join(process.env.LATTICELOG_NPM_TOOLS_DIR, "node_modules", ".bin", `${name}${ext}`),
    );
  }
  candidates.push(
    path.join(REPO_ROOT, "bindings", "js", "node_modules", ".bin", `${name}${ext}`),
    path.join(VSCODE_DIR, "node_modules", ".bin", `${name}${ext}`),
    path.join(os.tmpdir(), "latticelog-npm-tools", "node_modules", ".bin", `${name}${ext}`),
  );
  for (const c of candidates) {
    if (fs.existsSync(c)) return { bin: c, prefixArgs: [] };
  }
  // Check PATH before falling back to npx --yes
  const probe = spawnSync(`${name}${ext}`, ["--version"], {
    stdio: "ignore",
    shell: process.platform === "win32",
  });
  if (probe.status === 0) {
    return { bin: `${name}${ext}`, prefixArgs: [] };
  }
  return {
    bin: process.platform === "win32" ? "npx.cmd" : "npx",
    prefixArgs: ["--yes", npxPkg],
  };
}

function escapeXml(str) {
  return String(str)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

// IEEE 802.3 CRC32 table for pure-Node ZIP/VSIX packaging (zero external deps)
const CRC32_TABLE = (() => {
  const tbl = new Uint32Array(256);
  for (let i = 0; i < 256; i += 1) {
    let c = i;
    for (let k = 0; k < 8; k += 1) {
      c = (c & 1) !== 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    tbl[i] = c >>> 0;
  }
  return tbl;
})();

function crc32(buf) {
  let crc = 0xffffffff;
  for (let i = 0; i < buf.length; i += 1) {
    crc = CRC32_TABLE[(crc ^ buf[i]) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

/**
 * Deterministically builds a standard ZIP / OPC `.vsix` archive with fixed DOS
 * timestamps (reproducible SHA-256 across runs) and UTF-8 filename flags.
 */
function buildDeterministicZip(entries) {
  const localParts = [];
  const centralParts = [];
  let offset = 0;
  // Deterministic DOS timestamp: 2026-01-01 00:00:00
  const dosTime = 0x0000;
  const dosDate = 0x5c21;

  for (const entry of entries) {
    const nameBytes = Buffer.from(entry.name.replaceAll("\\", "/"), "utf8");
    const raw = Buffer.isBuffer(entry.data) ? entry.data : Buffer.from(entry.data, "utf8");
    const deflated = zlib.deflateRawSync(raw, { level: 9 });
    const useDeflate = deflated.length < raw.length;
    const payload = useDeflate ? deflated : raw;
    const method = useDeflate ? 8 : 0;
    const crc = crc32(raw);

    const local = Buffer.alloc(30 + nameBytes.length);
    local.writeUInt32LE(0x04034b50, 0); // local file header sig
    local.writeUInt16LE(20, 4); // version needed (2.0)
    local.writeUInt16LE(0x0800, 6); // general purpose bit 11 (UTF-8)
    local.writeUInt16LE(method, 8);
    local.writeUInt16LE(dosTime, 10);
    local.writeUInt16LE(dosDate, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(payload.length, 18);
    local.writeUInt32LE(raw.length, 22);
    local.writeUInt16LE(nameBytes.length, 26);
    local.writeUInt16LE(0, 28); // extra len
    nameBytes.copy(local, 30);

    localParts.push(local, payload);

    const central = Buffer.alloc(46 + nameBytes.length);
    central.writeUInt32LE(0x02014b50, 0); // central dir header sig
    central.writeUInt16LE(0x0314, 4); // version made by: Unix (3) + 2.0
    central.writeUInt16LE(20, 6); // version needed
    central.writeUInt16LE(0x0800, 8); // UTF-8
    central.writeUInt16LE(method, 10);
    central.writeUInt16LE(dosTime, 12);
    central.writeUInt16LE(dosDate, 14);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(payload.length, 20);
    central.writeUInt32LE(raw.length, 24);
    central.writeUInt16LE(nameBytes.length, 28);
    central.writeUInt16LE(0, 30); // extra len
    central.writeUInt16LE(0, 32); // comment len
    central.writeUInt16LE(0, 34); // disk start
    central.writeUInt16LE(0, 36); // internal attrs
    central.writeUInt32LE((0o100644 << 16) >>> 0, 38); // external attrs
    central.writeUInt32LE(offset, 42);
    nameBytes.copy(central, 46);
    centralParts.push(central);

    offset += local.length + payload.length;
  }

  const centralDir = Buffer.concat(centralParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0); // EOCD sig
  eocd.writeUInt16LE(0, 4); // disk num
  eocd.writeUInt16LE(0, 6); // start disk
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralDir.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20); // comment len

  return Buffer.concat([...localParts, centralDir, eocd]);
}

function buildContentTypesXml() {
  return (
    '<?xml version="1.0" encoding="utf-8"?>\n' +
    '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\n' +
    '  <Default Extension=".json" ContentType="application/json"/>\n' +
    '  <Default Extension=".cjs" ContentType="application/javascript"/>\n' +
    '  <Default Extension=".js" ContentType="application/javascript"/>\n' +
    '  <Default Extension=".md" ContentType="text/markdown"/>\n' +
    '  <Default Extension=".vsixmanifest" ContentType="text/xml"/>\n' +
    '  <Default Extension=".txt" ContentType="text/plain"/>\n' +
    "</Types>\n"
  );
}

function buildVsixManifestXml(pkg) {
  const categories = (pkg.categories ?? []).join(",");
  const keywords = pkg.keywords ?? [];
  if (keywords.length > 5) {
    throw new Error(
      `VS Code Marketplace allows at most 5 keywords in package.json (found ${keywords.length})`,
    );
  }
  const tags = keywords.join(",");
  const engine = pkg.engines?.vscode ?? "^1.80.0";
  const repoUrl = typeof pkg.repository === "string" ? pkg.repository : pkg.repository?.url ?? "";
  return (
    '<?xml version="1.0" encoding="utf-8"?>\n' +
    '<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011" xmlns:d="http://schemas.microsoft.com/developer/vsx-schema-design/2011">\n' +
    "  <Metadata>\n" +
    `    <Identity Language="en-US" Id="${escapeXml(pkg.name)}" Version="${escapeXml(pkg.version)}" Publisher="${escapeXml(pkg.publisher)}"/>\n` +
    `    <DisplayName>${escapeXml(pkg.displayName ?? pkg.name)}</DisplayName>\n` +
    `    <Description xml:space="preserve">${escapeXml(pkg.description ?? "")}</Description>\n` +
    `    <Tags>${escapeXml(tags)}</Tags>\n` +
    `    <Categories>${escapeXml(categories)}</Categories>\n` +
    "    <GalleryFlags>Public</GalleryFlags>\n" +
    "    <Properties>\n" +
    `      <Property Id="Microsoft.VisualStudio.Code.Engine" Value="${escapeXml(engine)}"/>\n` +
    '      <Property Id="Microsoft.VisualStudio.Code.ExtensionDependencies" Value=""/>\n' +
    '      <Property Id="Microsoft.VisualStudio.Code.ExtensionPack" Value=""/>\n' +
    (repoUrl
      ? `      <Property Id="Microsoft.VisualStudio.Services.Links.Source" Value="${escapeXml(repoUrl)}"/>\n` +
        `      <Property Id="Microsoft.VisualStudio.Services.Links.Repository" Value="${escapeXml(repoUrl)}"/>\n`
      : "") +
    "    </Properties>\n" +
    '    <License>extension/LICENSE.txt</License>\n' +
    "  </Metadata>\n" +
    "  <Installation>\n" +
    '    <InstallationTarget Id="Microsoft.VisualStudio.Code"/>\n' +
    "  </Installation>\n" +
    "  <Dependencies/>\n" +
    "  <Assets>\n" +
    '    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>\n' +
    '    <Asset Type="Microsoft.VisualStudio.Services.Content.Details" Path="extension/README.md" Addressable="true"/>\n' +
    '    <Asset Type="Microsoft.VisualStudio.Services.Content.License" Path="extension/LICENSE.txt" Addressable="true"/>\n' +
    "  </Assets>\n" +
    "</PackageManifest>\n"
  );
}

function main() {
  const args = process.argv.slice(2);
  let runTests = false;
  let outDir = path.join(VSCODE_DIR, "dist");

  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === "--test") {
      runTests = true;
    } else if (args[i] === "--out-dir" && args[i + 1]) {
      outDir = path.resolve(args[i + 1]);
      i += 1;
    } else {
      throw new Error(`Unknown option: ${args[i]}`);
    }
  }

  const esbuildTool = resolveTool("esbuild", "ESBUILD_BIN", "esbuild@0.28.2");
  const tscTool = resolveTool("tsc", "TSC_BIN", "typescript@5.9.3");

  // 1. Ensure @latticelog/core dist/ is built
  if (
    !fs.existsSync(path.join(JS_DIST, "index.js")) ||
    !fs.existsSync(path.join(JS_DIST, "index.d.ts"))
  ) {
    console.log("=== Building @latticelog/core prerequisite ===");
    runCmd(process.execPath, [path.join(REPO_ROOT, "scripts", "build_npm_core.mjs")], REPO_ROOT);
  }

  // 2. Strict ES2022 TypeScript typecheck on tools/lsp and editors/vscode
  console.log("=== 1. Strict TypeScript check (tools/lsp + editors/vscode) ===");
  runCmd(tscTool.bin, [...tscTool.prefixArgs, "-p", path.join(LSP_DIR, "tsconfig.json")], REPO_ROOT);
  runCmd(tscTool.bin, [...tscTool.prefixArgs, "-p", path.join(VSCODE_DIR, "tsconfig.json")], REPO_ROOT);

  // 3. Bundle standalone stdio LSP server (ESM) and in-process VS Code extension (CJS)
  console.log("\n=== 2. Bundle zero-dep LSP server & VS Code extension via esbuild ===");
  const lspDist = path.join(LSP_DIR, "dist");
  const vsDist = path.join(VSCODE_DIR, "dist");
  fs.mkdirSync(lspDist, { recursive: true });
  fs.mkdirSync(vsDist, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });

  const coreEntry = path.join(JS_DIST, "index.js");
  const aliasArg = `--alias:@latticelog/core=${coreEntry}`;

  const lspServerMjs = path.join(lspDist, "server.mjs");
  runCmd(
    esbuildTool.bin,
    [
      ...esbuildTool.prefixArgs,
      path.join(LSP_DIR, "src", "server.ts"),
      "--bundle",
      "--format=esm",
      "--platform=node",
      "--target=es2022",
      "--minify",
      aliasArg,
      `--outfile=${lspServerMjs}`,
    ],
    REPO_ROOT,
  );
  const bundledSrv = fs.readFileSync(lspServerMjs, "utf8");
  if (!bundledSrv.startsWith("#!")) {
    fs.writeFileSync(lspServerMjs, `#!/usr/bin/env node\n${bundledSrv}`, "utf8");
  }
  fs.chmodSync(lspServerMjs, 0o755);

  const vsExtCjs = path.join(vsDist, "extension.cjs");
  runCmd(
    esbuildTool.bin,
    [
      ...esbuildTool.prefixArgs,
      path.join(VSCODE_DIR, "src", "extension.ts"),
      "--bundle",
      "--format=cjs",
      "--platform=node",
      "--target=es2022",
      "--minify",
      "--external:vscode",
      aliasArg,
      `--outfile=${vsExtCjs}`,
    ],
    REPO_ROOT,
  );

  // 4. Package deterministic OPC `.vsix` + `.sha256` (in-process extension only; zero duplicate server copy)
  console.log("\n=== 3. Package deterministic OPC .vsix + SHA-256 ===");
  const vsPkg = JSON.parse(fs.readFileSync(path.join(VSCODE_DIR, "package.json"), "utf8"));
  const vsixFilename = `${vsPkg.name}-${vsPkg.version}.vsix`;
  const vsixPath = path.join(outDir, vsixFilename);

  const entries = [
    { name: "[Content_Types].xml", data: buildContentTypesXml() },
    { name: "extension.vsixmanifest", data: buildVsixManifestXml(vsPkg) },
    { name: "extension/package.json", data: fs.readFileSync(path.join(VSCODE_DIR, "package.json")) },
    { name: "extension/README.md", data: fs.readFileSync(path.join(VSCODE_DIR, "README.md")) },
    { name: "extension/LICENSE.txt", data: fs.readFileSync(path.join(REPO_ROOT, "LICENSE")) },
    {
      name: "extension/language-configuration.json",
      data: fs.readFileSync(path.join(VSCODE_DIR, "language-configuration.json")),
    },
    {
      name: "extension/syntaxes/latticelog.tmLanguage.json",
      data: fs.readFileSync(path.join(VSCODE_DIR, "syntaxes", "latticelog.tmLanguage.json")),
    },
    { name: "extension/dist/extension.cjs", data: fs.readFileSync(vsExtCjs) },
  ];

  const vsixBuf = buildDeterministicZip(entries);
  fs.writeFileSync(vsixPath, vsixBuf);
  const sha = crypto.createHash("sha256").update(vsixBuf).digest("hex");
  const shaPath = `${vsixPath}.sha256`;
  fs.writeFileSync(shaPath, `${sha}  ${vsixFilename}\n`, "utf8");

  const extSize = fs.statSync(vsExtCjs).size;
  const srvSize = fs.statSync(lspServerMjs).size;
  console.log(
    `[OK] LSP server.mjs=${srvSize} B | extension.cjs=${extSize} B | ${vsixFilename}=${vsixBuf.length} B | sha256=${sha}`,
  );

  // 5. Run E2E JSON-RPC LSP protocol + mock VS Code extension host + VSIX integrity tests
  if (runTests) {
    console.log("\n=== 4. Run LSP JSON-RPC E2E, VS Code host & VSIX integrity tests ===");
    runCmd(
      process.execPath,
      ["--test", path.join(LSP_DIR, "test", "lsp.test.mjs")],
      REPO_ROOT,
      { LATTICELOG_VSIX_PATH: vsixPath },
    );
  }
}

main();
