import { Engine } from "../../dist/index.js";
import { formatProofTree, summarizeProofDag } from "../../dist/proof.js";
import { loadTypeScript } from "./load_ts.mjs";

const ts = loadTypeScript();

/**
 * Tier B: Label-Specific TypeScript/JavaScript Taint Analysis DSL.
 *
 * Independent DSL extending `tools/analysis_kit` (`TAINT_ANALYSIS_DSL`):
 * - `tools/analysis_kit` uses 1-ary `Sanitized(var)` + `lat Taint(var; SetUnion)`.
 * - Here we extend sanitization to label-specific 2-ary `Sanitized(var, label)`
 *   with relational `Taint(var: Str, label: Str)`, `not Sanitized(dst, lab)`,
 *   and inter-procedural `CallArg(callee_param, arg)` so sanitizing `xss`
 *   (e.g. `escapeHtml`) never falsely suppresses a `sqli` alert on the same variable.
 *
 * Scope boundary (honest syntactic SSA):
 * Single-pass AST statement-level SSA versioning (`<file>::<fn>#<var>#<ver>`).
 * Prevents post-sink sanitization laundering (`let q = req.body.q; db.exec(q); q = escapeSql(q)`),
 * but does not construct full CFG phi-nodes, heap/alias points-to graphs, or dynamic dispatch.
 */
export const TS_TAINT_AUDIT_DSL = `
rel Source(var: Str, label: Str).
rel Assign(dst: Str, src: Str).
rel CallArg(callee_param: Str, arg: Str).
rel Sanitized(var: Str, label: Str).
rel Sink(sink: Str, var: Str, label: Str, line: Int).

rel Taint(var: Str, label: Str).
rel TaintAlert(sink: Str, var: Str, label: Str, line: Int).

Taint(v, lab) :- Source(v, lab), not Sanitized(v, lab).
Taint(dst, lab) :- Assign(dst, src), Taint(src, lab), not Sanitized(dst, lab).
Taint(param, lab) :- CallArg(param, arg), Taint(arg, lab), not Sanitized(param, lab).

TaintAlert(sink, v, lab, line) :-
  Sink(sink, v, lab, line),
  Taint(v, lab),
  not Sanitized(v, lab).
`;

export const SYNTACTIC_SSA_BOUNDARY_NOTE =
  "Syntactic single-pass AST SSA (<file>::<fn>#<var>#<ver>): prevents post-sink laundering " +
  "but does not model CFG phi-joins, mutable heap aliasing, or dynamic dispatch.";

const DEFAULT_SANITIZERS = new Map([
  ["escapeSql", "sqli"],
  ["sqlParam", "sqli"],
  ["escapeHtml", "xss"],
  ["sanitizeHtml", "xss"],
  ["escapeShell", "cmdi"],
]);

const DEFAULT_SINKS = new Map([
  ["db.exec", "sqli"],
  ["db.query", "sqli"],
  ["pool.query", "sqli"],
  ["res.send", "xss"],
  ["child_process.exec", "cmdi"],
  ["execSync", "cmdi"],
]);

function calleeName(expr) {
  if (ts.isIdentifier(expr)) return expr.text;
  if (ts.isPropertyAccessExpression(expr)) {
    const left = calleeName(expr.expression);
    return left ? `${left}.${expr.name.text}` : expr.name.text;
  }
  return "";
}

function isTaintSourceExpr(expr) {
  const name = calleeName(expr);
  if (
    name === "req.body" ||
    name.startsWith("req.body.") ||
    name === "req.query" ||
    name.startsWith("req.query.") ||
    name === "req.params" ||
    name.startsWith("req.params.")
  ) {
    return ["sqli", "xss", "cmdi"];
  }
  return null;
}

/**
 * Extracts SSA-versioned taint IR facts from a map of `{ [filePath]: sourceText }`
 * using `ts.createSourceFile()` AST traversal.
 */
