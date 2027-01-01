// Zero-dependency pure-SVG layered topological Proof DAG viewer.
// Mirrors playground/web/dag.js (Carbon Graphite & Swiss Editorial aesthetic).
// Strictly zero innerHTML: every DOM node is constructed via createElement / createElementNS + textContent.

import { I18N, NODE_TYPE_META } from './i18n.js';

const SVG_NS = 'http://www.w3.org/2000/svg';

export const NODE_STYLES = {
  EdbFact: {
    accent: '#58A6FF',
    label: '#93CCFF',
    edge: '#3B6EA5',
  },
  RuleDerivation: {
    accent: '#7D90A4',
    label: '#B4C5D6',
    edge: '#475569',
  },
  LatticeJoin: {
    accent: '#A371F7',
    label: '#D2B8FF',
    edge: '#7C4DFF',
  },
  Widened: {
    accent: '#D9822B',
    label: '#F5BC7A',
    edge: '#B56B22',
  },
  Narrowed: {
    accent: '#3FB950',
    label: '#80E28C',
    edge: '#2F9440',
  },
  NegatedAbsence: {
    accent: '#DB61A2',
    label: '#F4A7D0',
    edge: '#B84B86',
  },
};

export function formatProofValue(v) {
  if (v === null || v === undefined) return 'null';
  if (typeof v === 'string' || typeof v === 'number' || typeof v === 'boolean') {
    return String(v);
  }
  if (Array.isArray(v)) {
    return `{${v.map(formatProofValue).join(', ')}}`;
  }
  if (typeof v === 'object') {
    if ('$set' in v && Array.isArray(v.$set)) {
      return `{${v.$set.map(formatProofValue).join(', ')}}`;
    }
    if ('$interval' in v) {
      const iv = v.$interval;
      if (iv === 'empty') return '∅';
      const lo = iv.lo === null || iv.lo === undefined ? '-∞' : iv.lo;
      const hi = iv.hi === null || iv.hi === undefined ? '+∞' : iv.hi;
      return `[${lo}, ${hi}]`;
    }
    if ('$top' in v) return '⊤ (Top)';
    if ('$custom' in v) {
      const tag = v.$custom;
      const payload =
        typeof v.payload === 'string' && v.payload.length > 0 ? `:0x${v.payload}` : '';
      return `Custom(#${tag}${payload})`;
    }
  }
  return JSON.stringify(v);
}

export function truncateLabel(s, maxLen) {
  if (!s) return '';
  return s.length <= maxLen ? s : `${s.slice(0, maxLen - 1)}…`;
}

function truncate(s, maxLen) {
  return truncateLabel(s, maxLen);
}

export function getNodeDeps(node) {
  const deps = [];
  if (!node) return deps;
  if (node.type === 'RuleDerivation') {
    for (const p of node.premises || []) deps.push({ id: Number(p), kind: 'premise' });
    for (const n of node.negations || []) deps.push({ id: Number(n), kind: 'negation' });
  } else if (node.type === 'LatticeJoin') {
    for (const inp of node.inputs || []) deps.push({ id: Number(inp), kind: 'join' });
  } else if (node.type === 'Widened') {
    if (node.prev_node !== undefined) deps.push({ id: Number(node.prev_node), kind: 'widen-prev' });
    if (node.trigger_node !== undefined) deps.push({ id: Number(node.trigger_node), kind: 'widen-trig' });
  } else if (node.type === 'Narrowed') {
    if (node.prior_node !== undefined) deps.push({ id: Number(node.prior_node), kind: 'narrow-prior' });
    if (node.rhs_node !== undefined) deps.push({ id: Number(node.rhs_node), kind: 'narrow-rhs' });
  }
  return deps;
}

function formatK8sRelSummary(rel, keys, val) {
  if (rel === 'HighRiskBinding' && keys.length >= 11) {
    const subj = keys[1] ? `${keys[1]}/${keys[2]}` : keys[2];
    return { rel, title: `${subj} · ${keys[8]}`, sub: `${keys[7]} → ${keys[9]}:${keys[10]}` };
  }
  if (rel === 'EffectiveGrant' && keys.length >= 12) {
    const subj = keys[1] ? `${keys[1]}/${keys[2]}` : keys[2];
    return { rel, title: `${subj} (${keys[11]})`, sub: `${keys[8]} · ${keys[9]}:${keys[10]}` };
  }
  if (rel === 'SubjectMaxRisk' && keys.length >= 3) {
    const subj = keys[1] ? `${keys[1]}/${keys[2]}` : keys[2];
    return { rel, title: `${keys[0]} ${subj}`, sub: val !== undefined ? `max_sev = ${val}` : '' };
  }
  if (rel === 'DangerousPerm' && keys.length >= 7) {
    return { rel, title: `${keys[2]} · ${keys[3]}`, sub: `${keys[4]}:${keys[5]} (sev ${keys[6]})` };
  }
  if (rel === 'RoleRule' && keys.length >= 6) {
    return { rel, title: `${keys[0]}/${keys[2]}`, sub: `${keys[4]} · verb ${keys[5]}` };
  }
  if (rel === 'NonResRule' && keys.length >= 5) {
    return { rel, title: `${keys[0]}/${keys[2]}`, sub: `${keys[3]} · verb ${keys[4]}` };
  }
  if (rel === 'Binding' && keys.length >= 5) {
    return { rel, title: `${keys[0]}/${keys[2]}`, sub: `→ ${keys[3]}/${keys[4]}` };
  }
  if (rel === 'BindingSubject' && keys.length >= 6) {
    const subj = keys[4] ? `${keys[4]}/${keys[5]}` : keys[5];
    return { rel, title: `${keys[3]} ${subj}`, sub: `via ${keys[0]}/${keys[2]}` };
  }
  if (rel === 'K8sObj' && keys.length >= 4) {
    return { rel, title: `doc#${keys[0]} · ${keys[1]}`, sub: keys[3] ? `${keys[3]}/${keys[2]}` : keys[2] };
  }
  if (rel === 'EffectiveObjNs' && keys.length >= 2) {
    return { rel, title: `doc#${keys[0]}`, sub: `ns = ${keys[1] || '(cluster/none)'}` };
  }
  if (rel === 'DefaultNamespace' && keys.length >= 1) {
    return { rel, title: `default_ns = "${keys[0]}"`, sub: 'CLI / -n' };
  }
  if (rel === 'RawBindingRef' && keys.length >= 3) {
    return { rel, title: `doc#${keys[0]} roleRef`, sub: `${keys[1]}/${keys[2]}` };
  }
  if (rel === 'RawBindingSubject' && keys.length >= 4) {
    const subj = keys[3] ? `${keys[3]}/${keys[2]}` : keys[2];
    return { rel, title: `doc#${keys[0]} subject`, sub: `${keys[1]} ${subj}` };
  }
  if ((rel === 'RawRuleResource' || rel === 'RawRuleVerb' || rel === 'RawRuleApiGroup' || rel === 'RawRuleNonRes') && keys.length >= 3) {
    return { rel, title: `doc#${keys[0]} rule#${keys[1]}`, sub: `"${keys[2]}"` };
  }
  return null;
}

