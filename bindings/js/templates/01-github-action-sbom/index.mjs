import {
  Engine,
  shredExpr,
  shredRule,
  shredSpec,
  shredStep,
} from "../../dist/index.js";
import { formatProofTree, summarizeProofDag } from "../../dist/proof.js";
import { buildSarifReport } from "../../dist/sarif.js";

/**
 * Production SBOM Policy Gate DSL.
 *
 * Supports:
 * - Transitive dependency reachability and shortest hop count (`Min<Int>`).
 * - Exact Disjunctive Normal Form (DNF) SPDX `OR` / `AND` / `WITH` / `(...)`
 *   license compliance (`LicenseBranch` + `BranchReq` -> `BranchBanned` -> `PkgHasCleanBranch`).
 * - External OSV vulnerability advisories with VEX exemption (`not VexExempt`).
 */
export const SBOM_GATE_DSL = `
rel RootPkg(pkg: Str).
rel Dep(parent: Str, child: Str).
rel LicenseBranch(pkg: Str, branch_id: Int).
rel BranchReq(pkg: Str, branch_id: Int, spdx: Str).
rel AllowedLicense(spdx: Str).
rel BannedLicense(spdx: Str).
rel Advisory(pkg: Str, cve: Str, severity: Str).
rel VexExempt(pkg: Str, cve: Str).

// CycloneDX raw staging relations populated via loadJsonShred
rel CdxMetaRoot(pkg: Str).
rel CdxRawLicense(pkg: Str, expr: Str).

lat Depth(pkg: Str; hops: Min<Int>).
rel Reachable(pkg: Str).
rel BranchBanned(pkg: Str, branch_id: Int).
rel PkgHasCleanBranch(pkg: Str).
rel VulnFinding(pkg: Str, cve: Str, severity: Str, hops: Int).
rel LicenseFinding(pkg: Str, spdx: Str, hops: Int).

RootPkg(p) :- CdxMetaRoot(p).

Depth(p; 0) :- RootPkg(p).
Depth(child; d + 1) :- Depth(parent; d), Dep(parent, child).

Reachable(p) :- Depth(p; _).

BranchBanned(p, b) :-
  BranchReq(p, b, lic),
  BannedLicense(lic).

PkgHasCleanBranch(p) :-
  LicenseBranch(p, b),
  not BranchBanned(p, b).

VulnFinding(p, cve, sev, d) :-
  Reachable(p),
  Depth(p; d),
  Advisory(p, cve, sev),
  not VexExempt(p, cve).

LicenseFinding(p, lic, d) :-
  Reachable(p),
  Depth(p; d),
  not PkgHasCleanBranch(p),
  BranchReq(p, _, lic),
  BannedLicense(lic).
`;

/**
 * CycloneDX 1.4 / 1.5 JSON ShredSpec.
 * Extracts metadata root, component licenses (`expression` or `license.id`),
 * and dependency graph edges directly inside the MoonBit engine.
 */
export const CYCLONEDX_SHRED_SPEC = shredSpec(
  [
    shredRule({
      rel: "CdxMetaRoot",
      path: [shredStep.field("metadata"), shredStep.field("component")],
      cols: [
        shredExpr.coalesce([
          shredExpr.field("bom-ref"),
          shredExpr.field("purl"),
          shredExpr.field("name"),
        ]),
      ],
      optional: true,
    }),
    shredRule({
      path: [shredStep.field("components"), shredStep.eachElem()],
      bind: [
        [
          "pkg",
          shredExpr.coalesce([
            shredExpr.field("bom-ref"),
            shredExpr.field("purl"),
            shredExpr.field("name"),
          ]),
        ],
      ],
      children: [
        shredRule({
          rel: "CdxRawLicense",
          path: [shredStep.field("licenses"), shredStep.eachElem()],
          cols: [
            shredExpr.ctx("pkg"),
            shredExpr.coalesce([
              shredExpr.field("expression"),
              shredExpr.path(["license", "id"]),
              shredExpr.path(["license", "name"]),
              shredExpr.constVal("UNKNOWN"),
            ]),
          ],
          optional: true,
        }),
      ],
      optional: true,
    }),
    shredRule({
      path: [shredStep.field("dependencies"), shredStep.eachElem()],
      bind: [["parent", shredExpr.field("ref")]],
      children: [
        shredRule({
          rel: "Dep",
          path: [shredStep.field("dependsOn"), shredStep.eachElem()],
          cols: [shredExpr.ctx("parent"), shredExpr.self()],
          optional: true,
        }),
      ],
      optional: true,
    }),
  ],
  64,
);

