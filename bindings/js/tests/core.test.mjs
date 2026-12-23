/**
 * Zero-dependency dual-backend test suite for `@latticelog/core`.
 *
 * Runs identical granular assertions across:
 *   1. Default synchronous pure-JS ESM backend (`dist/index.js`)
 *   2. Optional Wasm-GC backend (`dist/wasm.js` + `dist/latticelog_core.wasm`)
 * and asserts 100% output, Proof DAG, and error-code parity between them.
 */

import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import test, { describe } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

import {
  LatticeEngine,
  LatticeError,
  VERSION,
  activeHandles,
  validateProgram,
} from '../dist/index.js';
import {
  WASM_COMPILE_OPTIONS,
  createWasmEngine,
  isWasmGcSupported,
  loadWasmRuntime,
} from '../dist/wasm.js';
import { expr, rule, shredRule, shredSpec, step } from '../dist/shred.js';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const WASM_PATH = path.resolve(__dirname, '..', 'dist', 'latticelog_core.wasm');

const REQUIRE_WASM = process.env.LATTICELOG_REQUIRE_WASM === '1';
const DISPOSE_SYMBOL = Symbol.dispose ?? Symbol.for('Symbol.dispose');

const wasmSupported = await isWasmGcSupported();
if (REQUIRE_WASM && !wasmSupported) {
  throw new Error(
    'LATTICELOG_REQUIRE_WASM=1 was set, but this JS runtime does not support Wasm-GC + wasm:js-string builtins (requires Node.js 24+).',
  );
}

const wasmRuntime = wasmSupported ? await loadWasmRuntime() : null;

const BACKENDS = [
  {
    name: 'js-esm',
    create: (cfg) => new LatticeEngine(cfg),
    validate: (dsl) => validateProgram(dsl),
    handles: () => activeHandles(),
    version: VERSION,
  },
];

if (wasmRuntime) {
  BACKENDS.push({
    name: 'wasm-gc',
    create: (cfg) => wasmRuntime.createEngine(cfg),
    validate: (dsl) => wasmRuntime.validateProgram(dsl),
    handles: () => wasmRuntime.activeHandles(),
    version: wasmRuntime.version,
  });
}

function captureLatticeError(fn) {
  try {
    fn();
  } catch (err) {
    assert.ok(err instanceof LatticeError, `Expected LatticeError, got ${err}`);
    return {
      code: err.code,
      kind: err.kind,
      message: err.message,
      diagnostic: err.diagnostic,
      hint: err.hint ?? null,
      span: err.span ?? null,
    };
  }
  assert.fail('Expected function to throw LatticeError');
}

const snapshots = {};

