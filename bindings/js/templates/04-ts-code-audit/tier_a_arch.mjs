import path from "node:path";

import { Engine } from "../../dist/index.js";
import { formatProofTree, summarizeProofDag } from "../../dist/proof.js";
import { loadTypeScript } from "./load_ts.mjs";

const ts = loadTypeScript();

/**
 * Tier A: TypeScript / JavaScript Architecture Layer & Cycle Audit DSL.
 *
 * Uses `ts.createSourceFile()` AST traversal (NEVER `ts.preProcessFile()`) so
 * type-only imports/exports (`import type`, all-type named imports, `export type`)
 * are excluded cleanly at the AST level before emitting `Imports` facts.
 */
export const TS_ARCH_AUDIT_DSL = `
rel Module(mod: Str, layer: Str).
rel Imports(from_mod: Str, to_mod: Str, line: Int).
rel LayerRank(layer: Str, rank: Int).

rel RuntimeEdge(from_mod: Str, to_mod: Str).
rel Reaches(src: Str, dst: Str).
rel LayerViolation(from_mod: Str, from_layer: Str, to_mod: Str, to_layer: Str, line: Int).
rel CycleEdge(from_mod: Str, to_mod: Str).

RuntimeEdge(a, b) :- Imports(a, b, _).
Reaches(a, b) :- RuntimeEdge(a, b).
Reaches(a, c) :- Reaches(a, b), RuntimeEdge(b, c).

// Higher layers (larger rank) may depend on lower layers (smaller/equal rank),
// never vice-versa (e.g. domain=0 importing infra=2 is a violation).
LayerViolation(a, la, b, lb, line) :-
  Imports(a, b, line),
  Module(a, la),
  Module(b, lb),
  LayerRank(la, ra),
  LayerRank(lb, rb),
  ra < rb.

CycleEdge(a, b) :-
  RuntimeEdge(a, b),
  Reaches(b, a),
  a != b.
`;