/**
 * Parses an SPDX license expression supporting nested parentheses, `OR`, `AND`,
 * and `WITH` into Disjunctive Normal Form (`branches`: an OR of AND-conjunctions).
 *
 * Examples:
 * - `"(MIT OR GPL-3.0-only) AND Apache-2.0"`
 *   -> `{ branches: [["MIT", "Apache-2.0"], ["GPL-3.0-only", "Apache-2.0"]] }`
 * - `"(MIT AND GPL-3.0-only) OR AGPL-3.0-only"`
 *   -> `{ branches: [["MIT", "GPL-3.0-only"], ["AGPL-3.0-only"]] }`
 * - `"Apache-2.0 WITH LLVM-exception"`
 *   -> `{ branches: [["Apache-2.0 WITH LLVM-exception"]] }`
 */
export function parseSpdxExpression(raw) {
  if (typeof raw !== "string" || raw.trim().length === 0) {
    return { branches: [] };
  }
  const tokens = raw.match(/\(|\)|[^\s()]+/g) ?? [];
  let pos = 0;

  function parseOr() {
    let left = parseAnd();
    while (pos < tokens.length && tokens[pos] === "OR") {
      pos += 1;
      const right = parseAnd();
      left = [...left, ...right];
    }
    return left;
  }

  function parseAnd() {
    let left = parsePrimary();
    while (pos < tokens.length && tokens[pos] === "AND") {
      pos += 1;
      const right = parsePrimary();
      const combined = [];
      for (const a of left) {
        for (const b of right) {
          combined.push([...new Set([...a, ...b])]);
        }
      }
      left = combined;
    }
    return left;
  }

  function parsePrimary() {
    if (pos >= tokens.length) {
      throw new Error(`Invalid SPDX expression "${raw}": unexpected end of input`);
    }
    if (tokens[pos] === ")") {
      throw new Error(`Invalid SPDX expression "${raw}": unexpected ")"`);
    }
    if (tokens[pos] === "AND" || tokens[pos] === "OR" || tokens[pos] === "WITH") {
      throw new Error(`Invalid SPDX expression "${raw}": unexpected operator "${tokens[pos]}"`);
    }
    if (tokens[pos] === "(") {
      pos += 1;
      const inner = parseOr();
      if (pos >= tokens.length || tokens[pos] !== ")") {
        throw new Error(`Invalid SPDX expression "${raw}": missing closing ")"`);
      }
      pos += 1;
      return inner;
    }
    let id = tokens[pos++];
    if (pos < tokens.length && tokens[pos] === "WITH") {
      pos += 1;
      if (
        pos >= tokens.length ||
        tokens[pos] === "(" ||
        tokens[pos] === ")" ||
        tokens[pos] === "AND" ||
        tokens[pos] === "OR" ||
        tokens[pos] === "WITH"
      ) {
        throw new Error(`Invalid SPDX expression "${raw}": missing exception identifier after WITH`);
      }
      const exc = tokens[pos++];
      id = `${id} WITH ${exc}`;
    }
    return [[id]];
  }

  const branches = parseOr().filter((b) => b.length > 0);
  if (pos !== tokens.length) {
    throw new Error(
      `Invalid SPDX expression "${raw}": unexpected trailing token "${tokens[pos]}"`,
    );
  }
  return { branches };
}