for (const backend of BACKENDS) {
  const snapshot = {};
  snapshots[backend.name] = snapshot;

  describe(`[${backend.name}] @latticelog/core contract`, () => {
    test('version & validateProgram (valid plan, E006 loop-safety, E001 syntax)', () => {
      assert.strictEqual(backend.version, '0.2.2');
      const validDsl = `
        rel Edge(src: Str, dst: Str, w: Int).
        lat Dist(node: Str; d: Min<Int>).
        Dist("a"; 0).
        Dist(v; d + w) :- Dist(u; d), Edge(u, v, w).
      `;
      const plan = backend.validate(validDsl);
      assert.ok(Array.isArray(plan.relations) && plan.relations.length >= 2);
      assert.ok(Array.isArray(plan.strata) && plan.strata.length >= 1);
      snapshot.plan = plan;

      const e006Dsl = `
        rel Edge(a: Str, b: Str, w: Int).
        lat Dist(n: Str; d: Min<Int>).
        Dist("s"; 0).
        Dist(b; d + w) :- Dist(a; d), Edge(a, b, w).
        Dist("shortcut"; 0) :- Dist(x; d), d == 1.
      `;
      const e006 = captureLatticeError(() => backend.validate(e006Dsl));
      assert.strictEqual(e006.code, 'E006');
      assert.ok(e006.diagnostic.includes('E006'));
      snapshot.e006 = { code: e006.code, kind: e006.kind, hasSpan: e006.span !== null };

      const e001 = captureLatticeError(() => backend.validate('rel Broken(x: Int'));
      assert.strictEqual(e001.code, 'E001');
      assert.ok(e001.span !== null);
      snapshot.e001 = { code: e001.code, kind: e001.kind };
    });

    test('all 9 built-in lattices (8 + Flat Top), stratified not, aggregates, and Proof DAGs', () => {
      const eng = backend.create({ enableProvenance: true });
      try {
        eng.loadProgram(`
          rel NumIn(k: Str, n: Int).
          rel FltIn(k: Str, f: Float).
          rel FlagIn(k: Str, b: Bool).
          rel TagIn(k: Str, t: Str).
          rel FlatIn(k: Str, v: Int).
          rel Blocked(k: Str).

          lat LMinI(k: Str; v: Min<Int>).
          lat LMaxI(k: Str; v: Max<Int>).
          lat LMinF(k: Str; v: Min<Float>).
          lat LMaxF(k: Str; v: Max<Float>).
          lat LOr(k: Str; v: BoolOr).
          lat LAnd(k: Str; v: BoolAnd).
          lat LSet(k: Str; v: SetUnion).
          lat LFlat(k: Str; v: Flat<Int>).
          rel AllowedNum(k: Str, n: Int).
          rel CountByKey(k: Str, c: Int).

          LMinI(k; n) :- NumIn(k, n).
          LMaxI(k; n) :- NumIn(k, n).
          LMinF(k; f) :- FltIn(k, f).
          LMaxF(k; f) :- FltIn(k, f).
          LOr(k; b) :- FlagIn(k, b).
          LAnd(k; b) :- FlagIn(k, b).
          LSet(k; set[t]) :- TagIn(k, t).
          LFlat(k; v) :- FlatIn(k, v).
          AllowedNum(k, n) :- NumIn(k, n), not Blocked(k).
          CountByKey(k, c) :- NumIn(k, _), let c = agg count() over NumIn(k, _).
        `);

        const insertedNums = eng.loadJsonRows('NumIn', [
          { k: 'a', n: 10 },
          { k: 'a', n: 3 },
          { k: 'a', n: 25 },
          { k: 'b', n: 7 },
        ]);
        assert.strictEqual(insertedNums, 4);
        eng.loadJsonRows('FltIn', [
          { k: 'a', f: 1.5 },
          { k: 'a', f: -2.25 },
          { k: 'a', f: 9.75 },
        ]);
        eng.loadJsonRows('FlagIn', [
          { k: 'mix', b: true },
          { k: 'mix', b: false },
          { k: 'allT', b: true },
        ]);
        eng.loadJsonRows('TagIn', [
          { k: 'a', t: 'mit' },
          { k: 'a', t: 'apache' },
        ]);
        eng.loadJsonRows('FlatIn', [
          { k: 'same', v: 42 },
          { k: 'same', v: 42 },
          { k: 'conflict', v: 1 },
          { k: 'conflict', v: 2 },
        ]);
        eng.loadJsonRows('Blocked', [{ k: 'b' }]);

        const runStats = eng.run();
        assert.deepStrictEqual(eng.stats(), runStats);
        assert.strictEqual(eng.isAborted(), false);

        const minI = eng.query('LMinI', { intEncoding: 'number' });
        const maxI = eng.query('LMaxI', { intEncoding: 'number' });
        const minF = eng.query('LMinF');
        const maxF = eng.query('LMaxF');
        const lOr = eng.query('LOr');
        const lAnd = eng.query('LAnd');
        const lSet = eng.query('LSet');
        const lFlat = eng.query('LFlat', { intEncoding: 'number' });
        const allowed = eng.query('AllowedNum', { intEncoding: 'number' });
        const counted = eng.query('CountByKey', { intEncoding: 'number' });

        assert.deepStrictEqual(minI, [
          { k: 'a', v: 3 },
          { k: 'b', v: 7 },
        ]);
        assert.deepStrictEqual(maxI, [
          { k: 'a', v: 25 },
          { k: 'b', v: 7 },
        ]);
        assert.deepStrictEqual(minF, [{ k: 'a', v: -2.25 }]);
        assert.deepStrictEqual(maxF, [{ k: 'a', v: 9.75 }]);
        assert.deepStrictEqual(lOr, [
          { k: 'allT', v: true },
          { k: 'mix', v: true },
        ]);
        assert.deepStrictEqual(lAnd, [
          { k: 'allT', v: true },
          { k: 'mix', v: false },
        ]);
        assert.deepStrictEqual(lSet, [{ k: 'a', v: ['apache', 'mit'] }]);
        assert.deepStrictEqual(lFlat, [
          { k: 'conflict', v: { $top: true } },
          { k: 'same', v: 42 },
        ]);
        assert.strictEqual(allowed.length, 3);
        assert.deepStrictEqual(counted, [
          { k: 'a', c: 3 },
          { k: 'b', c: 1 },
        ]);

        const joinDag = eng.explain('LSet', ['a']);
        assert.ok(joinDag !== null);
        const joinKinds = new Set(Object.values(joinDag.nodes).map((n) => n.type));
        assert.ok(joinKinds.has('LatticeJoin'));
        assert.ok(joinKinds.has('RuleDerivation'));
        assert.ok(joinKinds.has('EdbFact'));

        const negDag = eng.explain('AllowedNum', ['a', 10]);
        assert.ok(negDag !== null);
        const negKinds = new Set(Object.values(negDag.nodes).map((n) => n.type));
        assert.ok(negKinds.has('NegatedAbsence'));

        const aggDag = eng.explain('CountByKey', ['a', 3]);
        assert.ok(aggDag !== null);
        const aggRoot = aggDag.nodes[aggDag.root];
        assert.strictEqual(aggRoot.type, 'RuleDerivation');
        assert.ok(Array.isArray(aggRoot.aggregates) && aggRoot.aggregates.length === 1);
        assert.strictEqual(aggRoot.aggregates[0].op, 'count');

        assert.strictEqual(eng.explain('LMinI', ['nonexistent']), null);
        assert.strictEqual(eng.explainJsonRaw('LMinI', ['nonexistent']), null);

        const rawJoinDag = eng.explainJsonRaw('LSet', ['a']);
        assert.strictEqual(typeof rawJoinDag, 'string');
        assert.deepStrictEqual(JSON.parse(rawJoinDag), joinDag);

        snapshot.lattices = {
          minI,
          maxI,
          minF,
          maxF,
          lOr,
          lAnd,
          lSet,
          lFlat,
          allowed,
          counted,
          joinDag,
          negDag,
          aggDag,
          plan: eng.explainPlan(),
        };
      } finally {
        eng.close();
      }
    });

    test('Interval threshold widening + bounded narrowing (all 10 EngineConfig fields & Widened/Narrowed proofs)', () => {
      const eng = backend.create({
        maxIterations: 500,
        maxFacts: 10000,
        maxArenaCells: 50000,
        maxIndexEntries: 50000,
        maxStringBytes: 1048576,
        maxProofNodes: 20000,
        widenDelay: 2,
        narrowIterations: 4,
        enableProvenance: true,
        widenThresholds: [0, '8', 64n, 128],
      });
      try {
        eng.loadProgram(`
          lat Loop(v: Str; r: Interval).
          Loop("i"; iv(0, 0)).
          Loop("i"; iv_add(iv_meet(r, iv_le(99)), iv(1, 1))) :- Loop("i"; r).
        `);
        const stats = eng.run();
        assert.ok(stats.wideningApplied >= 1);
        assert.ok(stats.narrowingApplied >= 1);
        const rows = eng.query('Loop');
        assert.deepStrictEqual(rows, [{ v: 'i', r: { $interval: { lo: '0', hi: '100' } } }]);

        const dag = eng.explain('Loop', ['i']);
        assert.ok(dag !== null);
        const kinds = new Set(Object.values(dag.nodes).map((n) => n.type));
        assert.ok(kinds.has('Widened'));
        assert.ok(kinds.has('Narrowed'));

        snapshot.interval = { rows, dag, stats };
      } finally {
        eng.close();
      }
    });

    test('ShredSpec full coverage (all 5 ShredStep + all 6 ShredExpr incl. Coalesce & Const sentinels)', () => {
      const eng = backend.create({ enableProvenance: true });
      try {
        eng.loadProgram(`
          rel Pod(name: Str, ns: Str, tier: Str).
          rel Container(pod: Str, idx: Int, image: Str).
          rel Label(pod: Str, key: Str, val: Str).
          rel FirstArg(pod: Str, arg: Str).
          rel MetaConst(pod: Str, tags: Set, rng: Interval, flag: Bool, num: Int, flt: Float, extra: Any).
        `);

        const k8sDoc = {
          items: [
            {
              metadata: {
                name: 'api-0',
                namespace: 'prod',
                labels: { app: 'payments', env: 'prod' },
              },
              spec: {
                containers: [
                  { image: 'ghcr.io/org/api:1.2', args: ['--serve', '--port=8080'] },
                  { image: 'ghcr.io/org/sidecar:0.4', args: ['--metrics'] },
                ],
              },
            },
            {
              metadata: {
                name: 'worker-0',
                labels: { app: 'jobs' },
              },
              spec: {
                containers: [{ image: 'ghcr.io/org/worker:2.0' }],
              },
            },
          ],
        };

        const spec = shredSpec([
          shredRule()
            .path(step.field('items'), step.eachElem())
            .rel('Pod')
            .cols(
              expr.path('metadata', 'name'),
              expr.coalesce(
                expr.path('metadata', 'namespace'),
                expr.const('default'),
              ),
              expr.coalesce(
                expr.path('metadata', 'annotations', 'tier'),
                expr.path('metadata', 'labels', 'env'),
                expr.const('standard'),
              ),
            )
            .bind('pod', expr.path('metadata', 'name'))
            .child(
              shredRule()
                .path(step.field('metadata'), step.field('labels'), step.eachEntry('k'))
                .rel('Label')
                .cols(expr.ctx('pod'), expr.ctx('k'), expr.self())
                .optional(),
            )
            .child(
              shredRule()
                .path(step.field('spec'), step.field('containers'), step.eachElemIndexed('cIdx'))
                .rel('Container')
                .cols(expr.ctx('pod'), expr.ctx('cIdx'), expr.field('image'))
                .child(
                  rule({
                    path: [step.field('args'), step.index(0)],
                    rel: 'FirstArg',
                    cols: [expr.ctx('pod'), expr.self()],
                    optional: true,
                  }),
                ),
            )
            .child(
              shredRule()
                .rel('MetaConst')
                .cols(
                  expr.ctx('pod'),
                  expr.constSet(['k8s', 'v1']),
                  expr.constInterval(1, 10),
                  expr.const(true),
                  expr.constInt('42'),
                  expr.constFloat(3.5),
                  expr.constTop(),
                ),
            ),
        ]);

        const inserted = eng.loadJsonShred(k8sDoc, spec);
        assert.ok(inserted >= 10);
        eng.run();

        const pods = eng.query('Pod');
        const containers = eng.query('Container', { intEncoding: 'number' });
        const labels = eng.query('Label');
        const firstArgs = eng.query('FirstArg');
        const metaConst = eng.query('MetaConst', { intEncoding: 'number' });

        assert.deepStrictEqual(pods, [
          { name: 'api-0', ns: 'prod', tier: 'prod' },
          { name: 'worker-0', ns: 'default', tier: 'standard' },
        ]);
        assert.deepStrictEqual(containers, [
          { pod: 'api-0', idx: 0, image: 'ghcr.io/org/api:1.2' },
          { pod: 'api-0', idx: 1, image: 'ghcr.io/org/sidecar:0.4' },
          { pod: 'worker-0', idx: 0, image: 'ghcr.io/org/worker:2.0' },
        ]);
        assert.deepStrictEqual(labels, [
          { pod: 'api-0', key: 'app', val: 'payments' },
          { pod: 'api-0', key: 'env', val: 'prod' },
          { pod: 'worker-0', key: 'app', val: 'jobs' },
        ]);
        assert.deepStrictEqual(firstArgs, [
          { pod: 'api-0', arg: '--metrics' },
          { pod: 'api-0', arg: '--serve' },
        ]);
        assert.strictEqual(metaConst.length, 2);
        assert.deepStrictEqual(metaConst[0], {
          pod: 'api-0',
          tags: ['k8s', 'v1'],
          rng: { $interval: { lo: 1, hi: 10 } },
          flag: true,
          num: 42,
          flt: 3.5,
          extra: { $top: true },
        });

        snapshot.shred = { inserted, pods, containers, labels, firstArgs, metaConst };
      } finally {
        eng.close();
      }
    });

    test('loadJsonDoc lossless Int64 string rootId, custom prefix, and maxDepth guard', () => {
      const eng = backend.create();
      try {
        const rootId = eng.loadJsonDoc(
          '{"service":"gateway","ports":[80,443],"big":9007199254740993}',
          { prefix: 'doc_', maxDepth: 16 },
        );
        assert.strictEqual(typeof rootId, 'string');
        assert.match(rootId, /^\d+$/);
        const props = eng.query('doc_j_prop');
        const elems = eng.query('doc_j_elem', { intEncoding: 'number' });
        const vals = eng.query('doc_j_val');
        assert.strictEqual(props.length, 3);
        assert.strictEqual(elems.length, 2);
        assert.ok(vals.some((row) => row.val === '9007199254740993'));

        const depthErr = captureLatticeError(() =>
          eng.loadJsonDoc({ a: { b: { c: 1 } } }, { prefix: 'doc_', maxDepth: 2 }),
        );
        assert.strictEqual(depthErr.code, 'E013');

        // Reject non-integer or Int32-overflow maxDepth with E014 (no silent bitwise truncation)
        const fracDepthErr = captureLatticeError(() =>
          eng.loadJsonDoc({ a: 1 }, { prefix: 'doc_', maxDepth: 2.5 }),
        );
        assert.strictEqual(fracDepthErr.code, 'E014');

        const overflowDepthErr = captureLatticeError(() =>
          eng.loadJsonDoc({ a: 1 }, { prefix: 'doc_', maxDepth: 4294967297 }),
        );
        assert.strictEqual(overflowDepthErr.code, 'E014');

        const zeroDepthErr = captureLatticeError(() =>
          eng.loadJsonDoc({ a: 1 }, { prefix: 'doc_', maxDepth: 0 }),
        );
        assert.strictEqual(zeroDepthErr.code, 'E015');

        // Guard JSON.stringify returning undefined (e.g. custom toJSON() => undefined)
        eng.loadProgram('rel Safe(x: Str).');
        const undefRowsErr = captureLatticeError(() =>
          eng.loadJsonRows('Safe', { toJSON: () => undefined }),
        );
        assert.strictEqual(undefRowsErr.code, 'E013');
        const undefRetractErr = captureLatticeError(() =>
          eng.retractKey('Safe', { toJSON: () => undefined }),
        );
        assert.strictEqual(undefRetractErr.code, 'E013');
        // Config with toJSON()=>undefined coalesces cleanly to JSON null (default config, zero FFI crash)
        const undefCfgEng = backend.create({ toJSON: () => undefined });
        undefCfgEng.close();

        snapshot.jsonDoc = {
          rootId,
          props,
          elems,
          vals,
          depthErrCode: depthErr.code,
          badDepthCodes: [fracDepthErr.code, overflowDepthErr.code, zeroDepthErr.code],
          undefErrCodes: [undefRowsErr.code, undefRetractErr.code],
        };
      } finally {
        eng.close();
      }
    });

    test('64-bit integer 9007199254740993 precision (string vs E014 number), queryJsonRaw, colEncodings, strictKeys', () => {
      const eng = backend.create({ enableProvenance: true });
      try {
        eng.loadProgram('rel BigRow(id: Int, score: Int).');
        eng.loadJsonRows('BigRow', '[{"id": 9007199254740993, "score": 7}]');
        eng.run();

        const rawStr = eng.queryJsonRaw('BigRow');
        assert.strictEqual(rawStr, '[{"id":"9007199254740993","score":"7"}]');
        assert.deepStrictEqual(eng.query('BigRow', { intEncoding: 'string' }), [
          { id: '9007199254740993', score: '7' },
        ]);

        const e014 = captureLatticeError(() =>
          eng.query('BigRow', { intEncoding: 'number' }),
        );
        assert.strictEqual(e014.code, 'E014');
        assert.strictEqual(e014.kind, 'JsonPrecisionError');

        const unknownRelErr = captureLatticeError(() => eng.queryJsonRaw('NoSuchRel'));
        assert.strictEqual(unknownRelErr.code, 'E005');

        const mixed = eng.query('BigRow', {
          intEncoding: 'string',
          colEncodings: { id: 'string', score: 'number' },
        });
        assert.deepStrictEqual(mixed, [{ id: '9007199254740993', score: 7 }]);

        eng.loadJsonRows(
          'BigRow',
          [{ id: 10, score: 2, extraField: 'ignored' }],
          { strictKeys: false },
        );
        const strictRowErr = captureLatticeError(() =>
          eng.loadJsonRows(
            'BigRow',
            [{ id: 11, score: 3, extraField: 'nope' }],
            { strictKeys: true },
          ),
        );
        assert.strictEqual(strictRowErr.code, 'E013');

        const strictRetractErr = captureLatticeError(() =>
          eng.retractKey('BigRow', { id: 10, score: 2, extra: true }, { strictKeys: true }),
        );
        assert.strictEqual(strictRetractErr.code, 'E013');

        const strictExplainErr = captureLatticeError(() =>
          eng.explain('BigRow', { id: 10, score: 2, extra: true }, { strictKeys: true }),
        );
        assert.strictEqual(strictExplainErr.code, 'E013');

        assert.strictEqual(eng.retractKey('BigRow', { id: 10, score: 2 }), true);
        assert.strictEqual(eng.retractKey('BigRow', [10, 2]), false);

        snapshot.bigInt = {
          rawStr,
          mixed,
          e014: { code: e014.code, kind: e014.kind },
          unknownRelCode: unknownRelErr.code,
          strictErrs: [strictRowErr.code, strictRetractErr.code, strictExplainErr.code],
        };
      } finally {
        eng.close();
      }
    });

    test('enableProvenance: false rejects explain() with E019', () => {
      const eng = backend.create({ enableProvenance: false });
      try {
        eng.loadProgram('rel P(x: Str). P("ok").');
        eng.run();
        const e019 = captureLatticeError(() => eng.explain('P', ['ok']));
        assert.strictEqual(e019.code, 'E019');
        assert.strictEqual(e019.kind, 'ProvenanceDisabled');
        snapshot.provDisabled = { code: e019.code, kind: e019.kind };
      } finally {
        eng.close();
      }
    });

    test('E010 div-by-zero -> isAborted() -> E018 -> clearDerived() recovery -> reset()', () => {
      const eng = backend.create();
      try {
        eng.loadProgram(`
          rel Pair(k: Str, num: Int, den: Int).
          rel Quot(k: Str, q: Int).
          Quot(k, num / den) :- Pair(k, num, den).
        `);
        eng.loadJsonRows('Pair', [
          { k: 'good', num: 10, den: 2 },
          { k: 'bad', num: 10, den: 0 },
        ]);
        const e010 = captureLatticeError(() => eng.run());
        assert.strictEqual(e010.code, 'E010');
        assert.strictEqual(eng.isAborted(), true);

        const e018 = captureLatticeError(() => eng.run());
        assert.strictEqual(e018.code, 'E018');

        eng.clearDerived();
        assert.strictEqual(eng.isAborted(), false);
        assert.strictEqual(eng.retractKey('Pair', ['bad', 10, 0]), true);
        eng.run();
        const quot = eng.query('Quot', { intEncoding: 'number' });
        assert.deepStrictEqual(quot, [{ k: 'good', q: 5 }]);

        eng.reset();
        assert.strictEqual(eng.explainPlan().relations.length, 0);
        eng.loadProgram(`
          rel Pair(k: Str, num: Int, den: Int).
          rel Quot(k: Str, q: Int).
          Quot(k, num / den) :- Pair(k, num, den).
        `);
        eng.loadJsonRows('Pair', [{ k: 'fresh', num: 21, den: 3 }]);
        eng.run();
        const afterReset = eng.query('Quot', { intEncoding: 'number' });
        assert.deepStrictEqual(afterReset, [{ k: 'fresh', q: 7 }]);

        snapshot.abortRecovery = { e010: e010.code, e018: e018.code, quot, afterReset };
      } finally {
        eng.close();
      }
    });

    test('fork() parent isolation and instanceof preservation', () => {
      const parent = backend.create({ enableProvenance: true });
      try {
        parent.loadProgram(`
          rel Edge(u: Str, v: Str).
          rel Reach(u: Str, v: Str).
          Reach(u, v) :- Edge(u, v).
          Reach(u, w) :- Reach(u, v), Edge(v, w).
        `);
        parent.loadJsonRows('Edge', [
          { u: 'a', v: 'b' },
          { u: 'b', v: 'c' },
        ]);
        parent.run();
        const parentBefore = parent.query('Reach');
        assert.strictEqual(parentBefore.length, 3);

        const child = parent.fork();
        try {
          if (backend.name === 'js-esm') {
            assert.ok(child instanceof LatticeEngine);
          }
          assert.strictEqual(child.retractKey('Edge', ['b', 'c']), true);
          child.run();
          assert.deepStrictEqual(child.query('Reach'), [{ u: 'a', v: 'b' }]);
          assert.strictEqual(child.explain('Reach', ['a', 'c']), null);
        } finally {
          child.close();
        }

        const parentAfter = parent.query('Reach');
        assert.deepStrictEqual(parentAfter, parentBefore);
        assert.ok(parent.explain('Reach', ['a', 'c']) !== null);

        snapshot.fork = { parentAfter };
      } finally {
        parent.close();
      }
    });

    test('invalid EngineConfig (zero handle leak) and E017 maxIterations resource limit', () => {
      const beforeHandles = backend.handles();
      const badCfg = captureLatticeError(() => backend.create({ unknownOption: 123 }));
      assert.strictEqual(badCfg.code, 'E015');
      assert.strictEqual(backend.handles(), beforeHandles);

      const limEng = backend.create({ maxIterations: 1 });
      try {
        limEng.loadProgram(`
          rel Edge(u: Str, v: Str).
          rel Reach(u: Str, v: Str).
          Reach(u, v) :- Edge(u, v).
          Reach(u, w) :- Reach(u, v), Edge(v, w).
        `);
        limEng.loadJsonRows('Edge', [
          { u: 'n0', v: 'n1' },
          { u: 'n1', v: 'n2' },
          { u: 'n2', v: 'n3' },
        ]);
        const limErr = captureLatticeError(() => limEng.run());
        assert.strictEqual(limErr.code, 'E017');
        assert.strictEqual(limEng.isAborted(), true);
        snapshot.limits = { badCfgCode: badCfg.code, limErrCode: limErr.code };
      } finally {
        limEng.close();
      }
    });

    test('close() idempotency, E_CLOSED on all methods, Symbol.dispose, and 500-round fork/close leak test', () => {
      const eng = backend.create();
      assert.strictEqual(eng.closed, false);
      eng.close();
      assert.strictEqual(eng.closed, true);
      eng.close();
      assert.strictEqual(eng.closed, true);

      const closedCalls = [
        () => eng.loadProgram('rel A(x: Int).'),
        () => eng.loadJsonRows('A', []),
        () => eng.loadJsonShred({}, { rules: [] }),
        () => eng.loadJsonDoc({}),
        () => eng.retractKey('A', [1]),
        () => eng.run(),
        () => eng.query('A'),
        () => eng.queryJsonRaw('A'),
        () => eng.explain('A', [1]),
        () => eng.explainJsonRaw('A', [1]),
        () => eng.explainPlan(),
        () => eng.stats(),
        () => eng.isAborted(),
        () => eng.clearDerived(),
        () => eng.reset(),
        () => eng.fork(),
      ];
      for (const call of closedCalls) {
        const err = captureLatticeError(call);
        assert.strictEqual(err.code, 'E_CLOSED');
        assert.strictEqual(err.kind, 'EngineClosed');
      }

      const dispEng = backend.create();
      assert.strictEqual(dispEng.closed, false);
      dispEng[DISPOSE_SYMBOL]();
      assert.strictEqual(dispEng.closed, true);

      const base = backend.create();
      base.loadProgram(`
        rel Edge(u: Str, v: Str).
        rel Reach(u: Str, v: Str).
        Reach(u, v) :- Edge(u, v).
        Reach(u, w) :- Reach(u, v), Edge(v, w).
      `);
      base.loadJsonRows('Edge', [
        { u: 'a', v: 'b' },
        { u: 'b', v: 'c' },
      ]);
      base.run();
      for (let i = 0; i < 500; i += 1) {
        const f = base.fork();
        f.loadJsonRows('Edge', [{ u: 'c', v: `n${i}` }]);
        f.run();
        f.close();
      }
      base.close();
      assert.strictEqual(backend.handles(), 0);
    });
  });
}