export function getNodeSummaryLines(id, node) {
  if (node.type === 'EdbFact') {
    const keys = (node.key || []).map(formatProofValue);
    const valStr = node.value !== undefined ? formatProofValue(node.value) : undefined;
    const custom = formatK8sRelSummary(node.rel, keys, valStr);
    if (custom) return custom;
    const title = keys[0] ?? node.rel;
    let sub = valStr !== undefined ? `= ${valStr}` : `epoch ${node.epoch}`;
    if (keys.length >= 2) {
      sub = `→ ${keys.slice(1).join(' · ')}`;
    }
    return { rel: node.rel, title, sub };
  }
  if (node.type === 'RuleDerivation') {
    const h = node.head || {};
    const keys = (h.key || []).map(formatProofValue);
    const valStr = h.value !== undefined ? formatProofValue(h.value) : undefined;
    const custom = formatK8sRelSummary(h.rel || '?', keys, valStr);
    if (custom) return custom;
    const title = keys[0] ?? (h.rel || '?');
    let sub = valStr !== undefined ? `= ${valStr}` : `rule #${node.rule_id}`;
    if (keys.length >= 2) {
      sub = `← ${keys.slice(1).join(' · ')}`;
    }
    return { rel: h.rel || '?', title, sub };
  }
  if (node.type === 'LatticeJoin') {
    const keys = (node.key || []).map(formatProofValue);
    const valStr = formatProofValue(node.value);
    const title =
      node.rel === 'SubjectMaxRisk' && keys.length >= 3
        ? `${keys[0]} ${keys[1] ? `${keys[1]}/${keys[2]}` : keys[2]}`
        : keys.join(' · ') || node.rel;
    return {
      rel: node.rel,
      title,
      sub: `⊔ Max = ${valStr}`,
    };
  }
  if (node.type === 'Widened') {
    const keys = (node.key || []).map(formatProofValue);
    return {
      rel: node.rel,
      title: keys.join(' · ') || node.rel,
      sub: `∇ ${formatProofValue(node.widened_value)} (k=${node.threshold_k})`,
    };
  }
  if (node.type === 'Narrowed') {
    const keys = (node.key || []).map(formatProofValue);
    return {
      rel: node.rel,
      title: keys.join(' · ') || node.rel,
      sub: `Δ ${formatProofValue(node.narrowed_value)} (step ${node.step})`,
    };
  }
  if (node.type === 'NegatedAbsence') {
    const pat = (node.key_pattern || []).map(formatProofValue);
    const label =
      node.rel === 'ExemptSA' && pat.length >= 2
        ? `${pat[0] || '(no-ns)'}/${pat[1]}`
        : pat.join(' · ') || node.rel;
    return {
      rel: `not ${node.rel}`,
      title: label,
      sub: node.reason || 'absent',
    };
  }
  return { rel: node.type || 'Node', title: `#${id}`, sub: '' };
}