function appendSpdxRows(pkgId, rawExpr, branchRows, reqRows) {
  const { branches } = parseSpdxExpression(rawExpr);
  for (let i = 0; i < branches.length; i += 1) {
    branchRows.push({ pkg: pkgId, branch_id: i });
    for (const spdx of branches[i]) {
      reqRows.push({ pkg: pkgId, branch_id: i, spdx });
    }
  }
}

function packageIdFromEntry(key, entry) {
  const inferredName =
    entry.name || (key === "" ? "root" : key.split("node_modules/").pop() || key);
  const ver = entry.version ? `@${entry.version}` : "";
  return `${inferredName}${ver}`;
}

/**
 * Normalizes an npm `package-lock.json` (lockfileVersion 2 or 3) into EDB rows
 * for `loadJsonRows`.
 */
export function normalizeNpmLockfile(lockJson) {
  const packages = lockJson?.packages ?? {};
  const resolvedEntry = new Map();
  const idByPath = new Map();

  for (const [pkgPath, entry] of Object.entries(packages)) {
    if (!entry || typeof entry !== "object") continue;
    if (entry.link === true && typeof entry.resolved === "string") {
      const target = packages[entry.resolved];
      if (target) {
        resolvedEntry.set(pkgPath, { targetPath: entry.resolved, entry: target });
        idByPath.set(pkgPath, packageIdFromEntry(entry.resolved, target));
        continue;
      }
    }
    resolvedEntry.set(pkgPath, { targetPath: pkgPath, entry });
    idByPath.set(pkgPath, packageIdFromEntry(pkgPath, entry));
  }

  function resolveDepPath(fromPath, depName) {
    const parts = fromPath ? fromPath.split("/") : [];
    for (let i = parts.length; i >= 0; i -= 1) {
      const prefix = parts.slice(0, i).join("/");
      const candidate = prefix
        ? `${prefix}/node_modules/${depName}`
        : `node_modules/${depName}`;
      if (resolvedEntry.has(candidate)) {
        return resolvedEntry.get(candidate).targetPath;
      }
    }
    if (resolvedEntry.has(`node_modules/${depName}`)) {
      return resolvedEntry.get(`node_modules/${depName}`).targetPath;
    }
    return null;
  }

  const rootRows = [];
  const depRows = [];
  const branchRows = [];
  const reqRows = [];
  const visitedTargets = new Set();

  if (idByPath.has("")) {
    rootRows.push({ pkg: idByPath.get("") });
  }

  for (const [pkgPath, info] of resolvedEntry.entries()) {
    const { targetPath, entry } = info;
    if (visitedTargets.has(targetPath)) continue;
    visitedTargets.add(targetPath);

    const parentId = idByPath.get(targetPath);
    if (!parentId) continue;

    const depNames = new Set([
      ...Object.keys(entry.dependencies ?? {}),
      ...Object.keys(entry.optionalDependencies ?? {}),
    ]);
    const peerMeta = entry.peerDependenciesMeta ?? {};
    for (const peerName of Object.keys(entry.peerDependencies ?? {})) {
      const isOptionalPeer = peerMeta[peerName]?.optional === true;
      const resolvedPeer = resolveDepPath(targetPath, peerName);
      if (isOptionalPeer && !resolvedPeer) continue;
      if (!isOptionalPeer || resolvedPeer) {
        depNames.add(peerName);
      }
    }

    for (const depName of depNames) {
      const childTarget = resolveDepPath(targetPath, depName);
      if (!childTarget) continue;
      const childId = idByPath.get(childTarget);
      if (childId && childId !== parentId) {
        depRows.push({ parent: parentId, child: childId });
      }
    }

    if (typeof entry.license === "string" && entry.license.trim().length > 0) {
      appendSpdxRows(parentId, entry.license, branchRows, reqRows);
    }
  }

  return {
    RootPkg: rootRows,
    Dep: depRows,
    LicenseBranch: branchRows,
    BranchReq: reqRows,
  };
}

