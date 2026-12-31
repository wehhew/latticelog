import { buildSarifReport } from "../../dist/sarif.js";

function parseSsaVarFile(ssaVar) {
  const s = String(ssaVar ?? "");
  const sep = s.indexOf("::");
  return sep > 0 ? s.slice(0, sep) : "src/unknown.ts";
}

function resolveSsaLocation(ssaVar, locMaps) {
  const exact = locMaps?.varLocations?.get(String(ssaVar));
  if (exact) return exact;
  return { uri: parseSsaVarFile(ssaVar), startLine: 1 };
}

/**
 * Converts Tier A (architecture layer & cycle audit) and/or Tier B (label-specific
 * SSA taint audit) results into a single OASIS SARIF 2.1.0 report via
 * `@latticelog/core/sarif`, resolving every Proof DAG hop to its exact source file
 * and 1-based line number across multi-file call & import chains.
 */
export function buildTsAuditSarifReport({
  archReport = null,
  taintResult = null,
  maxHops = 32,
  maxFlows = 4,
  includeRawProofDag = false,
} = {}) {
  const findings = [];

  if (archReport) {
    const resolveArchNode = (node) => {
      if (node.type === "EdbFact" && node.rel === "Imports") {
        const fromMod = String(node.key[0]);
        const toMod = String(node.key[1]);
        const line = Number(node.key[2]) || 1;
        return {
          uri: fromMod,
          startLine: line,
          message: `Runtime import ${fromMod} -> ${toMod}`,
          kinds: ["call"],
        };
      }
      if (node.type === "RuleDerivation") {
        if (node.head.rel === "LayerViolation") {
          return {
            uri: String(node.head.key[0]),
            startLine: Number(node.head.key[4]) || 1,
            message: `Layer violation: ${node.head.key[0]} (${node.head.key[1]}) imports ${node.head.key[2]} (${node.head.key[3]})`,
            kinds: ["danger"],
            importance: "essential",
          };
        }
        if (node.head.rel === "CycleEdge") {
          return {
            uri: String(node.head.key[0]),
            startLine: 1,
            message: `Runtime cycle edge ${node.head.key[0]} -> ${node.head.key[1]}`,
            kinds: ["caution"],
            importance: "essential",
          };
        }
        return null;
      }
      return null;
    };

    for (const v of archReport.layerViolations ?? []) {
      findings.push({
        ruleId: "LL-TS-LAYER-VIOLATION",
        level: "error",
        message: `Architecture layer violation: ${v.fromMod} (${v.fromLayer}) imports higher layer ${v.toMod} (${v.toLayer}).`,
        location: { uri: v.fromMod, startLine: v.line },
        relatedLocations: [
          {
            uri: v.toMod,
            startLine: 1,
            message: `Target module ${v.toMod} in layer ${v.toLayer}`,
          },
        ],
        fingerprintKey: ["LL-TS-LAYER-VIOLATION", v.fromMod, v.toMod, v.line],
        proofDag: v.proof,
        resolveNodeLocation: resolveArchNode,
        properties: {
          fromMod: v.fromMod,
          fromLayer: v.fromLayer,
          toMod: v.toMod,
          toLayer: v.toLayer,
        },
      });
    }

    for (const c of archReport.cycleEdges ?? []) {
      const impEdge = (archReport.imports ?? []).find(
        (e) => e.from_mod === c.fromMod && e.to_mod === c.toMod,
      );
      findings.push({
        ruleId: "LL-TS-RUNTIME-CYCLE",
        level: "warning",
        message: `Runtime import cycle edge: ${c.fromMod} -> ${c.toMod}.`,
        location: { uri: c.fromMod, startLine: impEdge?.line ?? 1 },
        fingerprintKey: ["LL-TS-RUNTIME-CYCLE", c.fromMod, c.toMod],
        proofDag: c.proof,
        resolveNodeLocation: resolveArchNode,
        properties: {
          fromMod: c.fromMod,
          toMod: c.toMod,
        },
      });
    }
  }

  if (taintResult) {
    const locMaps = taintResult.facts?.locations ?? {};
    const resolveTaintNode = (node) => {
      if (node.type === "EdbFact") {
        if (node.rel === "Source") {
          const v = String(node.key[0]);
          const lab = String(node.key[1]);
          const loc = resolveSsaLocation(v, locMaps);
          return {
            uri: loc.uri,
            startLine: loc.startLine,
            message: `Untrusted ${lab} source (${v})`,
            kinds: ["taint", "acquire"],
            importance: "essential",
          };
        }
        if (node.rel === "Assign") {
          const dst = String(node.key[0]);
          const src = String(node.key[1]);
          const loc =
            locMaps.edgeLocations?.get(`Assign:${dst}->${src}`) ??
            resolveSsaLocation(dst, locMaps);
          return {
            uri: loc.uri,
            startLine: loc.startLine,
            message: `Taint propagates via assignment ${src} -> ${dst}`,
            kinds: ["taint", "value"],
          };
        }
        if (node.rel === "CallArg") {
          const formal = String(node.key[0]);
          const arg = String(node.key[1]);
          const loc =
            locMaps.edgeLocations?.get(`CallArg:${formal}->${arg}`) ??
            resolveSsaLocation(arg, locMaps);
          return {
            uri: loc.uri,
            startLine: loc.startLine,
            message: `Inter-procedural call argument ${arg} -> ${formal}`,
            kinds: ["call", "taint"],
          };
        }
        if (node.rel === "Sink") {
          const sink = String(node.key[0]);
          const v = String(node.key[1]);
          const lab = String(node.key[2]);
          const ln = Number(node.key[3]) || 1;
          const loc =
            locMaps.edgeLocations?.get(`Sink:${sink}:${v}:${ln}`) ?? {
              uri: parseSsaVarFile(v),
              startLine: ln,
            };
          return {
            uri: loc.uri,
            startLine: loc.startLine,
            message: `Unsanitized ${lab} value reaches sink ${sink}()`,
            kinds: ["danger", "taint"],
            importance: "essential",
          };
        }
        return null;
      }

      if (node.type === "NegatedAbsence" && node.rel === "Sanitized") {
        const v = String(node.key_pattern[0]);
        const lab = String(node.key_pattern[1]);
        const loc = resolveSsaLocation(v, locMaps);
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `Variable ${v} is not sanitized for ${lab}`,
          kinds: ["branch", "false"],
        };
      }

      if (node.type === "RuleDerivation" && node.head.rel === "TaintAlert") {
        const sink = String(node.head.key[0]);
        const v = String(node.head.key[1]);
        const lab = String(node.head.key[2]);
        const ln = Number(node.head.key[3]) || 1;
        const loc =
          locMaps.edgeLocations?.get(`Sink:${sink}:${v}:${ln}`) ?? {
            uri: parseSsaVarFile(v),
            startLine: ln,
          };
        return {
          uri: loc.uri,
          startLine: loc.startLine,
          message: `TaintAlert (${lab}) at ${sink}()`,
          kinds: ["danger", "taint"],
          importance: "essential",
        };
      }
      // Skip intermediate `Taint` derivations; `Source`/`Assign`/`CallArg`/`Sink` already mark each hop.
      return null;
    };

    for (const a of taintResult.alerts ?? []) {
      const ruleId = `LL-TS-TAINT-${String(a.label).toUpperCase()}`;
      const sinkLoc =
        locMaps.edgeLocations?.get(`Sink:${a.sink}:${a.var}:${a.line}`) ?? {
          uri: parseSsaVarFile(a.var),
          startLine: a.line,
        };
      findings.push({
        ruleId,
        level: "error",
        message: `Unsanitized ${a.label} taint reaches ${a.sink}() via ${a.var} at ${sinkLoc.uri}:${sinkLoc.startLine}.`,
        location: { uri: sinkLoc.uri, startLine: sinkLoc.startLine },
        fingerprintKey: [ruleId, sinkLoc.uri, sinkLoc.startLine, a.sink, a.var],
        proofDag: a.proof,
        resolveNodeLocation: resolveTaintNode,
        properties: {
          sink: a.sink,
          var: a.var,
          label: a.label,
        },
      });
    }
  }

  return buildSarifReport({
    tool: {
      name: "latticelog-ts-code-audit",
      fullName: "LatticeLog TypeScript Architecture & Taint Auditor",
      semanticVersion: "0.2.4",
    },
    rules: [
      {
        id: "LL-TS-LAYER-VIOLATION",
        name: "LayerViolation",
        shortDescription: "Lower-layer TypeScript module imports higher-layer module at runtime",
        defaultLevel: "error",
        tags: ["architecture", "layering"],
      },
      {
        id: "LL-TS-RUNTIME-CYCLE",
        name: "RuntimeImportCycle",
        shortDescription: "Runtime circular dependency between TypeScript modules",
        defaultLevel: "warning",
        tags: ["architecture", "cycles"],
      },
      {
        id: "LL-TS-TAINT-SQLI",
        name: "SqlInjectionTaint",
        shortDescription: "Unsanitized user input flows into SQL execution sink",
        defaultLevel: "error",
        tags: ["security", "taint", "sqli"],
      },
      {
        id: "LL-TS-TAINT-XSS",
        name: "CrossSiteScriptingTaint",
        shortDescription: "Unsanitized user input flows into HTML/XSS sink",
        defaultLevel: "error",
        tags: ["security", "taint", "xss"],
      },
      {
        id: "LL-TS-TAINT-CMDI",
        name: "CommandInjectionTaint",
        shortDescription: "Unsanitized user input flows into OS command execution sink",
        defaultLevel: "error",
        tags: ["security", "taint", "cmdi"],
      },
    ],
    findings,
    maxHops,
    maxFlows,
    includeRawProofDag,
  });
}