export function extractTsTaintFacts(files) {
  const sources = [];
  const assigns = [];
  const callArgs = [];
  const sanitized = [];
  const sinks = [];

  // Pass 1: index top-level / exported function signatures across files
  const fnRegistry = new Map();
  const parsedFiles = [];

  for (const [filePath, text] of Object.entries(files)) {
    const sf = ts.createSourceFile(
      filePath,
      text,
      ts.ScriptTarget.Latest,
      true,
      filePath.endsWith(".tsx") ? ts.ScriptKind.TSX : ts.ScriptKind.TS,
    );
    parsedFiles.push({ filePath, sf });
    for (const stmt of sf.statements) {
      if (ts.isFunctionDeclaration(stmt) && stmt.name) {
        const fnName = stmt.name.text;
        const params = stmt.parameters.map((p, idx) =>
          ts.isIdentifier(p.name) ? p.name.text : `$p${idx}`,
        );
        fnRegistry.set(fnName, {
          filePath,
          fnName,
          params,
          returnVar: `${filePath}::${fnName}#$return#0`,
        });
      }
    }
  }

  let exprSeq = 0;

  function analyzeFunctionBody(filePath, fnName, params, bodyNode, sf) {
    const verMap = new Map();
    const lineOf = (n) => sf.getLineAndCharacterOfPosition(n.getStart(sf)).line + 1;

    const currentVar = (name) => {
      const v = verMap.get(name);
      return v === undefined ? `${filePath}::${fnName}#${name}#0` : `${filePath}::${fnName}#${name}#${v}`;
    };

    const allocVar = (name) => {
      const next = (verMap.get(name) ?? -1) + 1;
      verMap.set(name, next);
      return `${filePath}::${fnName}#${name}#${next}`;
    };

    const freshTemp = () => `${filePath}::${fnName}#$t${exprSeq++}`;

    for (const p of params) {
      allocVar(p);
    }

    function evalExpr(expr) {
      if (!expr) return null;
      if (ts.isParenthesizedExpression(expr)) return evalExpr(expr.expression);
      if (ts.isAsExpression(expr) || ts.isNonNullExpression(expr)) {
        return evalExpr(expr.expression);
      }

      // Direct taint source (e.g. `req.body.q`, `req.query`)
      const srcLabels = isTaintSourceExpr(expr);
      if (srcLabels) {
        const t = freshTemp();
        for (const label of srcLabels) {
          sources.push({ var: t, label });
        }
        return t;
      }

      if (ts.isIdentifier(expr)) {
        return currentVar(expr.text);
      }

      if (ts.isPropertyAccessExpression(expr)) {
        return evalExpr(expr.expression);
      }

      // Template literal `` `SELECT ... ${q}` ``
      if (ts.isTemplateExpression(expr)) {
        const t = freshTemp();
        for (const span of expr.templateSpans) {
          const part = evalExpr(span.expression);
          if (part) assigns.push({ dst: t, src: part });
        }
        return t;
      }

      // Binary `+` string concatenation
      if (
        ts.isBinaryExpression(expr) &&
        expr.operatorToken.kind === ts.SyntaxKind.PlusToken
      ) {
        const t = freshTemp();
        const l = evalExpr(expr.left);
        const r = evalExpr(expr.right);
        if (l) assigns.push({ dst: t, src: l });
        if (r) assigns.push({ dst: t, src: r });
        return t;
      }

      // Call expressions: sanitizers, sinks, and inter-procedural user functions
      if (ts.isCallExpression(expr)) {
        const name = calleeName(expr.expression);
        const argVars = expr.arguments.map((a) => evalExpr(a));

        // 1. Label-specific sanitizer (copies taint from arg but sanitizes ONLY its label)
        if (DEFAULT_SANITIZERS.has(name)) {
          const cleanLabel = DEFAULT_SANITIZERS.get(name);
          const t = freshTemp();
          for (const av of argVars) {
            if (av) assigns.push({ dst: t, src: av });
          }
          sanitized.push({ var: t, label: cleanLabel });
          return t;
        }

        // 2. Sink call with exact 1-based source line number
        if (DEFAULT_SINKS.has(name)) {
          const sinkLabel = DEFAULT_SINKS.get(name);
          const line = lineOf(expr);
          for (const av of argVars) {
            if (av) {
              sinks.push({ sink: name, var: av, label: sinkLabel, line });
            }
          }
          return null;
        }

        // 3. Inter-procedural user function call (`CallArg` + return value)
        const targetFn = fnRegistry.get(name);
        if (targetFn) {
          for (let i = 0; i < Math.min(argVars.length, targetFn.params.length); i += 1) {
            if (argVars[i]) {
              const formal = `${targetFn.filePath}::${targetFn.fnName}#${targetFn.params[i]}#0`;
              callArgs.push({ callee_param: formal, arg: argVars[i] });
            }
          }
          return targetFn.returnVar;
        }
      }

      return null;
    }

    function bindPattern(nameNode, rhsVar) {
      if (!rhsVar) return;
      if (ts.isIdentifier(nameNode)) {
        const dst = allocVar(nameNode.text);
        assigns.push({ dst, src: rhsVar });
        return;
      }
      if (ts.isObjectBindingPattern(nameNode)) {
        for (const el of nameNode.elements) {
          bindPattern(el.name, rhsVar);
        }
        return;
      }
      if (ts.isArrayBindingPattern(nameNode)) {
        for (const el of nameNode.elements) {
          if (ts.isBindingElement(el)) bindPattern(el.name, rhsVar);
        }
      }
    }

    function walkStmt(stmt) {
      if (ts.isBlock(stmt)) {
        for (const s of stmt.statements) walkStmt(s);
        return;
      }
      if (ts.isVariableStatement(stmt)) {
        for (const decl of stmt.declarationList.declarations) {
          if (!decl.initializer) continue;
          // Evaluate RHS BEFORE allocating new SSA version on LHS
          const rhsVar = evalExpr(decl.initializer);
          bindPattern(decl.name, rhsVar);
        }
        return;
      }
      if (ts.isExpressionStatement(stmt)) {
        const e = stmt.expression;
        if (
          ts.isBinaryExpression(e) &&
          e.operatorToken.kind === ts.SyntaxKind.EqualsToken
        ) {
          const rhsVar = evalExpr(e.right);
          if (ts.isIdentifier(e.left)) {
            const dst = allocVar(e.left.text);
            if (rhsVar) assigns.push({ dst, src: rhsVar });
          } else if (
            ts.isPropertyAccessExpression(e.left) &&
            e.left.name.text === "innerHTML" &&
            rhsVar
          ) {
            sinks.push({
              sink: "innerHTML",
              var: rhsVar,
              label: "xss",
              line: lineOf(e),
            });
          }
          return;
        }
        evalExpr(e);
        return;
      }
      if (ts.isReturnStatement(stmt) && stmt.expression) {
        const rv = evalExpr(stmt.expression);
        if (rv) {
          assigns.push({
            dst: `${filePath}::${fnName}#$return#0`,
            src: rv,
          });
        }
        return;
      }
      if (ts.isIfStatement(stmt)) {
        evalExpr(stmt.expression);
        walkStmt(stmt.thenStatement);
        if (stmt.elseStatement) walkStmt(stmt.elseStatement);
      }
    }

    if (bodyNode) {
      walkStmt(bodyNode);
    }
  }

  // Pass 2: analyze top-level functions and top-level statements
  for (const { filePath, sf } of parsedFiles) {
    const topLevelStmts = [];
    for (const stmt of sf.statements) {
      if (ts.isFunctionDeclaration(stmt) && stmt.name && stmt.body) {
        const info = fnRegistry.get(stmt.name.text);
        analyzeFunctionBody(filePath, info.fnName, info.params, stmt.body, sf);
      } else {
        topLevelStmts.push(stmt);
      }
    }
    if (topLevelStmts.length > 0) {
      const fakeBlock = ts.factory.createBlock(topLevelStmts);
      analyzeFunctionBody(filePath, "$module", [], fakeBlock, sf);
    }
  }

  return { sources, assigns, callArgs, sanitized, sinks };
}