/**
 * Evaluates either an npm `package-lock.json` (via `loadJsonRows`) or a
 * CycloneDX 1.4/1.5 BOM (via `loadJsonShred`), joined against external OSV
 * advisories and VEX exemptions. Disposes the engine cleanly on setup failure.
 */
export function createSbomGateEngine(options) {
  const {
    engineFactory = () => new Engine({ enableProvenance: true }),
    npmLockfile,
    cyclonedxBom,
    osvAdvisories = [],
    vexExemptions = [],
    allowedLicenses = [
      "MIT",
      "Apache-2.0",
      "Apache-2.0 WITH LLVM-exception",
      "BSD-2-Clause",
      "BSD-3-Clause",
      "ISC",
    ],
    bannedLicenses = ["GPL-3.0-only", "AGPL-3.0-only", "SSPL-1.0"],
  } = options;

  const engine = engineFactory();
  try {
    engine.loadProgram(SBOM_GATE_DSL);

    engine.loadJsonRows(
      "AllowedLicense",
      allowedLicenses.map((spdx) => ({ spdx })),
    );
    engine.loadJsonRows(
      "BannedLicense",
      bannedLicenses.map((spdx) => ({ spdx })),
    );

    if (npmLockfile) {
      const tables = normalizeNpmLockfile(npmLockfile);
      for (const [rel, rows] of Object.entries(tables)) {
        if (rows.length > 0) {
          engine.loadJsonRows(rel, rows);
        }
      }
    }

    if (cyclonedxBom) {
      engine.loadJsonShred(cyclonedxBom, CYCLONEDX_SHRED_SPEC);
      engine.run();
      const rawLicRows = engine.query("CdxRawLicense");
      const branchRows = [];
      const reqRows = [];
      for (const row of rawLicRows) {
        appendSpdxRows(String(row.pkg), String(row.expr), branchRows, reqRows);
      }
      if (branchRows.length > 0) engine.loadJsonRows("LicenseBranch", branchRows);
      if (reqRows.length > 0) engine.loadJsonRows("BranchReq", reqRows);
    }

    if (osvAdvisories.length > 0) {
      engine.loadJsonRows("Advisory", osvAdvisories);
    }
    if (vexExemptions.length > 0) {
      engine.loadJsonRows("VexExempt", vexExemptions);
    }

    engine.run();
    return engine;
  } catch (err) {
    engine.dispose();
    throw err;
  }
}

/** Collects structured vulnerability + license findings and Why-Provenance Proof DAGs. */
export function collectSbomReport(engine) {
  const vulns = engine.query("VulnFinding").map((row) => {
    const proof = engine.explain("VulnFinding", [
      row.pkg,
      row.cve,
      row.severity,
      row.hops,
    ]);
    return {
      pkg: String(row.pkg),
      cve: String(row.cve),
      severity: String(row.severity),
      hops: Number(row.hops),
      proof,
      proofSummary: proof ? summarizeProofDag(proof) : null,
      proofTree: proof ? formatProofTree(proof) : null,
    };
  });

  const licenses = engine.query("LicenseFinding").map((row) => {
    const proof = engine.explain("LicenseFinding", [
      row.pkg,
      row.spdx,
      row.hops,
    ]);
    return {
      pkg: String(row.pkg),
      spdx: String(row.spdx),
      hops: Number(row.hops),
      proof,
      proofSummary: proof ? summarizeProofDag(proof) : null,
      proofTree: proof ? formatProofTree(proof) : null,
    };
  });

  return {
    verdict: vulns.length === 0 && licenses.length === 0 ? "PASS" : "FAIL",
    vulns,
    licenses,
  };
}

