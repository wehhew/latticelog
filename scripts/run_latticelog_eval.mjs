#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');
const DEFAULT_MODULE = path.join(
  REPO_ROOT,
  'tools',
  'souffle_diff',
  '_build',
  'js',
  'debug',
  'build',
  'wehhew',
  'souffle_diff',
  'souffle_diff.js',
);

function parseArgs(argv) {
  let modulePath = DEFAULT_MODULE;
  let inputPath = null;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--module' && i + 1 < argv.length) {
      modulePath = path.resolve(argv[++i]);
    } else if (arg === '--input' && i + 1 < argv.length) {
      inputPath = path.resolve(argv[++i]);
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        'Usage: node scripts/run_latticelog_eval.mjs [--module <js>] [--input <json>]',
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return { modulePath, inputPath };
}

function readStdin() {
  return new Promise((resolve, reject) => {
    const chunks = [];
    process.stdin.on('data', (c) => chunks.push(c));
    process.stdin.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    process.stdin.on('error', reject);
  });
}

async function main() {
  const { modulePath, inputPath } = parseArgs(process.argv.slice(2));
  if (!fs.existsSync(modulePath)) {
    throw new Error(
      `Compiled souffle_diff module not found at ${modulePath}. Run \`moon -C tools/souffle_diff build --target js\` first.`,
    );
  }

  const rawInput = inputPath
    ? fs.readFileSync(inputPath, 'utf8')
    : await readStdin();
  const payload = JSON.parse(rawInput);
  const requests = Array.isArray(payload) ? payload : [payload];

  const mod = await import(pathToFileURL(modulePath).href);
  if (typeof mod.eval_program !== 'function') {
    throw new Error(`Expected exported function \`eval_program\` in ${modulePath}`);
  }

  const t0 = performance.now();
  const results = requests.map((req) => JSON.parse(mod.eval_program(JSON.stringify(req))));
  const elapsedMs = Number((performance.now() - t0).toFixed(2));

  if (Array.isArray(payload)) {
    process.stdout.write(`${JSON.stringify({ elapsed_ms: elapsedMs, results })}\n`);
  } else {
    const single = results[0];
    single.elapsed_ms = elapsedMs;
    process.stdout.write(`${JSON.stringify(single)}\n`);
  }
}

main().catch((err) => {
  process.stderr.write(`${err instanceof Error ? err.stack || err.message : String(err)}\n`);
  process.exit(2);
});