export function computeDagLayout(dag) {
  if (!dag || !dag.nodes || Object.keys(dag.nodes).length === 0) {
    return null;
  }
  const nodesMap = dag.nodes;
  const ids = Object.keys(nodesMap)
    .map((k) => Number(k))
    .sort((a, b) => a - b);
  const rootId = Number(dag.root);

  const presentTypes = new Set();
  for (const id of ids) {
    const n = nodesMap[String(id)];
    if (n && n.type) presentTypes.add(n.type);
  }

  const depth = new Map();
  const depsMap = new Map();
  const parentsMap = new Map();
  for (const id of ids) parentsMap.set(id, []);

  for (const id of ids) {
    const deps = getNodeDeps(nodesMap[String(id)]).filter((d) => nodesMap[String(d.id)]);
    depsMap.set(id, deps);
    let d = 0;
    for (const dep of deps) {
      d = Math.max(d, (depth.get(dep.id) ?? 0) + 1);
      parentsMap.get(dep.id)?.push(id);
    }
    depth.set(id, d);
  }

  const maxDepth = Math.max(0, ...depth.values());
  const rawLayers = Array.from({ length: maxDepth + 1 }, () => []);
  for (const id of ids) {
    rawLayers[depth.get(id)].push(id);
  }

  const xIndex = new Map();
  rawLayers[0].forEach((id, idx) => xIndex.set(id, idx));
  for (let l = 1; l <= maxDepth; l++) {
    rawLayers[l].sort((a, b) => {
      const da = depsMap.get(a);
      const db = depsMap.get(b);
      const avgA = da.length ? da.reduce((s, x) => s + (xIndex.get(x.id) ?? 0), 0) / da.length : 0;
      const avgB = db.length ? db.reduce((s, x) => s + (xIndex.get(x.id) ?? 0), 0) / db.length : 0;
      return avgA - avgB || a - b;
    });
    rawLayers[l].forEach((id, idx) => xIndex.set(id, idx));
  }

  const MAX_PER_ROW = 3;
  const visualRows = [];
  for (let l = 0; l <= maxDepth; l++) {
    const layer = rawLayers[l];
    if (layer.length <= MAX_PER_ROW) {
      visualRows.push({ ids: layer, staggered: false });
    } else {
      for (let i = 0; i < layer.length; i += MAX_PER_ROW) {
        visualRows.push({ ids: layer.slice(i, i + MAX_PER_ROW), staggered: i > 0 });
      }
    }
  }

  const nodeW = 248;
  const nodeH = 58;
  const gapX = 28;
  const gapY = 46;
  const staggerGapY = 22;
  const pad = 40;

  const maxCols = Math.max(1, ...visualRows.map((r) => r.ids.length));
  const totalW = Math.max(520, maxCols * (nodeW + gapX) - gapX + pad * 2);

  const pos = new Map();
  let curY = pad;
  visualRows.forEach((row, rIdx) => {
    if (rIdx > 0) curY += row.staggered ? staggerGapY : gapY;
    const rowW = row.ids.length * (nodeW + gapX) - gapX;
    const startX = (totalW - rowW) / 2;
    row.ids.forEach((id, i) => {
      pos.set(id, {
        x: startX + i * (nodeW + gapX),
        y: curY,
        cx: startX + i * (nodeW + gapX) + nodeW / 2,
        topY: curY,
        botY: curY + nodeH,
      });
    });
    curY += nodeH;
  });
  const totalH = Math.max(300, curY + pad);

  return {
    ids,
    rootId,
    nodesMap,
    presentTypes,
    depsMap,
    parentsMap,
    pos,
    nodeW,
    nodeH,
    totalW,
    totalH,
  };
}

function svgEl(tag, attrs = {}) {
  const el = document.createElementNS(SVG_NS, tag);
  for (const [k, v] of Object.entries(attrs)) {
    el.setAttribute(k, String(v));
  }
  return el;
}

function makeCode(text, className = '') {
  const code = document.createElement('code');
  if (className) code.className = className;
  code.textContent = String(text ?? '');
  return code;
}

export class ProofDagViewer {
  constructor(svgContainerEl, inspectorEl, lang = 'en', onModeChange = null) {
    this.container = svgContainerEl;
    this.inspector = inspectorEl;
    this.lang = lang === 'zh' ? 'zh' : 'en';
    this.onModeChange = typeof onModeChange === 'function' ? onModeChange : null;
    this.cameraMode = 'fit';
    this.dag = null;
    this.selectedId = null;
    this.hoveredId = null;
    this.scale = 1;
    this.tx = 0;
    this.ty = 0;
    this.contentW = 800;
    this.contentH = 500;
    this.nodeW = 248;
    this.nodeH = 58;
    this.viewportG = null;
    this.svg = null;
    this.minimapEl = null;
    this.minimapVpRect = null;
    this.minimapScale = 1;
    this.minimapOffsetX = 0;
    this.minimapOffsetY = 0;
    this.dragging = false;
    this.dragStart = { x: 0, y: 0, tx: 0, ty: 0 };
    this.nodeElements = new Map();
    this.nodeBadgeElements = new Map();
    this.edgeElements = [];
    this.posMap = new Map();
    this.depsMap = new Map();
    this.parentsMap = new Map();
    this.lastPlaceholder = null;
    this.presentTypes = new Set();
  }

  setCameraMode(mode) {
    this.cameraMode = mode;
    if (this.onModeChange) this.onModeChange(mode);
  }

  getDict() {
    return I18N[this.lang] || I18N.en;
  }

  getTypeMeta(type) {
    const map = NODE_TYPE_META[this.lang] || NODE_TYPE_META.en;
    return map[type] || map.EdbFact;
  }

  setLang(lang) {
    this.lang = lang === 'zh' ? 'zh' : 'en';
    if (!this.dag) {
      const insEl = document.createElement('div');
      insEl.className = 'inspector-empty';
      insEl.textContent = this.getDict().inspectorNone;
      this.inspector.replaceChildren(insEl);
      if (this.lastPlaceholder === null) {
        const emptyEl = document.createElement('div');
        emptyEl.className = 'dag-empty';
        emptyEl.textContent = this.getDict().dagEmptyDefault;
        this.container.replaceChildren(emptyEl);
      }
      return;
    }

    const rootId = Number(this.dag.root);
    const dict = this.getDict();
    for (const [id, badgeEl] of this.nodeBadgeElements.entries()) {
      const node = this.dag.nodes?.[String(id)];
      if (!node) continue;
      const meta = this.getTypeMeta(node.type);
      const summary = getNodeSummaryLines(id, node);
      const relPart = summary.rel ? ` · ${summary.rel}` : '';
      badgeEl.textContent = truncate(
        id === rootId
          ? `#${id} · ${meta.short}${relPart} · ${dict.svgRootSuffix}`
          : `#${id} · ${meta.short}${relPart}`,
        34,
      );
    }
    if (this.minimapEl) {
      this.minimapEl.setAttribute('title', dict.minimapTitle);
    }
    if (this.selectedId !== null) {
      this.renderInspector(this.selectedId);
    }
  }