/** Simulates applying VEX exemptions in an isolated child fork (`withFork`). */
export function simulateVexWhatIf(engine, candidateExemptions) {
  const before = collectSbomReport(engine);
  const after = engine.withFork((child) => {
    if (candidateExemptions.length > 0) {
      child.loadJsonRows("VexExempt", candidateExemptions);
    }
    child.run();
    return collectSbomReport(child);
  });
  const parentAfter = collectSbomReport(engine);
  return {
    beforeVerdict: before.verdict,
    afterVerdict: after.verdict,
    resolvedVulns: before.vulns.filter(
      (b) => !after.vulns.some((a) => a.pkg === b.pkg && a.cve === b.cve),
    ),
    remainingVulns: after.vulns,
    remainingLicenses: after.licenses,
    parentIsolated: parentAfter.vulns.length === before.vulns.length,
  };
}

/** Formats a GitHub Actions `$GITHUB_STEP_SUMMARY` Markdown report. */
export function renderGitHubStepSummary(report, whatIf) {
  const lines = [
    `## LatticeLog SBOM Policy Gate: ${report.verdict}`,
    "",
    `- **Vulnerability findings**: ${report.vulns.length}`,
    `- **License findings**: ${report.licenses.length}`,
    "",
  ];
  if (report.vulns.length > 0) {
    lines.push(
      "### Vulnerabilities",
      "| Package | Advisory | Severity | Hops | Proof |",
      "| --- | --- | --- | ---: | --- |",
    );
    for (const v of report.vulns) {
      lines.push(
        `| \`${v.pkg}\` | \`${v.cve}\` | ${v.severity} | ${v.hops} | ${v.proofSummary ?? "n/a"} |`,
      );
    }
    lines.push("");
  }
  if (report.licenses.length > 0) {
    lines.push(
      "### License Violations",
      "| Package | SPDX | Hops | Proof |",
      "| --- | --- | ---: | --- |",
    );
    for (const l of report.licenses) {
      lines.push(
        `| \`${l.pkg}\` | \`${l.spdx}\` | ${l.hops} | ${l.proofSummary ?? "n/a"} |`,
      );
    }
    lines.push("");
  }
  if (whatIf) {
    lines.push(
      "### VEX What-If Simulation (`withFork`)",
      `- Verdict transition: \`${whatIf.beforeVerdict}\` -> \`${whatIf.afterVerdict}\``,
      `- Resolved advisories: ${whatIf.resolvedVulns.length}`,
      `- Parent session isolated: \`${whatIf.parentIsolated}\``,
      "",
    );
  }
  return lines.join("\n");
}

function findJsonKeyLine(rawText, key) {
  if (typeof rawText !== "string" || rawText.length === 0) return undefined;
  const needle = JSON.stringify(key);
  const idx = rawText.indexOf(needle);
  if (idx === -1) return undefined;
  return rawText.slice(0, idx).split("\n").length;
}

/**
 * Builds a per-package artifact location map from an npm `package-lock.json`
 * (v2/v3), resolving workspace `link: true` entries to their real package manifests
 * (e.g. `package.json`, `packages/shared/package.json`, `node_modules/<pkg>/package.json`)
 * and capturing optional 1-based line numbers when `rawLockfileText` is provided.
 */
export function extractNpmLockfileLocations(
  lockJson,
  { manifestUri = "package-lock.json", rawLockfileText } = {},
) {
  const packages = lockJson?.packages ?? {};
  const map = new Map();
  for (const [pkgPath, rawEntry] of Object.entries(packages)) {
    if (!rawEntry || typeof rawEntry !== "object") continue;
    let targetPath = pkgPath;
    let entry = rawEntry;
    if (rawEntry.link === true && typeof rawEntry.resolved === "string" && packages[rawEntry.resolved]) {
      targetPath = rawEntry.resolved;
      entry = packages[rawEntry.resolved];
    }
    const pkgId = packageIdFromEntry(targetPath, entry);
    if (map.has(pkgId)) continue;
    const pkgManifestUri = targetPath === "" ? "package.json" : `${targetPath}/package.json`;
    const line = rawLockfileText ? findJsonKeyLine(rawLockfileText, targetPath) : undefined;
    map.set(pkgId, {
      uri: rawLockfileText && line !== undefined ? manifestUri : pkgManifestUri,
      ...(line !== undefined ? { startLine: line } : { startLine: 1 }),
      logicalName: pkgId,
    });
  }
  return map;
}

