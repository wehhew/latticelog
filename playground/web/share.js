// Zero-dependency URL hash sharing (`#code=`) and `@latticelog/core` TypeScript
// snippet generator for the latticelog Offline Playground.
// Isomorphic ES2022: runs identically in browsers and Node 20+/24+.

export const MAX_SHARE_ENCODED_CHARS = 128 * 1024;
export const MAX_SHARE_DECODED_BYTES = 512 * 1024;

const BASE64URL_RE = /^[A-Za-z0-9\-_]+$/;

export function bytesToBase64Url(bytes) {
  let binary = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    const sub = bytes.subarray(i, Math.min(i + chunk, bytes.length));
    binary += String.fromCharCode.apply(null, sub);
  }
  const b64 =
    typeof btoa === 'function'
      ? btoa(binary)
      : Buffer.from(bytes).toString('base64');
  return b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

export function base64UrlToBytes(str) {
  if (typeof str !== 'string' || str.length === 0 || !BASE64URL_RE.test(str)) {
    throw new Error('Invalid base64url token');
  }
  const padLen = (4 - (str.length % 4)) % 4;
  const b64 = str.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat(padLen);
  if (typeof atob === 'function') {
    const binary = atob(b64);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      out[i] = binary.charCodeAt(i);
    }
    return out;
  }
  return new Uint8Array(Buffer.from(b64, 'base64'));
}

async function streamTransformBounded(inputBytes, streamCtor, format, maxBytes) {
  const ds = new streamCtor(format);
  const writer = ds.writable.getWriter();
  const writePromise = writer.write(inputBytes).then(() => writer.close());
  // Attach rejection handler immediately to avoid unhandledrejection races if reader cancels early.
  writePromise.catch(() => {});
  const reader = ds.readable.getReader();
  const chunks = [];
  let total = 0;
  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    if (value) {
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel('Share payload exceeded size limit').catch(() => {});
        throw new Error('Share payload exceeds maximum decoded size');
      }
      chunks.push(value);
    }
  }
  await writePromise;
  const out = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    out.set(c, offset);
    offset += c.byteLength;
  }
  return out;
}

function clampNarrowIters(val) {
  const n = Number(val);
  if (!Number.isFinite(n)) return 4;
  return Math.max(0, Math.min(16, Math.trunc(n)));
}

/**
 * Encodes a Playground program & runtime options into a compact URL-safe token:
 *   - `z:<base64url>` when Web `CompressionStream('deflate-raw')` shrinks the payload
 *   - `u:<base64url>` pure-JS UTF-8 base64url fallback otherwise
 */
export async function encodeSharePayload(payload, { compress = true } = {}) {
  const dsl = typeof payload?.dsl === 'string' ? payload.dsl : '';
  const body = {
    v: 1,
    d: dsl,
    pr: payload?.prov === false ? 0 : 1,
    n: clampNarrowIters(payload?.narrowIters ?? 4),
    t: typeof payload?.thresholds === 'string' ? payload.thresholds : '0,8,64,128',
  };
  if (typeof payload?.activeRel === 'string' && payload.activeRel.trim().length > 0) {
    body.r = payload.activeRel.trim();
  }
  if (typeof payload?.preset === 'string' && payload.preset.trim().length > 0) {
    body.p = payload.preset.trim();
  }

  const rawBytes = new TextEncoder().encode(JSON.stringify(body));
  if (rawBytes.byteLength > MAX_SHARE_DECODED_BYTES) {
    throw new Error('Program is too large to encode into a share link');
  }

  let token = null;
  if (compress && typeof CompressionStream === 'function') {
    try {
      const zipped = await streamTransformBounded(
        rawBytes,
        CompressionStream,
        'deflate-raw',
        MAX_SHARE_DECODED_BYTES,
      );
      if (zipped.byteLength < rawBytes.byteLength) {
        token = `z:${bytesToBase64Url(zipped)}`;
      }
    } catch {
      // Fall back to uncompressed UTF-8 base64url
    }
  }
  if (token === null) {
    token = `u:${bytesToBase64Url(rawBytes)}`;
  }
  if (token.length > MAX_SHARE_ENCODED_CHARS) {
    throw new Error('Encoded share token exceeds maximum URL hash length');
  }
  return token;
}

/**
 * Builds a canonical share URL with `#code=<token>`, removing conflicting `?preset=`/`?mode=`.
 */
export function buildShareUrl(baseHref, encodedToken) {
  const url = new URL(baseHref);
  url.searchParams.delete('preset');
  url.searchParams.delete('mode');
  url.hash = `code=${encodedToken}`;
  return url.toString();
}

/**
 * Extracts and decodes `#code=<token>` from a location hash string.
 * Returns `null` when no `#code=` fragment is present or when malformed/unsafe.
 */
