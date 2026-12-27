// Zero-dependency standalone SVG Proof DAG serializer and SARIF 2.1.0 report
// generator for the latticelog Offline Playground.
// Isomorphic ES2022: runs identically in browsers and Node 20+/24+.

import {
  NODE_STYLES,
  computeDagLayout,
  formatProofValue,
  getNodeSummaryLines,
  truncateLabel,
} from './dag.js';
import { I18N, NODE_TYPE_META } from './i18n.js';

// XML 1.0 illegal control chars (except \t, \n, \r) plus noncharacters U+FFFE/U+FFFF.
// eslint-disable-next-line no-control-regex
const XML_ILLEGAL_CTRL_RE = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF]/g;

function escapeXml(str) {
  return String(str ?? '')
    .replace(XML_ILLEGAL_CTRL_RE, '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

/**
 * Serializes a Proof DAG JSON object into a self-contained, crisp standalone
 * `.svg` document with inline styles and zero external asset dependencies.
 */
export function buildStandaloneProofDagSvg(
  dag,
  { lang = 'en', title = 'latticelog Proof DAG' } = {},
) {
  const layout = computeDagLayout(dag);
  if (!layout) {
    throw new Error('Cannot export SVG: Proof DAG has no nodes');
  }
  const { ids, rootId, nodesMap, depsMap, pos, nodeW, nodeH, totalW, totalH } = layout;
  const isZh = lang === 'zh';
  const dict = I18N[isZh ? 'zh' : 'en'] || I18N.en;
  const typeMetaMap = NODE_TYPE_META[isZh ? 'zh' : 'en'] || NODE_TYPE_META.en;

  const footerH = 30;
  const svgW = Math.ceil(totalW);
  const svgH = Math.ceil(totalH + footerH);

  const lines = [
    `<?xml version="1.0" encoding="UTF-8"?>`,
    `<svg xmlns="http://www.w3.org/2000/svg" width="${svgW}" height="${svgH}" viewBox="0 0 ${svgW} ${svgH}" role="img" aria-label="${escapeXml(title)}">`,
    `  <title>${escapeXml(title)}</title>`,
    `  <style>`,
    `    text { font-family: ui-monospace, "SF Mono", Menlo, Consolas, monospace; }`,
    `    .dag-bg { fill: #0B0D10; }`,
    `    .dag-footer { fill: #8B949E; font-size: 11px; }`,
    `    .dag-edge { fill: none; stroke-width: 1.3; stroke-opacity: 0.78; }`,
    `  </style>`,
    `  <defs>`,
    `    <pattern id="dot-grid" width="18" height="18" patternUnits="userSpaceOnUse">`,
    `      <circle cx="1" cy="1" r="0.9" fill="rgba(255,255,255,0.07)" />`,
    `    </pattern>`,
  ];

  const markers = [
    ['arrow-premise', '#475569'],
    ['arrow-negation', '#DB61A2'],
    ['arrow-join', '#A371F7'],
    ['arrow-widen', '#D9822B'],
    ['arrow-narrow', '#3FB950'],
    ['arrow-active', '#58A6FF'],
  ];
  for (const [mid, color] of markers) {
    lines.push(
      `    <marker id="${mid}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="5.5" markerHeight="5.5" orient="auto-start-reverse">`,
      `      <path d="M 0 1.2 L 9 5 L 0 8.8 z" fill="${color}" />`,
      `    </marker>`,
    );
  }
  lines.push(`  </defs>`);
  lines.push(`  <rect class="dag-bg" x="0" y="0" width="${svgW}" height="${svgH}" />`);
  lines.push(`  <rect x="0" y="0" width="${svgW}" height="${svgH}" fill="url(#dot-grid)" />`);
  lines.push(`  <g class="dag-edges">`);

  for (const id of ids) {
    const target = pos.get(id);
    for (const dep of depsMap.get(id) || []) {
      const src = pos.get(dep.id);
      if (!src || !target) continue;
      const distY = target.topY - src.botY;
      const dy = Math.max(18, Math.min(54, Math.abs(distY) * 0.52));
      const d = `M ${src.cx} ${src.botY} C ${src.cx} ${src.botY + dy}, ${target.cx} ${target.topY - dy}, ${target.cx} ${target.topY - 2}`;

      let stroke = 'rgba(148, 163, 184, 0.44)';
      let marker = 'url(#arrow-premise)';
      let dash = '';
      if (dep.kind === 'negation') {
        stroke = NODE_STYLES.NegatedAbsence.edge;
        marker = 'url(#arrow-negation)';
        dash = ' stroke-dasharray="4 3"';
      } else if (dep.kind === 'join') {
        stroke = NODE_STYLES.LatticeJoin.edge;
        marker = 'url(#arrow-join)';
      } else if (dep.kind === 'widen-prev' || dep.kind === 'widen-trig') {
        stroke = NODE_STYLES.Widened.edge;
        marker = 'url(#arrow-widen)';
      } else if (dep.kind === 'narrow-prior' || dep.kind === 'narrow-rhs') {
        stroke = NODE_STYLES.Narrowed.edge;
        marker = 'url(#arrow-narrow)';
        if (dep.kind === 'narrow-rhs') dash = ' stroke-dasharray="4 3"';
      }
      lines.push(
        `    <path class="dag-edge" d="${d}" stroke="${stroke}" marker-end="${marker}"${dash} data-from="${dep.id}" data-to="${id}" />`,
      );
    }
  }
  lines.push(`  </g>`);
  lines.push(`  <g class="dag-nodes">`);

  for (const id of ids) {
    const node = nodesMap[String(id)];
    const p = pos.get(id);
    const st = NODE_STYLES[node.type] || NODE_STYLES.EdbFact;
    const meta = typeMetaMap[node.type] || typeMetaMap.EdbFact;
    const isRoot = id === rootId;
    const summary = getNodeSummaryLines(id, node);
    const relPart = summary.rel ? ` · ${summary.rel}` : '';
    const badgeLabel = truncateLabel(
      isRoot
        ? `#${id} · ${meta.short}${relPart} · ${dict.svgRootSuffix}`
        : `#${id} · ${meta.short}${relPart}`,
      34,
    );

    lines.push(
      `    <g transform="translate(${p.x.toFixed(1)}, ${p.y.toFixed(1)})" data-node-id="${id}" data-node-type="${escapeXml(node.type)}">`,
      `      <rect x="0" y="0" width="${nodeW}" height="${nodeH}" rx="4" fill="${isRoot ? '#181E27' : '#141820'}" stroke="${isRoot ? 'rgba(255,255,255,0.32)' : 'rgba(255,255,255,0.12)'}" stroke-width="${isRoot ? '1.4' : '1'}" />`,
      `      <rect x="0" y="0" width="3" height="${nodeH}" rx="1.5" fill="${st.accent}" />`,
      `      <text x="11" y="16" fill="${st.label}" font-size="10" font-weight="600">${escapeXml(badgeLabel)}</text>`,
      `      <text x="11" y="34" fill="#E6EDF3" font-size="11.5" font-weight="600">${escapeXml(truncateLabel(summary.title, 33))}</text>`,
      `      <text x="11" y="49" fill="#8B949E" font-size="10.5">${escapeXml(truncateLabel(summary.sub, 35))}</text>`,
      `    </g>`,
    );
  }
  lines.push(`  </g>`);
  const countText = isZh ? `${ids.length} 个节点` : `${ids.length} nodes`;
  lines.push(
    `  <text class="dag-footer" x="20" y="${svgH - 11}">${escapeXml(`${title} · ${countText} · wehhew/latticelog`)}</text>`,
  );
  lines.push(`</svg>`);
  return `${lines.join('\n')}\n`;
}

function severityToSarifLevel(sev) {
  const s = String(sev || '').toLowerCase();
  if (s === 'critical' || s === 'high' || s === 'error') return 'error';
  if (s === 'medium' || s === 'warn' || s === 'warning') return 'warning';
  return 'note';
}

/**
 * Normalizes a file path into a strictly RFC 3986 valid relative URI reference
 * (required by SARIF 2.1.0 `artifactLocation.uri` format: `uri-reference`).
 */
export function normalizeArtifactUri(raw, fallback = 'manifest.json') {
  const cleaned = String(raw || '')
    .trim()
    .replace(/\\/g, '/')
    .replace(/^\/+/, '');
  const segs = cleaned
    .split('/')
    .map((seg) => seg.trim())
    .filter((seg) => seg.length > 0 && seg !== '.' && seg !== '..')
    .map((seg) => encodeURIComponent(seg));
  return segs.length > 0 ? segs.join('/') : fallback;
}

const PG_ALERT_REL_RE =
  /^(DenyReason|VulnImpact|LicenseConflict|CopyleftRisk|SlaBreach|BlockedByDeny|TaintAlert|OutOfBoundsAlert|DivZeroAlert|.*Alert|.*Violation|.*Conflict|.*Risk|.*Breach|.*Deny.*)$/;

/**
 * Generates a schema-valid SARIF 2.1.0 JSON report from either Audit mode
 * (`auditData`) or Playground mode (`pgData`).
 */
export function buildSarifReport({
  mode = 'audit',
  auditData = null,
  pgData = null,
  activeRel = null,
  sourceName = null,
  engineVersion = '0.2.2',
} = {}) {
  const rules = [];
  const ruleIndexById = new Map();
  const results = [];

  const ensureRule = (id, name, shortText, fullText, defaultLevel, tags = []) => {
    if (ruleIndexById.has(id)) return ruleIndexById.get(id);
    const idx = rules.length;
    ruleIndexById.set(id, idx);
    rules.push({
      id,
      name,
      shortDescription: { text: shortText },
      fullDescription: { text: fullText },
      defaultConfiguration: { level: defaultLevel },
      properties: { tags },
    });
    return idx;
  };

  if (mode === 'audit' && auditData) {
    const artifactUri = normalizeArtifactUri(sourceName, 'package-lock.json');
    const cveSummaries = new Map();
    for (const c of auditData.cves || []) {
      cveSummaries.set(`${c.pkg}\0${c.cve}`, c.summary || '');
    }

    for (const v of auditData.vuln_impacts || []) {
      const ruleId = 'LL-SBOM-CVE';
      const ruleIndex = ensureRule(
        ruleId,
        'ReachableProductionCve',
        'Reachable production dependency vulnerability',
        'A production-reachable package inherits an active (non-VEX-exempt) CVE along the dependency graph.',
        'error',
        ['security', 'sbom', 'cve'],
      );
      const level = severityToSarifLevel(v.sev);
      const summary = cveSummaries.get(`${v.origin_pkg}\0${v.cve}`) || '';
      const msgText = summary
        ? `${v.cve} (${v.sev}) impacts production package ${v.pkg} via ${v.origin_pkg}: ${summary}`
        : `${v.cve} (${v.sev}) impacts production package ${v.pkg} via ${v.origin_pkg}.`;
      results.push({
        ruleId,
        ruleIndex,
        level,
        message: { text: msgText },
        locations: [
          {
            physicalLocation: {
              artifactLocation: { uri: artifactUri },
            },
            logicalLocations: [
              { name: String(v.pkg), fullyQualifiedName: String(v.pkg), kind: 'module' },
            ],
          },
        ],
        properties: {
          relation: 'VulnImpact',
          cve: String(v.cve),
          severity: String(v.sev),
          package: String(v.pkg),
          originPackage: String(v.origin_pkg),
          ...(summary ? { summary } : {}),
        },
      });
    }

    for (const c of auditData.license_conflicts || []) {
      const ruleId = 'LL-SBOM-LIC-CONFLICT';
      const ruleIndex = ensureRule(
        ruleId,
        'PermissiveRootCopyleftConflict',
        'Strong copyleft license conflict on permissive root',
        'A permissive-licensed root package transitively depends on a strong copyleft production dependency.',
        'error',
        ['compliance', 'license', 'sbom'],
      );
      results.push({
        ruleId,
        ruleIndex,
        level: 'error',
        message: {
          text: `Permissive root ${c.root} (${c.root_lic}) transitively inherits strong copyleft license ${c.bad_lic}.`,
        },
        locations: [
          {
            physicalLocation: {
              artifactLocation: { uri: artifactUri },
            },
            logicalLocations: [
              { name: String(c.root), fullyQualifiedName: String(c.root), kind: 'module' },
            ],
          },
        ],
        properties: {
          relation: 'LicenseConflict',
          root: String(c.root),
          rootLicense: String(c.root_lic),
          conflictingLicense: String(c.bad_lic),
        },
      });
    }

    for (const r of auditData.copyleft_risks || []) {
      const ruleId = 'LL-SBOM-COPYLEFT';
      const ruleIndex = ensureRule(
        ruleId,
        'TransitiveStrongCopyleft',
        'Transitive strong copyleft dependency',
        'Production package transitively carries a strong copyleft license in its SetUnion license set.',
        'warning',
        ['compliance', 'license', 'sbom'],
      );
      results.push({
        ruleId,
        ruleIndex,
        level: 'warning',
        message: {
          text: `Production package ${r.pkg} carries transitive strong copyleft license ${r.lic}.`,
        },
        locations: [
          {
            physicalLocation: {
              artifactLocation: { uri: artifactUri },
            },
            logicalLocations: [
              { name: String(r.pkg), fullyQualifiedName: String(r.pkg), kind: 'module' },
            ],
          },
        ],
        properties: {
          relation: 'CopyleftRisk',
          package: String(r.pkg),
          license: String(r.lic),
        },
      });
    }
  } else if (pgData && Array.isArray(pgData.relations)) {
    const defaultPgUri = normalizeArtifactUri(sourceName || 'playground.dl', 'playground.dl');
    const alertRels = pgData.relations.filter(
      (r) => Array.isArray(r.rows) && r.rows.length > 0 && PG_ALERT_REL_RE.test(r.name),
    );
    const chosen =
      alertRels.length > 0
        ? alertRels
        : pgData.relations.filter((r) => r.name === activeRel && Array.isArray(r.rows) && r.rows.length > 0);

    for (const rel of chosen) {
      const ruleId = `LL-PG-${rel.name}`;
      const defaultLevel = /Deny|Vuln|Conflict|Alert|Violation|Breach/i.test(rel.name)
        ? 'error'
        : /Risk|Warn/i.test(rel.name)
          ? 'warning'
          : 'note';
      const ruleIndex = ensureRule(
        ruleId,
        rel.name,
        `Derived Datalog finding in ${rel.name}`,
        `Tuple derived in relation ${rel.name}(${(rel.cols || []).join(', ')}).`,
        defaultLevel,
        ['datalog', 'playground'],
      );

      for (const row of rel.rows) {
        const kvPairs = (rel.cols || []).map((c) => `${c}=${formatProofValue(row[c])}`);
        const rowFile = typeof row.file === 'string' && row.file.trim().length > 0 ? row.file : null;
        const lineNum = Number(row.line);
        const phys = {
          artifactLocation: { uri: rowFile ? normalizeArtifactUri(rowFile, defaultPgUri) : defaultPgUri },
        };
        if (Number.isInteger(lineNum) && lineNum >= 1) {
          phys.region = { startLine: lineNum };
        }
        const level = row.sev ? severityToSarifLevel(row.sev) : defaultLevel;
        results.push({
          ruleId,
          ruleIndex,
          level,
          message: { text: `${rel.name}(${kvPairs.join(', ')})` },
          locations: [{ physicalLocation: phys }],
          properties: {
            relation: rel.name,
            tuple: row,
          },
        });
      }
    }
  }

  return {
    $schema: 'https://json.schemastore.org/sarif-2.1.0.json',
    version: '2.1.0',
    runs: [
      {
        tool: {
          driver: {
            name: 'latticelog',
            fullName: 'latticelog Lattice Datalog Auditor',
            informationUri: 'https://wehhew.github.io/latticelog/',
            semanticVersion: String(engineVersion || '0.2.2'),
            rules,
          },
        },
        results,
      },
    ],
  };
}