/**
 * Builds a per-component artifact location map from a CycloneDX 1.4/1.5 BOM,
 * capturing exact line numbers inside the BOM JSON when `rawBomText` is provided.
 */
export function extractCycloneDxLocations(
  bomJson,
  { manifestUri = "sbom.cdx.json", rawBomText } = {},
) {
  const map = new Map();
  const rootComp = bomJson?.metadata?.component;
  const comps = [
    ...(rootComp ? [rootComp] : []),
    ...(Array.isArray(bomJson?.components) ? bomJson.components : []),
  ];
  for (const comp of comps) {
    if (!comp || typeof comp !== "object") continue;
    const id = comp["bom-ref"] || comp.purl || comp.name;
    if (!id || map.has(id)) continue;
    const line = rawBomText ? findJsonKeyLine(rawBomText, String(id)) : undefined;
    map.set(String(id), {
      uri: manifestUri,
      ...(line !== undefined ? { startLine: line } : { startLine: 1 }),
      logicalName: String(id),
    });
  }
  return map;
}

function severityToSarifLevel(sev) {
  const s = String(sev ?? "").toLowerCase();
  if (s === "critical" || s === "high" || s === "error") return "error";
  if (s === "medium" || s === "moderate" || s === "warn" || s === "warning") {
    return "warning";
  }
  return "note";
}

/**
 * Builds an OASIS SARIF 2.1.0 report from `collectSbomReport(engine)` via
 * `@latticelog/core/sarif`, resolving every Proof DAG hop along the transitive
 * dependency chain to its package's own manifest URI/line.
 */