function toPosix(p) {
  return p.replace(/\\/g, "/").replace(/^\.\//, "");
}

/**
 * Parses a JSONC `tsconfig.json` (supporting comments, trailing commas, `baseUrl`,
 * and `paths`) via official `ts.readConfigFile` + `ts.parseJsonConfigFileContent`.
 */
export function parseTsConfigJsonc(tsconfigText, basePath = "/virtual-project") {
  const readRes = ts.readConfigFile("tsconfig.json", () => tsconfigText);
  if (readRes.error) {
    throw new Error(
      `tsconfig.json parse error: ${ts.flattenDiagnosticMessageText(readRes.error.messageText, "\n")}`,
    );
  }
  const host = {
    useCaseSensitiveFileNames: true,
    readDirectory: () => [],
    fileExists: () => false,
    readFile: () => undefined,
  };
  const parsed = ts.parseJsonConfigFileContent(
    readRes.config,
    host,
    basePath,
    undefined,
    "tsconfig.json",
  );
  return {
    baseUrl: parsed.options.baseUrl
      ? toPosix(path.posix.relative(toPosix(basePath), toPosix(parsed.options.baseUrl)))
      : "",
    paths: parsed.options.paths ?? {},
  };
}

function resolveCandidateInSet(rawCandidate, knownFiles) {
  const clean = toPosix(path.posix.normalize(rawCandidate));
  const candidates = [clean];

  // ESM TypeScript `.js` / `.mjs` / `.jsx` -> `.ts` / `.mts` / `.tsx` mapping
  if (clean.endsWith(".js")) {
    candidates.push(clean.slice(0, -3) + ".ts", clean.slice(0, -3) + ".tsx");
  } else if (clean.endsWith(".mjs")) {
    candidates.push(clean.slice(0, -4) + ".mts");
  } else if (clean.endsWith(".jsx")) {
    candidates.push(clean.slice(0, -4) + ".tsx");
  } else {
    candidates.push(
      `${clean}.ts`,
      `${clean}.tsx`,
      `${clean}.mts`,
      `${clean}.js`,
      `${clean}.mjs`,
      `${clean}/index.ts`,
      `${clean}/index.tsx`,
      `${clean}/index.js`,
    );
  }

  for (const c of candidates) {
    if (knownFiles.has(c)) return c;
  }
  return null;
}

function resolveModuleSpecifier(fromFile, specifier, tsConfig, knownFiles) {
  if (specifier.startsWith(".") || specifier.startsWith("/")) {
    const dir = path.posix.dirname(fromFile);
    const joined = path.posix.join(dir, specifier);
    return resolveCandidateInSet(joined, knownFiles);
  }
  // Check tsconfig `paths` aliases
  for (const [pattern, targets] of Object.entries(tsConfig.paths ?? {})) {
    const starIdx = pattern.indexOf("*");
    if (starIdx === -1) {
      if (specifier === pattern) {
        for (const t of targets) {
          const base = tsConfig.baseUrl ? path.posix.join(tsConfig.baseUrl, t) : t;
          const hit = resolveCandidateInSet(base, knownFiles);
          if (hit) return hit;
        }
      }
      continue;
    }
    const prefix = pattern.slice(0, starIdx);
    const suffix = pattern.slice(starIdx + 1);
    if (specifier.startsWith(prefix) && specifier.endsWith(suffix)) {
      const wildcard = specifier.slice(prefix.length, specifier.length - suffix.length);
      for (const t of targets) {
        const replaced = t.replace("*", wildcard);
        const base = tsConfig.baseUrl
          ? path.posix.join(tsConfig.baseUrl, replaced)
          : replaced;
        const hit = resolveCandidateInSet(base, knownFiles);
        if (hit) return hit;
      }
    }
  }
  return null;
}

/**
 * Extracts ONLY runtime import/re-export/require specifiers from a single
 * TypeScript/JavaScript source file using `ts.createSourceFile()` AST traversal.
 *
 * Explicitly ignores:
 * - `import type ...`
 * - `import { type A, type B } from "..."` (all-type named imports with no default binding)
 * - `export type ...`
 * - `export { type A } from "..."` (all-type named re-exports)
 */
export function extractRuntimeImportsAst(fileName, sourceText) {
  const sf = ts.createSourceFile(
    fileName,
    sourceText,
    ts.ScriptTarget.Latest,
    true,
    fileName.endsWith(".tsx") || fileName.endsWith(".jsx")
      ? ts.ScriptKind.TSX
      : ts.ScriptKind.TS,
  );
  const imports = [];
  const lineOf = (node) =>
    sf.getLineAndCharacterOfPosition(node.getStart(sf)).line + 1;

  function visit(node) {
    if (ts.isImportDeclaration(node) && ts.isStringLiteral(node.moduleSpecifier)) {
      const clause = node.importClause;
      if (clause) {
        if (clause.isTypeOnly) return;
        const hasDefault = Boolean(clause.name);
        const bindings = clause.namedBindings;
        if (
          !hasDefault &&
          bindings &&
          ts.isNamedImports(bindings) &&
          bindings.elements.length > 0 &&
          bindings.elements.every((el) => el.isTypeOnly)
        ) {
          return;
        }
      }
      imports.push({
        specifier: node.moduleSpecifier.text,
        line: lineOf(node),
      });
      return;
    }

    if (
      ts.isExportDeclaration(node) &&
      node.moduleSpecifier &&
      ts.isStringLiteral(node.moduleSpecifier)
    ) {
      if (node.isTypeOnly) return;
      const clause = node.exportClause;
      if (
        clause &&
        ts.isNamedExports(clause) &&
        clause.elements.length > 0 &&
        clause.elements.every((el) => el.isTypeOnly)
      ) {
        return;
      }
      imports.push({
        specifier: node.moduleSpecifier.text,
        line: lineOf(node),
      });
      return;
    }

    // Dynamic `import("...")` and CommonJS `require("...")`
    if (ts.isCallExpression(node) && node.arguments.length >= 1) {
      const arg0 = node.arguments[0];
      const isDynImport = node.expression.kind === ts.SyntaxKind.ImportKeyword;
      const isRequire =
        ts.isIdentifier(node.expression) && node.expression.text === "require";
      if ((isDynImport || isRequire) && ts.isStringLiteral(arg0)) {
        imports.push({
          specifier: arg0.text,
          line: lineOf(node),
        });
      }
    }

    ts.forEachChild(node, visit);
  }

  visit(sf);
  return imports;
}

/**
 * Runs Tier A architecture layer & cycle audit over an in-memory map of
 * `{ [posixRelPath]: sourceText }`.
 */
export function auditTypeScriptArchitecture(options) {
  const {
    files,
    tsconfigText = "{}",
    layerRanks = { domain: 0, app: 1, infra: 2, ui: 3 },
    classifyLayer = (filePath) => {
      if (filePath.includes("/domain/")) return "domain";
      if (filePath.includes("/app/")) return "app";
      if (filePath.includes("/infra/")) return "infra";
      return "ui";
    },
    engineFactory = () => new Engine({ enableProvenance: true }),
  } = options;

  const tsConfig = parseTsConfigJsonc(tsconfigText);
  const normFiles = new Map();
  for (const [k, v] of Object.entries(files)) {
    normFiles.set(toPosix(k), v);
  }
  const knownFiles = new Set(normFiles.keys());

  const moduleRows = [];
  const importRows = [];
  for (const [filePath, src] of normFiles.entries()) {
    moduleRows.push({ mod: filePath, layer: classifyLayer(filePath) });
    for (const imp of extractRuntimeImportsAst(filePath, src)) {
      const target = resolveModuleSpecifier(
        filePath,
        imp.specifier,
        tsConfig,
        knownFiles,
      );
      if (target) {
        importRows.push({ from_mod: filePath, to_mod: target, line: imp.line });
      }
    }
  }

  const eng = engineFactory();
  try {
    eng.loadProgram(TS_ARCH_AUDIT_DSL);
    eng.loadJsonRows(
      "LayerRank",
      Object.entries(layerRanks).map(([layer, rank]) => ({ layer, rank })),
    );
    if (moduleRows.length > 0) eng.loadJsonRows("Module", moduleRows);
    if (importRows.length > 0) eng.loadJsonRows("Imports", importRows);
    eng.run();

    const layerViolations = eng.query("LayerViolation").map((r) => {
      const proof = eng.explain("LayerViolation", [
        r.from_mod,
        r.from_layer,
        r.to_mod,
        r.to_layer,
        r.line,
      ]);
      return {
        fromMod: String(r.from_mod),
        fromLayer: String(r.from_layer),
        toMod: String(r.to_mod),
        toLayer: String(r.to_layer),
        line: Number(r.line),
        proof,
        proofSummary: proof ? summarizeProofDag(proof) : null,
        proofTree: proof ? formatProofTree(proof) : null,
      };
    });

    const cycleEdges = eng.query("CycleEdge").map((r) => {
      const proof = eng.explain("CycleEdge", [r.from_mod, r.to_mod]);
      return {
        fromMod: String(r.from_mod),
        toMod: String(r.to_mod),
        proof,
        proofSummary: proof ? summarizeProofDag(proof) : null,
      };
    });

    return {
      imports: importRows,
      layerViolations,
      cycleEdges,
    };
  } finally {
    eng.dispose();
  }
}