  clear(placeholderText) {
    const dict = this.getDict();
    const resolved = placeholderText === undefined ? dict.dagEmptyDefault : String(placeholderText ?? '');
    this.lastPlaceholder = placeholderText === undefined ? null : resolved;
    this.dag = null;
    this.selectedId = null;
    this.hoveredId = null;
    this.presentTypes = new Set();
    this.nodeElements.clear();
    this.nodeBadgeElements.clear();
    this.edgeElements = [];
    this.posMap.clear();
    this.depsMap.clear();
    this.parentsMap.clear();
    this.minimapEl = null;
    this.minimapVpRect = null;

    const emptyEl = document.createElement('div');
    emptyEl.className = 'dag-empty';
    const msgEl = document.createElement('div');
    msgEl.className = 'dag-empty-msg';
    msgEl.textContent = resolved;
    emptyEl.appendChild(msgEl);
    this.container.replaceChildren(emptyEl);

    const insEl = document.createElement('div');
    insEl.className = 'inspector-empty';
    insEl.textContent = dict.inspectorNone;
    this.inspector.replaceChildren(insEl);
  }

  render(dag) {
    const dict = this.getDict();
    this.dag = dag;
    this.lastPlaceholder = null;
    const layout = computeDagLayout(dag);
    if (!layout) {
      this.clear(dict.dagEmptyNoNodes);
      return;
    }

    const {
      ids,
      rootId,
      nodesMap,
      presentTypes,
      depsMap,
      parentsMap,
      pos,
      nodeW,
      nodeH,
      totalW,
      totalH,
    } = layout;
    this.presentTypes = presentTypes;
    this.depsMap = depsMap;
    this.parentsMap = parentsMap;
    this.nodeW = nodeW;
    this.nodeH = nodeH;
    this.contentW = totalW;
    this.contentH = totalH;
    this.posMap = pos;

    this.container.replaceChildren();
    const svg = svgEl('svg', {
      class: 'dag-svg',
      width: '100%',
      height: '100%',
      'data-testid': 'proof-dag-svg',
    });
    this.svg = svg;

    const defs = svgEl('defs');
    const makeMarker = (id, color) => {
      const m = svgEl('marker', {
        id,
        viewBox: '0 0 10 10',
        refX: '9',
        refY: '5',
        markerWidth: '5.5',
        markerHeight: '5.5',
        orient: 'auto-start-reverse',
      });
      m.appendChild(svgEl('path', { d: 'M 0 1.2 L 9 5 L 0 8.8 z', fill: color }));
      return m;
    };
    defs.appendChild(makeMarker('arrow-premise', '#475569'));
    defs.appendChild(makeMarker('arrow-negation', '#DB61A2'));
    defs.appendChild(makeMarker('arrow-join', '#A371F7'));
    defs.appendChild(makeMarker('arrow-widen', '#D9822B'));
    defs.appendChild(makeMarker('arrow-narrow', '#3FB950'));
    defs.appendChild(makeMarker('arrow-active', '#58A6FF'));
    svg.appendChild(defs);

    const vp = svgEl('g', { class: 'dag-viewport' });
    this.viewportG = vp;
    svg.appendChild(vp);

    const edgesG = svgEl('g', { class: 'dag-edges' });
    const nodesG = svgEl('g', { class: 'dag-nodes' });
    vp.appendChild(edgesG);
    vp.appendChild(nodesG);

    this.nodeElements.clear();
    this.nodeBadgeElements.clear();
    this.edgeElements = [];

    for (const id of ids) {
      const target = pos.get(id);
      for (const dep of depsMap.get(id)) {
        const src = pos.get(dep.id);
        if (!src || !target) continue;
        const distY = target.topY - src.botY;
        const dy = Math.max(18, Math.min(54, Math.abs(distY) * 0.52));
        const d = `M ${src.cx} ${src.botY} C ${src.cx} ${src.botY + dy}, ${target.cx} ${target.topY - dy}, ${target.cx} ${target.topY - 2}`;

        let stroke = 'rgba(148, 163, 184, 0.34)';
        let marker = 'url(#arrow-premise)';
        let dash = '';
        if (dep.kind === 'negation') {
          stroke = NODE_STYLES.NegatedAbsence.edge;
          marker = 'url(#arrow-negation)';
          dash = '4 3';
        } else if (dep.kind === 'join') {
          stroke = NODE_STYLES.LatticeJoin.edge;
          marker = 'url(#arrow-join)';
        } else if (dep.kind === 'widen-prev' || dep.kind === 'widen-trig') {
          stroke = NODE_STYLES.Widened.edge;
          marker = 'url(#arrow-widen)';
        } else if (dep.kind === 'narrow-prior' || dep.kind === 'narrow-rhs') {
          stroke = NODE_STYLES.Narrowed.edge;
          marker = 'url(#arrow-narrow)';
          if (dep.kind === 'narrow-rhs') dash = '4 3';
        }

        const pathEl = svgEl('path', {
          d,
          fill: 'none',
          stroke,
          'stroke-width': '1.3',
          'marker-end': marker,
          class: 'dag-edge',
          'data-from': dep.id,
          'data-to': id,
        });
        if (dash) pathEl.setAttribute('stroke-dasharray', dash);
        edgesG.appendChild(pathEl);
        this.edgeElements.push({ el: pathEl, from: dep.id, to: id, baseStroke: stroke, baseMarker: marker });
      }
    }

    for (const id of ids) {
      const node = nodesMap[String(id)];
      const p = pos.get(id);
      const st = NODE_STYLES[node.type] || NODE_STYLES.EdbFact;
      const meta = this.getTypeMeta(node.type);
      const isRoot = id === rootId;
      const summary = getNodeSummaryLines(id, node);

      const g = svgEl('g', {
        class: `dag-node${isRoot ? ' is-root' : ''}`,
        transform: `translate(${p.x}, ${p.y})`,
        'data-node-id': id,
        'data-node-type': node.type,
        tabindex: '0',
      });

      g.appendChild(
        svgEl('rect', {
          class: 'dag-node-box',
          x: 0,
          y: 0,
          width: nodeW,
          height: nodeH,
          rx: 4,
          fill: isRoot ? '#181E27' : '#141820',
          stroke: isRoot ? 'rgba(255,255,255,0.28)' : 'rgba(255,255,255,0.10)',
          'stroke-width': isRoot ? '1.3' : '1',
        }),
      );

      g.appendChild(
        svgEl('rect', {
          x: 0,
          y: 0,
          width: 3,
          height: nodeH,
          rx: 1.5,
          fill: st.accent,
        }),
      );

      const relPart = summary.rel ? ` · ${summary.rel}` : '';
      const badgeLabel = truncate(
        isRoot
          ? `#${id} · ${meta.short}${relPart} · ${dict.svgRootSuffix}`
          : `#${id} · ${meta.short}${relPart}`,
        34,
      );
      const badgeText = svgEl('text', {
        x: 11,
        y: 16,
        fill: st.label,
        'font-size': '10',
        'font-weight': '600',
        'font-family': 'ui-monospace, "SF Mono", Menlo, Consolas, monospace',
      });
      badgeText.textContent = badgeLabel;
      g.appendChild(badgeText);
      this.nodeBadgeElements.set(id, badgeText);

      const titleEl = svgEl('text', {
        x: 11,
        y: 34,
        fill: '#E6EDF3',
        'font-size': '11.5',
        'font-weight': '600',
        'font-family': 'ui-monospace, "SF Mono", Menlo, Consolas, monospace',
      });
      titleEl.textContent = truncate(summary.title, 33);
      g.appendChild(titleEl);

      const subEl = svgEl('text', {
        x: 11,
        y: 49,
        fill: '#8B949E',
        'font-size': '10.5',
        'font-family': 'ui-monospace, "SF Mono", Menlo, Consolas, monospace',
      });
      subEl.textContent = truncate(summary.sub, 35);
      g.appendChild(subEl);

      g.addEventListener('click', (ev) => {
        ev.stopPropagation();
        this.selectNode(id);
      });
      g.addEventListener('mouseenter', () => {
        this.hoveredId = id;
        this.updateChainHighlight(id);
      });
      g.addEventListener('mouseleave', () => {
        this.hoveredId = null;
        this.updateChainHighlight(this.selectedId);
      });

      nodesG.appendChild(g);
      this.nodeElements.set(id, g);
    }

    this.container.appendChild(svg);
    this.buildMinimap(ids, rootId, nodesMap);
    this.bindPanZoom(svg);
    this.selectNode(rootId);
    this.focusRoot();
  }