export async function decodeShareHash(hashStr) {
  if (typeof hashStr !== 'string' || hashStr.length === 0) return null;
  const trimmed = hashStr.startsWith('#') ? hashStr.slice(1) : hashStr;
  if (!trimmed) return null;

  let token = null;
  if (trimmed.startsWith('code=')) {
    const amp = trimmed.indexOf('&');
    token = amp === -1 ? trimmed.slice(5) : trimmed.slice(5, amp);
  } else {
    for (const part of trimmed.split('&')) {
      if (part.startsWith('code=')) {
        token = part.slice(5);
        break;
      }
    }
  }
  if (!token) return null;

  try {
    token = decodeURIComponent(token);
  } catch {
    return null;
  }
  if (token.length < 3 || token.length > MAX_SHARE_ENCODED_CHARS) return null;

  const prefix = token.slice(0, 2);
  const b64 = token.slice(2);
  if (prefix !== 'z:' && prefix !== 'u:') return null;

  let jsonBytes;
  try {
    const raw = base64UrlToBytes(b64);
    if (prefix === 'z:') {
      if (typeof DecompressionStream !== 'function') return null;
      jsonBytes = await streamTransformBounded(
        raw,
        DecompressionStream,
        'deflate-raw',
        MAX_SHARE_DECODED_BYTES,
      );
    } else {
      if (raw.byteLength > MAX_SHARE_DECODED_BYTES) return null;
      jsonBytes = raw;
    }
  } catch {
    return null;
  }

  let parsed;
  try {
    parsed = JSON.parse(new TextDecoder().decode(jsonBytes));
  } catch {
    return null;
  }

  if (!parsed || typeof parsed !== 'object' || parsed.v !== 1 || typeof parsed.d !== 'string') {
    return null;
  }

  return {
    dsl: parsed.d,
    prov: parsed.pr !== 0,
    narrowIters: clampNarrowIters(parsed.n ?? 4),
    thresholds: typeof parsed.t === 'string' ? parsed.t : '0,8,64,128',
    activeRel: typeof parsed.r === 'string' && parsed.r.length > 0 ? parsed.r : null,
    preset: typeof parsed.p === 'string' && parsed.p.length > 0 ? parsed.p : null,
  };
}

function escapeTemplateLiteral(src) {
  return String(src ?? '')
    .replace(/\\/g, '\\\\')
    .replace(/`/g, '\\`')
    .replace(/\$\{/g, '\\${');
}

const I64_MIN = -(1n << 63n);
const I64_MAX = (1n << 63n) - 1n;

export function parseThresholdsCsv(csv) {
  const out = [];
  for (const part of String(csv ?? '').split(/[,\s]+/)) {
    const s = part.trim();
    if (!s || !/^[+-]?\d+$/.test(s)) continue;
    try {
      const bi = BigInt(s);
      if (bi < I64_MIN || bi > I64_MAX) continue;
      const n = Number(bi);
      out.push(Number.isSafeInteger(n) ? n : bi.toString());
    } catch {
      // Ignore malformed integer token
    }
  }
  return out;
}

/**
 * Generates a runnable TypeScript snippet targeting `@latticelog/core`.
 */
export function generateCoreTsSnippet({
  dsl = '',
  activeRel = null,
  prov = true,
  narrowIters = 4,
  thresholds = '0,8,64,128',
} = {}) {
  const safeDsl = escapeTemplateLiteral(dsl);
  const relName =
    typeof activeRel === 'string' && /^[A-Z][A-Za-z0-9_]*$/.test(activeRel)
      ? activeRel
      : null;
  const parsedThresh = parseThresholdsCsv(thresholds);
  const configLines = [`  enableProvenance: ${prov ? 'true' : 'false'},`];
  const clampedNarrow = clampNarrowIters(narrowIters);
  if (clampedNarrow !== 0 || parsedThresh.length > 0) {
    // Match playground/bridge.mbt (`widen_delay=2`) so widened/narrowed intervals agree
    configLines.push(`  widenDelay: 2,`);
  }
  if (clampedNarrow !== 0) {
    configLines.push(`  narrowIterations: ${clampedNarrow},`);
  }
  if (parsedThresh.length > 0) {
    const formatted = parsedThresh.map((v) => (typeof v === 'string' ? JSON.stringify(v) : String(v)));
    configLines.push(`  widenThresholds: [${formatted.join(', ')}],`);
  }

  const queryBlock = relName
    ? [
        `  const rows = engine.query(${JSON.stringify(relName)});`,
        `  console.log(${JSON.stringify(relName + ' rows:')}, rows);`,
        ...(prov
          ? [
              `  if (rows.length > 0) {`,
              `    const schema = engine.explainPlan().relations.find((s) => s.name === ${JSON.stringify(relName)});`,
              `    if (schema) {`,
              `      const key = schema.key_cols.map(([col]) => rows[0][col]);`,
              `      console.log('Proof DAG:', engine.explain(${JSON.stringify(relName)}, key));`,
              `    }`,
              `  }`,
            ]
          : []),
      ]
    : [
        `  for (const schema of engine.explainPlan().relations) {`,
        `    console.log(schema.name, engine.query(schema.name));`,
        `  }`,
      ];

  return [
    `import { Engine } from '@latticelog/core';`,
    ``,
    `const DSL = \`${safeDsl}\`;`,
    ``,
    `const engine = new Engine({`,
    ...configLines,
    `});`,
    ``,
    `try {`,
    `  engine.loadProgram(DSL);`,
    `  const stats = engine.run();`,
    `  console.log('RunStats:', stats);`,
    ``,
    ...queryBlock,
    `} finally {`,
    `  engine.dispose();`,
    `}`,
    ``,
  ].join('\n');
}
