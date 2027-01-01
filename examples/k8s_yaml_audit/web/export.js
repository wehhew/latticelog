// Zero-dependency standalone SVG Proof DAG serializer and SARIF 2.1.0 report
// generator for the latticelog × moonmark Kubernetes YAML RBAC Auditor.

import {
  NODE_STYLES,
  computeDagLayout,
  getNodeSummaryLines,
  truncateLabel,
} from './dag.js';
import { I18N, NODE_TYPE_META } from './i18n.js';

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

export function buildStandaloneProofDagSvg(
  dag,
  { lang = 'en', title = 'latticelog × moonmark Proof DAG' } = {},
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
    `  <text class="dag-footer" x="20" y="${svgH - 11}">${escapeXml(`${title} · ${countText} · wehhew/latticelog × yuxuan-fan/moonmark`)}</text>`,
  );
  lines.push(`</svg>`);
  return `${lines.join('\n')}\n`;
}

export function riskSeverity(riskType) {
  switch (String(riskType || '')) {
    case 'wildcard_verb':
    case 'wildcard_resource':
      return 100;
    case 'wildcard_non_resource':
      return 95;
    case 'pods_exec':
      return 90;
    case 'secrets_write':
      return 80;
    case 'secrets_read':
      return 50;
    default:
      return 50;
  }
}

function normalizeArtifactUri(raw, fallback = 'manifest.yaml') {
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

export function formatK8sSubject(kind, ns, name, bindingKind) {
  if (ns) return `${ns}/${name}`;
  if (kind === 'Group') return `<cluster>/${name}`;
  if (bindingKind === 'RoleBinding') return `<default-ns>/${name}`;
  return `<unspecified-ns>/${name}`;
}

export function buildK8sSarifReport({
  auditData = null,
  sourceName = 'manifest.yaml',
  engineVersion = '0.3.0',
} = {}) {
  const rules = [];
  const ruleIndexById = new Map();
  const results = [];
  const artifactUri = normalizeArtifactUri(sourceName, 'manifest.yaml');

  const ensureRule = (riskType, sev) => {
    const id = `LL-K8S-${String(riskType || 'RBAC').toUpperCase()}`;
    if (ruleIndexById.has(id)) return ruleIndexById.get(id);
    const idx = rules.length;
    ruleIndexById.set(id, idx);
    rules.push({
      id,
      name: String(riskType || 'K8sRbacRisk'),
      shortDescription: { text: `Kubernetes RBAC high-risk grant (${riskType})` },
      fullDescription: {
        text: `Derived by wehhew/latticelog over yuxuan-fan/moonmark YAML 1.2 parse: severity ${sev}.`,
      },
      defaultConfiguration: { level: sev >= 80 ? 'error' : 'warning' },
      properties: { tags: ['security', 'kubernetes', 'rbac'], severityScore: sev },
    });
    return idx;
  };

  for (const row of auditData?.high_risk_bindings || []) {
    const sev = riskSeverity(row.risk_type);
    const ruleIndex = ensureRule(row.risk_type, sev);
    const ruleId = rules[ruleIndex].id;
    const subjLabel = formatK8sSubject(row.subj_kind, row.subj_ns, row.subj_name, row.b_kind);
    results.push({
      ruleId,
      ruleIndex,
      level: sev >= 80 ? 'error' : 'warning',
      message: {
        text: `${row.subj_kind} ${subjLabel} granted ${row.risk_type} (${row.resource}:${row.verb}) via ${row.b_kind}/${row.b_name} -> ${row.role_kind}/${row.role_name}.`,
      },
      locations: [
        {
          physicalLocation: {
            artifactLocation: { uri: artifactUri },
          },
          logicalLocations: [
            {
              name: `${row.subj_kind}:${subjLabel}`,
              fullyQualifiedName: `${row.b_kind}/${row.b_name} -> ${row.role_kind}/${row.role_name}`,
              kind: 'resource',
            },
          ],
        },
      ],
      properties: {
        relation: 'HighRiskBinding',
        severityScore: sev,
        ...row,
      },
    });
  }

  return {
    $schema: 'https://json.schemastore.org/sarif-2.1.0.json',
    version: '2.1.0',
    runs: [
      {
        tool: {
          driver: {
            name: 'latticelog-k8s-audit',
            fullName: 'latticelog × moonmark Offline Kubernetes YAML RBAC Auditor',
            informationUri: 'https://wehhew.github.io/latticelog/k8s-audit/',
            semanticVersion: String(engineVersion || '0.3.0'),
            rules,
          },
        },
        results,
      },
    ],
  };
}