  buildMinimap(ids, rootId, nodesMap) {
    if (ids.length <= 12) {
      this.minimapEl = null;
      this.minimapVpRect = null;
      return;
    }
    const mmW = 132;
    const mmH = 78;
    const pad = 6;
    const s = Math.min((mmW - pad * 2) / this.contentW, (mmH - pad * 2) / this.contentH);
    const ox = (mmW - this.contentW * s) / 2;
    const oy = (mmH - this.contentH * s) / 2;
    this.minimapScale = s;
    this.minimapOffsetX = ox;
    this.minimapOffsetY = oy;

    const mmSvg = svgEl('svg', {
      class: 'dag-minimap',
      width: mmW,
      height: mmH,
      viewBox: `0 0 ${mmW} ${mmH}`,
      'aria-label': 'Proof DAG minimap',
    });
    mmSvg.setAttribute('title', this.getDict().minimapTitle);

    for (const edge of this.edgeElements) {
      const a = this.posMap.get(edge.from);
      const b = this.posMap.get(edge.to);
      if (!a || !b) continue;
      mmSvg.appendChild(
        svgEl('line', {
          x1: (ox + a.cx * s).toFixed(1),
          y1: (oy + (a.y + this.nodeH / 2) * s).toFixed(1),
          x2: (ox + b.cx * s).toFixed(1),
          y2: (oy + (b.y + this.nodeH / 2) * s).toFixed(1),
          stroke: 'rgba(148,163,184,0.28)',
          'stroke-width': '0.8',
        }),
      );
    }

    for (const id of ids) {
      const p = this.posMap.get(id);
      const n = nodesMap[String(id)];
      const st = NODE_STYLES[n?.type] || NODE_STYLES.EdbFact;
      mmSvg.appendChild(
        svgEl('rect', {
          x: (ox + p.x * s).toFixed(1),
          y: (oy + p.y * s).toFixed(1),
          width: Math.max(3, this.nodeW * s).toFixed(1),
          height: Math.max(2.5, this.nodeH * s).toFixed(1),
          rx: 1,
          fill: id === rootId ? '#F2F4F8' : st.accent,
          opacity: id === rootId ? '0.95' : '0.72',
        }),
      );
    }

    const vpRect = svgEl('rect', {
      class: 'dag-minimap-vp',
      x: 0,
      y: 0,
      width: mmW,
      height: mmH,
      rx: 2,
    });
    mmSvg.appendChild(vpRect);

    const panToClient = (ev) => {
      const r = mmSvg.getBoundingClientRect();
      const mx = ev.clientX - r.left;
      const my = ev.clientY - r.top;
      const wx = (mx - this.minimapOffsetX) / this.minimapScale;
      const wy = (my - this.minimapOffsetY) / this.minimapScale;
      const cr = this.container.getBoundingClientRect();
      this.tx = cr.width / 2 - wx * this.scale;
      this.ty = cr.height / 2 - wy * this.scale;
      this.applyTransform();
    };

    let mmDrag = false;
    mmSvg.addEventListener('pointerdown', (ev) => {
      ev.stopPropagation();
      mmDrag = true;
      mmSvg.setPointerCapture(ev.pointerId);
      panToClient(ev);
    });
    mmSvg.addEventListener('pointermove', (ev) => {
      if (!mmDrag) return;
      panToClient(ev);
    });
    mmSvg.addEventListener('pointerup', () => {
      mmDrag = false;
    });

    this.minimapEl = mmSvg;
    this.minimapVpRect = vpRect;
    this.container.appendChild(mmSvg);
  }