test('Wasm-GC alternate source loaders (Uint8Array, ArrayBuffer, WebAssembly.Module, createWasmEngine)', async (t) => {
  if (!wasmSupported) {
    t.skip('Wasm-GC builtins not supported in this Node runtime');
    return;
  }

  const fileBytes = await fs.readFile(WASM_PATH);
  const u8 = new Uint8Array(fileBytes.buffer, fileBytes.byteOffset, fileBytes.byteLength);
  const ab = u8.slice().buffer;

  const rtU8 = await loadWasmRuntime(u8);
  const e1 = rtU8.createEngine();
  e1.loadProgram('rel P(x: Int). P(1).');
  e1.run();
  assert.deepStrictEqual(e1.query('P', { intEncoding: 'number' }), [{ x: 1 }]);
  e1.close();
  assert.strictEqual(rtU8.activeHandles(), 0);

  const rtAb = await loadWasmRuntime(ab);
  const e2 = rtAb.createEngine();
  e2.loadProgram('rel P(x: Int). P(2).');
  e2.run();
  assert.deepStrictEqual(e2.query('P', { intEncoding: 'number' }), [{ x: 2 }]);
  e2.close();
  assert.strictEqual(rtAb.activeHandles(), 0);

  const compiled = await WebAssembly.compile(ab, WASM_COMPILE_OPTIONS);
  const rtMod = await loadWasmRuntime(compiled);
  const e3 = rtMod.createEngine();
  e3.loadProgram('rel P(x: Int). P(3).');
  e3.run();
  assert.deepStrictEqual(e3.query('P', { intEncoding: 'number' }), [{ x: 3 }]);
  e3.close();
  assert.strictEqual(rtMod.activeHandles(), 0);

  // file:// URL string (as returned by import.meta.resolve)
  const rtFileUrl = await loadWasmRuntime(pathToFileURL(WASM_PATH).href);
  const eFileUrl = rtFileUrl.createEngine();
  eFileUrl.loadProgram('rel P(x: Int). P(4).');
  eFileUrl.run();
  assert.deepStrictEqual(eFileUrl.query('P', { intEncoding: 'number' }), [{ x: 4 }]);
  eFileUrl.close();
  assert.strictEqual(rtFileUrl.activeHandles(), 0);

  const e4 = await createWasmEngine({ enableProvenance: true });
  assert.strictEqual(e4.backend, 'wasm-gc');
  e4.loadProgram('rel P(x: Str). P("wasm").');
  e4.run();
  assert.deepStrictEqual(e4.query('P'), [{ x: 'wasm' }]);
  assert.ok(e4.explain('P', ['wasm']) !== null);
  e4.close();
});

test('100% deterministic parity between JS ESM and Wasm-GC backends across all scenarios', (t) => {
  if (!wasmSupported) {
    t.skip('Wasm-GC builtins not supported in this Node runtime');
    return;
  }
  assert.ok(snapshots['js-esm']);
  assert.ok(snapshots['wasm-gc']);
  assert.deepStrictEqual(snapshots['wasm-gc'], snapshots['js-esm']);
});