export function buildSbomSarifReport(
  report,
  {
    manifestUri = "package-lock.json",
    pkgLocations = new Map(),
    maxHops = 32,
    maxFlows = 4,
    includeRawProofDag = false,
  } = {},
) {
  const fallbackUri =
    typeof manifestUri === "string" && manifestUri.trim().length > 0
      ? manifestUri
      : "package-lock.json";

  const lookupPkg = (pkgId) => {
    const loc = pkgLocations.get(pkgId);
    if (loc) return loc;
    return { uri: fallbackUri, startLine: 1, logicalName: String(pkgId) };
  };

  const resolveSbomNode = (node) => {
    if (node.type === "EdbFact") {
      if (node.rel === "RootPkg" || node.rel === "CdxMetaRoot") {
        const pkg = String(node.key[0]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Root package ${pkg}`,
          logicalLocations: [{ name: pkg, fullyQualifiedName: pkg, kind: "module" }],
          kinds: ["acquire"],
          importance: "essential",
        };
      }
      if (node.rel === "Dep") {
        const parent = String(node.key[0]);
        const child = String(node.key[1]);
        const loc = lookupPkg(child);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Depends on ${child} (from ${parent})`,
          logicalLocations: [{ name: child, fullyQualifiedName: child, kind: "module" }],
          kinds: ["call"],
        };
      }
      if (node.rel === "Advisory") {
        const pkg = String(node.key[0]);
        const cve = String(node.key[1]);
        const sev = String(node.key[2]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `OSV advisory ${cve} (${sev}) affects ${pkg}`,
          logicalLocations: [{ name: pkg, fullyQualifiedName: pkg, kind: "module" }],
          kinds: ["danger"],
        };
      }
      if (node.rel === "BranchReq") {
        const pkg = String(node.key[0]);
        const spdx = String(node.key[2]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Package ${pkg} requires license ${spdx}`,
          logicalLocations: [{ name: pkg, fullyQualifiedName: pkg, kind: "module" }],
          kinds: ["acquire"],
        };
      }
      return null;
    }

    if (node.type === "NegatedAbsence") {
      if (node.rel === "VexExempt") {
        const pkg = String(node.key_pattern[0]);
        const cve = String(node.key_pattern[1]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `No VEX exemption for ${cve} on ${pkg}`,
          kinds: ["branch", "false"],
        };
      }
      if (node.rel === "PkgHasCleanBranch") {
        const pkg = String(node.key_pattern[0]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Package ${pkg} has no allowed SPDX OR-branch`,
          kinds: ["branch", "false"],
        };
      }
      return null;
    }

    if (node.type === "RuleDerivation") {
      if (node.head.rel === "VulnFinding") {
        const pkg = String(node.head.key[0]);
        const cve = String(node.head.key[1]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Reachable vulnerability ${cve} on ${pkg} (${node.head.key[3]} hop(s))`,
          logicalLocations: [{ name: pkg, fullyQualifiedName: pkg, kind: "module" }],
          kinds: ["danger"],
          importance: "essential",
        };
      }
      if (node.head.rel === "LicenseFinding") {
        const pkg = String(node.head.key[0]);
        const spdx = String(node.head.key[1]);
        const loc = lookupPkg(pkg);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Disallowed license ${spdx} on ${pkg} (${node.head.key[2]} hop(s))`,
          logicalLocations: [{ name: pkg, fullyQualifiedName: pkg, kind: "module" }],
          kinds: ["caution"],
          importance: "essential",
        };
      }
      // Skip intermediate Depth/Reachable bookkeeping derivations (Dep hops already capture each edge)
      return null;
    }
    return null;
  };

  const findings = [];
  for (const v of report.vulns) {
    const loc = lookupPkg(v.pkg);
    findings.push({
      ruleId: "LL-SBOM-VULN",
      level: severityToSarifLevel(v.severity),
      message: `${v.cve} (${v.severity}) reaches ${v.pkg} in ${v.hops} hop(s).`,
      location: {
        uri: loc.uri,
        startLine: loc.startLine,
        logicalLocations: [{ name: v.pkg, fullyQualifiedName: v.pkg, kind: "module" }],
      },
      fingerprintKey: ["LL-SBOM-VULN", v.pkg, v.cve],
      proofDag: v.proof,
      resolveNodeLocation: resolveSbomNode,
      properties: {
        package: v.pkg,
        cve: v.cve,
        severity: v.severity,
        hops: v.hops,
      },
    });
  }

  for (const l of report.licenses) {
    const loc = lookupPkg(l.pkg);
    findings.push({
      ruleId: "LL-SBOM-LICENSE",
      level: "error",
      message: `Package ${l.pkg} carries banned SPDX license ${l.spdx} (${l.hops} hop(s), no clean OR-branch).`,
      location: {
        uri: loc.uri,
        startLine: loc.startLine,
        logicalLocations: [{ name: l.pkg, fullyQualifiedName: l.pkg, kind: "module" }],
      },
      fingerprintKey: ["LL-SBOM-LICENSE", l.pkg, l.spdx],
      proofDag: l.proof,
      resolveNodeLocation: resolveSbomNode,
      properties: {
        package: l.pkg,
        spdx: l.spdx,
        hops: l.hops,
      },
    });
  }

  return buildSarifReport({
    tool: {
      name: "latticelog-sbom-gate",
      fullName: "LatticeLog SBOM Policy Gate",
      semanticVersion: "0.2.4",
    },
    rules: [
      {
        id: "LL-SBOM-VULN",
        name: "ReachableVulnerability",
        shortDescription: "Reachable production dependency vulnerability (non-VEX-exempt)",
        fullDescription:
          "A dependency reachable from the root package matches an active OSV/CVE advisory with no active VEX exemption.",
        defaultLevel: "error",
        tags: ["security", "sbom", "supply-chain"],
      },
      {
        id: "LL-SBOM-LICENSE",
        name: "DisallowedSpdxLicense",
        shortDescription: "Reachable dependency violates SPDX license policy",
        fullDescription:
          "Every conjunctive branch in the package's DNF SPDX expression requires at least one banned license.",
        defaultLevel: "error",
        tags: ["compliance", "license", "sbom"],
      },
    ],
    findings,
    maxHops,
    maxFlows,
    includeRawProofDag,
  });
}