  updateMinimapViewport() {
    if (!this.minimapEl || !this.minimapVpRect || !this.minimapScale) return;
    const rect = this.container.getBoundingClientRect();
    const w = rect.width || 560;
    const h = rect.height || 400;
    const vx = -this.tx / this.scale;
    const vy = -this.ty / this.scale;
    const vw = w / this.scale;
    const vh = h / this.scale;
    const fitsAll = vw >= this.contentW * 0.96 && vh >= this.contentH * 0.96;
    this.minimapEl.classList.toggle('hidden', fitsAll);
    if (fitsAll) return;

    const rx = this.minimapOffsetX + vx * this.minimapScale;
    const ry = this.minimapOffsetY + vy * this.minimapScale;
    const rw = vw * this.minimapScale;
    const rh = vh * this.minimapScale;
    this.minimapVpRect.setAttribute('x', Math.max(0, rx).toFixed(1));
    this.minimapVpRect.setAttribute('y', Math.max(0, ry).toFixed(1));
    this.minimapVpRect.setAttribute('width', Math.min(132, Math.max(10, rw)).toFixed(1));
    this.minimapVpRect.setAttribute('height', Math.min(78, Math.max(8, rh)).toFixed(1));
  }

  bindPanZoom(svg) {
    svg.addEventListener('pointerdown', (ev) => {
      if (ev.target.closest('.dag-node')) return;
      this.dragging = true;
      this.dragStart = { x: ev.clientX, y: ev.clientY, tx: this.tx, ty: this.ty };
      svg.setPointerCapture(ev.pointerId);
    });
    svg.addEventListener('pointermove', (ev) => {
      if (!this.dragging) return;
      this.tx = this.dragStart.tx + (ev.clientX - this.dragStart.x);
      this.ty = this.dragStart.ty + (ev.clientY - this.dragStart.y);
      this.setCameraMode('manual');
      this.applyTransform();
    });
    svg.addEventListener('pointerup', () => {
      this.dragging = false;
    });
    svg.addEventListener(
      'wheel',
      (ev) => {
        ev.preventDefault();
        const factor = ev.deltaY < 0 ? 1.12 : 0.89;
        this.zoomBy(factor);
      },
      { passive: false },
    );
  }

  applyTransform() {
    if (!this.viewportG) return;
    this.viewportG.setAttribute(
      'transform',
      `translate(${this.tx.toFixed(1)}, ${this.ty.toFixed(1)}) scale(${this.scale.toFixed(3)})`,
    );
    this.updateMinimapViewport();
  }

  zoomBy(factor) {
    const rect = this.container.getBoundingClientRect();
    const cx = rect.width / 2;
    const cy = rect.height / 2;
    const nextScale = Math.min(2.4, Math.max(0.12, this.scale * factor));
    const ratio = nextScale / this.scale;
    this.tx = cx - (cx - this.tx) * ratio;
    this.ty = cy - (cy - this.ty) * ratio;
    this.scale = nextScale;
    this.setCameraMode('manual');
    this.applyTransform();
  }

  reframe() {
    if (!this.dag) return;
    if (this.cameraMode === 'fit') {
      this.fitToView();
    } else if (this.cameraMode === 'focus') {
      this.focusRoot();
    } else {
      this.updateMinimapViewport();
    }
  }

  focusRoot() {
    if (!this.dag) return;
    const rect = this.container.getBoundingClientRect();
    const w = Math.max(300, rect.width || 560);
    const h = Math.max(220, rect.height || 380);
    const fitScale = Math.min((w - 36) / this.contentW, (h - 36) / this.contentH);
    const fullThreshold = w < 520 ? 0.48 : 0.62;

    if (fitScale >= fullThreshold) {
      this.scale = Math.min(1.0, fitScale);
      this.tx = (w - this.contentW * this.scale) / 2;
      this.ty = Math.max(16, (h - this.contentH * this.scale) / 2);
      this.setCameraMode('fit');
      this.applyTransform();
      return;
    }

    const rootId = Number(this.dag.root);
    const rootPos = this.posMap.get(rootId);
    const focusIds = new Set([rootId]);
    let frontier = [rootId];
    for (let hop = 0; hop < 2; hop++) {
      const next = [];
      for (const cur of frontier) {
        for (const dep of this.depsMap.get(cur) || []) {
          if (!focusIds.has(dep.id) && this.posMap.has(dep.id)) {
            focusIds.add(dep.id);
            next.push(dep.id);
          }
        }
      }
      frontier = next;
    }

    let minX = Infinity;
    let minY = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    for (const id of focusIds) {
      const p = this.posMap.get(id);
      if (!p) continue;
      minX = Math.min(minX, p.x);
      minY = Math.min(minY, p.y);
      maxX = Math.max(maxX, p.x + this.nodeW);
      maxY = Math.max(maxY, p.y + this.nodeH);
    }

    const boxW = Math.max(this.nodeW, maxX - minX);
    const boxH = Math.max(this.nodeH, maxY - minY);
    const minReadable = w < 520 ? 0.56 : 0.68;
    const s = Math.min(0.96, Math.max(minReadable, Math.min((w - 48) / boxW, (h - 56) / boxH)));
    this.scale = s;
    const cx = rootPos ? rootPos.cx : (minX + maxX) / 2;
    const bottomY = rootPos ? rootPos.botY : maxY;
    this.tx = w / 2 - cx * s;
    this.ty = h - 30 - bottomY * s;
    this.setCameraMode('focus');
    this.applyTransform();
  }

  fitToView() {
    const rect = this.container.getBoundingClientRect();
    const w = Math.max(320, rect.width || 560);
    const h = Math.max(240, rect.height || 380);
    const s = Math.min(1.05, Math.min((w - 32) / this.contentW, (h - 32) / this.contentH));
    this.scale = Math.max(0.12, s);
    this.tx = (w - this.contentW * this.scale) / 2;
    this.ty = Math.max(16, (h - this.contentH * this.scale) / 2);
    this.setCameraMode('fit');
    this.applyTransform();
  }