/**
 * Runs Tier B TypeScript taint audit and returns an active session + alerts
 * (call `result.dispose()` when finished, or use `result.simulateAddSanitizer`).
 */
export function auditTypeScriptTaint(files, engineFactory = () => new Engine({ enableProvenance: true })) {
  const facts = extractTsTaintFacts(files);
  const engine = engineFactory();
  const readAlerts = (eng) =>
    eng.query("TaintAlert").map((r) => {
      const proof = eng.explain("TaintAlert", [r.sink, r.var, r.label, r.line]);
      return {
        sink: String(r.sink),
        var: String(r.var),
        label: String(r.label),
        line: Number(r.line),
        proof,
        proofSummary: proof ? summarizeProofDag(proof) : null,
        proofTree: proof ? formatProofTree(proof) : null,
      };
    });

  let alerts;
  try {
    engine.loadProgram(TS_TAINT_AUDIT_DSL);
    if (facts.sources.length > 0) engine.loadJsonRows("Source", facts.sources);
    if (facts.assigns.length > 0) engine.loadJsonRows("Assign", facts.assigns);
    if (facts.callArgs.length > 0) engine.loadJsonRows("CallArg", facts.callArgs);
    if (facts.sanitized.length > 0) engine.loadJsonRows("Sanitized", facts.sanitized);
    if (facts.sinks.length > 0) engine.loadJsonRows("Sink", facts.sinks);
    engine.run();
    alerts = readAlerts(engine);
  } catch (err) {
    engine.dispose();
    throw err;
  }

  return {
    facts,
    alerts,
    boundaryNote: SYNTACTIC_SSA_BOUNDARY_NOTE,
    simulateAddSanitizer(varName, label) {
      const childAlerts = engine.withFork((child) => {
        child.addFact("Sanitized", [varName, label]);
        child.run();
        return readAlerts(child);
      });
      const parentAfter = readAlerts(engine);
      return {
        beforeCount: alerts.length,
        afterCount: childAlerts.length,
        remainingAlerts: childAlerts,
        parentIsolated: parentAfter.length === alerts.length,
      };
    },
    dispose() {
      engine.dispose();
    },
  };
}