  collectCausalChain(anchorId) {
    const nodes = new Set([anchorId]);
    const stackUp = [anchorId];
    while (stackUp.length) {
      const cur = stackUp.pop();
      for (const dep of this.depsMap.get(cur) || []) {
        if (!nodes.has(dep.id)) {
          nodes.add(dep.id);
          stackUp.push(dep.id);
        }
      }
    }
    const stackDown = [anchorId];
    while (stackDown.length) {
      const cur = stackDown.pop();
      for (const par of this.parentsMap.get(cur) || []) {
        if (!nodes.has(par)) {
          nodes.add(par);
          stackDown.push(par);
        }
      }
    }
    return nodes;
  }

  updateChainHighlight(anchorId) {
    const hasAnchor = anchorId !== null && anchorId !== undefined && this.nodeElements.has(anchorId);
    const isDefaultRoot =
      hasAnchor && this.hoveredId === null && anchorId === Number(this.dag?.root);
    const chain = hasAnchor && !isDefaultRoot ? this.collectCausalChain(anchorId) : null;

    for (const [nid, el] of this.nodeElements.entries()) {
      el.classList.toggle('is-selected', nid === this.selectedId);
      el.classList.toggle('is-dimmed', Boolean(chain && !chain.has(nid)));
    }
    for (const edge of this.edgeElements) {
      const onChain = chain ? chain.has(edge.from) && chain.has(edge.to) : false;
      const direct = hasAnchor && (edge.from === anchorId || edge.to === anchorId);
      if (chain) {
        edge.el.setAttribute('stroke-opacity', onChain ? '0.95' : '0.12');
        edge.el.setAttribute('stroke-width', direct ? '2.1' : onChain ? '1.6' : '1.1');
      } else {
        edge.el.setAttribute('stroke-opacity', direct ? '0.95' : '0.68');
        edge.el.setAttribute('stroke-width', direct ? '1.9' : '1.3');
      }
      if (direct) {
        edge.el.setAttribute('stroke', '#58A6FF');
        edge.el.setAttribute('marker-end', 'url(#arrow-active)');
      } else {
        edge.el.setAttribute('stroke', edge.baseStroke);
        edge.el.setAttribute('marker-end', edge.baseMarker);
      }
    }
  }

  selectNode(id) {
    this.selectedId = id;
    this.updateChainHighlight(this.hoveredId ?? id);
    this.renderInspector(id);
  }

  makeJumpButton(targetId, isNeg = false) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = isNeg ? 'node-jump neg' : 'node-jump';
    btn.textContent = `#${targetId}`;
    btn.addEventListener('click', () => {
      this.selectNode(Number(targetId));
    });
    return btn;
  }

  buildNaturalSummary(node) {
    const d = this.getDict().summarizeNode;
    if (node.type === 'EdbFact') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      const valStr = node.value !== undefined ? formatProofValue(node.value) : undefined;
      return d.EdbFact(node.rel, keyStr, valStr, node.epoch);
    }
    if (node.type === 'RuleDerivation') {
      const h = node.head || {};
      const keyStr = (h.key || []).map(formatProofValue).join(', ');
      return d.RuleDerivation(
        h.rel || '?',
        keyStr,
        node.rule_id,
        (node.premises || []).length,
        (node.negations || []).length,
        (node.aggregates || []).length,
      );
    }
    if (node.type === 'LatticeJoin') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      return d.LatticeJoin(node.rel, keyStr, (node.inputs || []).length, formatProofValue(node.value));
    }
    if (node.type === 'Widened') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      return d.Widened(
        node.rel,
        keyStr,
        node.upgrades_count,
        node.threshold_k,
        formatProofValue(node.joined_value),
        formatProofValue(node.widened_value),
      );
    }
    if (node.type === 'Narrowed') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      return d.Narrowed(
        node.rel,
        keyStr,
        node.step,
        formatProofValue(node.prior_value),
        formatProofValue(node.narrowed_value),
      );
    }
    if (node.type === 'NegatedAbsence') {
      const patStr = (node.key_pattern || []).map(formatProofValue).join(', ');
      return d.NegatedAbsence(node.rel, patStr, node.stratum, node.reason);
    }
    return '';
  }

  renderInspector(id) {
    const dict = this.getDict();
    const node = this.dag?.nodes?.[String(id)];
    if (!node) {
      const el = document.createElement('div');
      el.className = 'inspector-empty';
      el.textContent = dict.inspectorNotFound(id);
      this.inspector.replaceChildren(el);
      return;
    }

    const st = NODE_STYLES[node.type] || NODE_STYLES.EdbFact;
    const meta = this.getTypeMeta(node.type);
    const frag = document.createDocumentFragment();

    const head = document.createElement('div');
    head.className = 'inspector-head';

    const dot = document.createElement('span');
    dot.className = 'legend-dot';
    dot.style.background = st.accent;
    head.appendChild(dot);

    const pill = document.createElement('span');
    pill.className = 'inspector-node-title';
    pill.textContent = `#${id} · ${meta.full}`;
    head.appendChild(pill);

    if (id === Number(this.dag.root)) {
      const rootTag = document.createElement('span');
      rootTag.className = 'root-tag';
      rootTag.textContent = dict.rootTag;
      head.appendChild(rootTag);
    }
    frag.appendChild(head);

    const summaryText = this.buildNaturalSummary(node);
    if (summaryText) {
      const sumEl = document.createElement('p');
      sumEl.className = 'inspector-summary';
      sumEl.style.borderLeftColor = st.accent;
      sumEl.textContent = summaryText;
      frag.appendChild(sumEl);
    }

    const grid = document.createElement('div');
    grid.className = 'inspector-grid';

    const addRow = (label, buildVal) => {
      const kEl = document.createElement('div');
      kEl.className = 'ins-k';
      kEl.textContent = label;
      const vEl = document.createElement('div');
      vEl.className = 'ins-v';
      buildVal(vEl);
      grid.appendChild(kEl);
      grid.appendChild(vEl);
    };

    if (node.type === 'EdbFact') {
      addRow(dict.insRelation, (v) => v.appendChild(makeCode(node.rel)));
      addRow(dict.insKey, (v) => v.appendChild(makeCode(`[${(node.key || []).map(formatProofValue).join(', ')}]`)));
      if (node.value !== undefined) {
        addRow(dict.insValue, (v) => v.appendChild(makeCode(formatProofValue(node.value))));
      }
      addRow(dict.insEpoch, (v) => v.appendChild(makeCode(node.epoch)));
    } else if (node.type === 'RuleDerivation') {
      const h = node.head || {};
      const keyStr = (h.key || []).map(formatProofValue).join(', ');
      const derivedStr = `${h.rel}(${keyStr})${h.value !== undefined ? ` ; ${formatProofValue(h.value)}` : ''}`;
      addRow(dict.insDerived, (v) => v.appendChild(makeCode(derivedStr)));
      addRow(dict.insRule(node.rule_id), (v) => v.appendChild(makeCode(node.rule_name, 'rule-code')));
      if (node.premises?.length) {
        addRow(dict.insPremises, (v) => {
          for (const p of node.premises) v.appendChild(this.makeJumpButton(p, false));
        });
      }
      if (node.negations?.length) {
        addRow(dict.insNegations, (v) => {
          for (const n of node.negations) v.appendChild(this.makeJumpButton(n, true));
        });
      }
      if (node.aggregates?.length) {
        addRow(dict.insAggregates, (v) => {
          node.aggregates.forEach((a, idx) => {
            if (idx > 0) v.appendChild(document.createElement('br'));
            const grp = (a.group_key || []).map(formatProofValue).join(',');
            v.appendChild(
              makeCode(dict.insAggDetail(a.op, a.rel, grp, formatProofValue(a.result), a.matched_count)),
            );
          });
        });
      }
    } else if (node.type === 'LatticeJoin') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      addRow(dict.insRelation, (v) => v.appendChild(makeCode(`${node.rel}(${keyStr})`)));
      addRow(dict.insJoinedVal, (v) => v.appendChild(makeCode(formatProofValue(node.value))));
      addRow(dict.insInputs, (v) => {
        for (const i of node.inputs || []) v.appendChild(this.makeJumpButton(i, false));
      });
    } else if (node.type === 'Widened') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      addRow(dict.insRelation, (v) => v.appendChild(makeCode(`${node.rel}(${keyStr})`)));
      addRow(dict.insPrevious, (v) => {
        v.appendChild(this.makeJumpButton(node.prev_node, false));
        v.appendChild(document.createTextNode(' '));
        v.appendChild(makeCode(formatProofValue(node.prev_value)));
      });
      addRow(dict.insTrigger, (v) => {
        v.appendChild(this.makeJumpButton(node.trigger_node, false));
        v.appendChild(document.createTextNode(' '));
        v.appendChild(makeCode(formatProofValue(node.trigger_value)));
      });
      addRow(dict.insJoinedToWidened, (v) => {
        v.appendChild(makeCode(formatProofValue(node.joined_value)));
        v.appendChild(document.createTextNode(' → '));
        v.appendChild(makeCode(formatProofValue(node.widened_value), 'warn-code'));
      });
      addRow(dict.insUpgradesDelay, (v) =>
        v.appendChild(makeCode(`${node.upgrades_count} / ${node.threshold_k}`)),
      );
    } else if (node.type === 'Narrowed') {
      const keyStr = (node.key || []).map(formatProofValue).join(', ');
      addRow(dict.insRelation, (v) => v.appendChild(makeCode(`${node.rel}(${keyStr})`)));
      addRow(dict.insPriorWidened, (v) => {
        v.appendChild(this.makeJumpButton(node.prior_node, false));
        v.appendChild(document.createTextNode(' '));
        v.appendChild(makeCode(formatProofValue(node.prior_value)));
      });
      addRow(dict.insRhsBound, (v) => {
        v.appendChild(this.makeJumpButton(node.rhs_node, false));
        v.appendChild(document.createTextNode(' '));
        v.appendChild(makeCode(formatProofValue(node.rhs_value)));
      });
      addRow(dict.insPriorToNarrowed, (v) => {
        v.appendChild(makeCode(formatProofValue(node.prior_value)));
        v.appendChild(document.createTextNode(' → '));
        v.appendChild(makeCode(formatProofValue(node.narrowed_value), 'narrow-code'));
      });
      addRow(dict.insNarrowStep, (v) => v.appendChild(makeCode(dict.insStepText(node.step))));
    } else if (node.type === 'NegatedAbsence') {
      const patStr = (node.key_pattern || []).map(formatProofValue).join(', ');
      addRow(dict.insNegAtom, (v) => v.appendChild(makeCode(`not ${node.rel}(${patStr})`)));
      addRow(dict.insReason, (v) => v.appendChild(makeCode(node.reason, 'neg-code')));
      addRow(dict.insStratumEpoch, (v) =>
        v.appendChild(makeCode(dict.insStratumEpochText(node.stratum, node.epoch))),
      );
      const expVal = node.expected !== undefined ? node.expected : node.expected_value;
      const actVal = node.actual !== undefined ? node.actual : node.actual_value;
      if (expVal !== undefined) {
        addRow(dict.insExpectedActual, (v) => {
          v.appendChild(makeCode(formatProofValue(expVal)));
          v.appendChild(document.createTextNode(' vs '));
          v.appendChild(makeCode(formatProofValue(actVal)));
        });
      }
    }

    frag.appendChild(grid);
    this.inspector.replaceChildren(frag);
  }
}
