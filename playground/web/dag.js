// Zero-dependency pure-SVG layered topological Proof DAG viewer.
// Handles all 6 latticelog ProofNode types:
//   EdbFact | RuleDerivation (+aggregates) | LatticeJoin | Widened | Narrowed | NegatedAbsence
// Strictly zero innerHTML: every DOM node is constructed via createElement + textContent.

import { I18N, NODE_TYPE_META } from './i18n.js';

const SVG_NS = 'http://www.w3.org/2000/svg';

const NODE_STYLES = {
  EdbFact: {
    fill: '#13243b',
    stroke: '#38bdf8',
    badgeBg: '#0c4a6e',
    badgeText: '#7dd3fc',
  },
  RuleDerivation: {
    fill: '#102a29',
    stroke: '#2dd4bf',
    badgeBg: '#134e4a',
    badgeText: '#99f6e4',
  },
  LatticeJoin: {
    fill: '#23193b',
    stroke: '#a78bfa',
    badgeBg: '#4c1d95',
    badgeText: '#ddd6fe',
  },
  Widened: {
    fill: '#362111',
    stroke: '#fb923c',
    badgeBg: '#7c2d12',
    badgeText: '#fed7aa',
  },
  Narrowed: {
    fill: '#0f2d24',
    stroke: '#34d399',
    badgeBg: '#065f46',
    badgeText: '#a7f3d0',
  },
  NegatedAbsence: {
    fill: '#381523',
    stroke: '#fb7185',
    badgeBg: '#881337',
    badgeText: '#fecdd3',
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

function truncate(s, maxLen) {
  if (!s) return '';
  return s.length <= maxLen ? s : `${s.slice(0, maxLen - 1)}…`;
}

function getNodeDeps(node) {
  // Returns array of { id: number, kind: 'premise' | 'negation' | 'join' | 'widen-prev' | 'widen-trig' | 'narrow-prior' | 'narrow-rhs' }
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

function getNodeSummaryLines(id, node) {
  if (node.type === 'EdbFact') {
    const keyStr = (node.key || []).map(formatProofValue).join(', ');
    const line1 = `${node.rel}(${keyStr})`;
    const line2 = node.value !== undefined ? `= ${formatProofValue(node.value)}` : `epoch ${node.epoch}`;
    return { title: line1, sub: line2 };
  }
  if (node.type === 'RuleDerivation') {
    const h = node.head || {};
    const keyStr = (h.key || []).map(formatProofValue).join(', ');
    const line1 = `${h.rel || '?'}(${keyStr})`;
    let line2 = h.value !== undefined ? `= ${formatProofValue(h.value)}` : `rule #${node.rule_id}`;
    if (node.aggregates && node.aggregates.length > 0) {
      const a = node.aggregates[0];
      line2 = `${a.op}(${a.rel})=${formatProofValue(a.result)} (n=${a.matched_count})`;
    }
    return { title: line1, sub: line2 };
  }
  if (node.type === 'LatticeJoin') {
    const keyStr = (node.key || []).map(formatProofValue).join(', ');
    return {
      title: `${node.rel}(${keyStr})`,
      sub: `⊔ ${formatProofValue(node.value)}`,
    };
  }
  if (node.type === 'Widened') {
    const keyStr = (node.key || []).map(formatProofValue).join(', ');
    return {
      title: `${node.rel}(${keyStr})`,
      sub: `∇ ${formatProofValue(node.widened_value)} (k=${node.threshold_k})`,
    };
  }
  if (node.type === 'Narrowed') {
    const keyStr = (node.key || []).map(formatProofValue).join(', ');
    return {
      title: `${node.rel}(${keyStr})`,
      sub: `Δ ${formatProofValue(node.narrowed_value)} (step ${node.step})`,
    };
  }
  if (node.type === 'NegatedAbsence') {
    const pat = (node.key_pattern || []).map(formatProofValue).join(', ');
    return {
      title: `not ${node.rel}(${pat})`,
      sub: node.reason || 'absent',
    };
  }
  return { title: `#${id}`, sub: node.type || 'Node' };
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
  constructor(svgContainerEl, inspectorEl, lang = 'en') {
    this.container = svgContainerEl;
    this.inspector = inspectorEl;
    this.lang = lang === 'zh' ? 'zh' : 'en';
    this.dag = null;
    this.selectedId = null;
    this.scale = 1;
    this.tx = 0;
    this.ty = 0;
    this.contentW = 800;
    this.contentH = 500;
    this.viewportG = null;
    this.svg = null;
    this.dragging = false;
    this.dragStart = { x: 0, y: 0, tx: 0, ty: 0 };
    this.nodeElements = new Map();
    this.nodeBadgeElements = new Map();
    this.edgeElements = [];
    this.lastPlaceholder = null;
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
      badgeEl.textContent =
        id === rootId ? `#${id} ${meta.short} · ${dict.svgRootSuffix}` : `#${id} ${meta.short}`;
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
    this.nodeElements.clear();
    this.nodeBadgeElements.clear();
    this.edgeElements = [];

    const emptyEl = document.createElement('div');
    emptyEl.className = 'dag-empty';
    emptyEl.textContent = resolved;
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
    if (!dag || !dag.nodes || Object.keys(dag.nodes).length === 0) {
      this.clear(dict.dagEmptyNoNodes);
      return;
    }

    const nodesMap = dag.nodes;
    const ids = Object.keys(nodesMap)
      .map((k) => Number(k))
      .sort((a, b) => a - b);
    const rootId = Number(dag.root);

    // 1. Compute topological depth (leaves = 0, parent = 1 + max(dep depth))
    const depth = new Map();
    const depsMap = new Map();
    for (const id of ids) {
      const deps = getNodeDeps(nodesMap[String(id)]).filter((d) => nodesMap[String(d.id)]);
      depsMap.set(id, deps);
      let d = 0;
      for (const dep of deps) {
        d = Math.max(d, (depth.get(dep.id) ?? 0) + 1);
      }
      depth.set(id, d);
    }

    // Group into layers
    const maxDepth = Math.max(0, ...depth.values());
    const layers = Array.from({ length: maxDepth + 1 }, () => []);
    for (const id of ids) {
      layers[depth.get(id)].push(id);
    }

    // 2. Barycenter ordering to reduce edge crossings
    const xIndex = new Map();
    layers[0].forEach((id, idx) => xIndex.set(id, idx));
    for (let l = 1; l <= maxDepth; l++) {
      layers[l].sort((a, b) => {
        const da = depsMap.get(a);
        const db = depsMap.get(b);
        const avgA = da.length ? da.reduce((s, x) => s + (xIndex.get(x.id) ?? 0), 0) / da.length : 0;
        const avgB = db.length ? db.reduce((s, x) => s + (xIndex.get(x.id) ?? 0), 0) / db.length : 0;
        return avgA - avgB || a - b;
      });
      layers[l].forEach((id, idx) => xIndex.set(id, idx));
    }

    // 3. Coordinates (compact sizing when graph has > 40 nodes)
    const compact = ids.length > 40;
    const nodeW = compact ? 186 : 216;
    const nodeH = compact ? 56 : 64;
    const gapX = compact ? 22 : 30;
    const gapY = compact ? 52 : 66;
    const pad = 40;

    const maxLayerCount = Math.max(1, ...layers.map((l) => l.length));
    const totalW = Math.max(540, maxLayerCount * (nodeW + gapX) - gapX + pad * 2);
    const totalH = Math.max(360, (maxDepth + 1) * (nodeH + gapY) - gapY + pad * 2);
    this.contentW = totalW;
    this.contentH = totalH;

    const pos = new Map();
    for (let l = 0; l <= maxDepth; l++) {
      const layer = layers[l];
      const rowW = layer.length * (nodeW + gapX) - gapX;
      const startX = (totalW - rowW) / 2;
      const y = pad + l * (nodeH + gapY);
      layer.forEach((id, i) => {
        pos.set(id, {
          x: startX + i * (nodeW + gapX),
          y,
          cx: startX + i * (nodeW + gapX) + nodeW / 2,
          topY: y,
          botY: y + nodeH,
        });
      });
    }

    // 4. Build SVG DOM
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
        markerWidth: '6',
        markerHeight: '6',
        orient: 'auto-start-reverse',
      });
      m.appendChild(svgEl('path', { d: 'M 0 1 L 10 5 L 0 9 z', fill: color }));
      return m;
    };
    defs.appendChild(makeMarker('arrow-premise', '#64748b'));
    defs.appendChild(makeMarker('arrow-negation', '#fb7185'));
    defs.appendChild(makeMarker('arrow-join', '#a78bfa'));
    defs.appendChild(makeMarker('arrow-widen', '#fb923c'));
    defs.appendChild(makeMarker('arrow-narrow', '#34d399'));
    defs.appendChild(makeMarker('arrow-active', '#38bdf8'));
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

    // Draw edges (from premise/child bottom -> derived/parent top)
    for (const id of ids) {
      const target = pos.get(id);
      for (const dep of depsMap.get(id)) {
        const src = pos.get(dep.id);
        if (!src || !target) continue;
        const dy = Math.max(24, (target.topY - src.botY) * 0.55);
        const d = `M ${src.cx} ${src.botY} C ${src.cx} ${src.botY + dy}, ${target.cx} ${target.topY - dy}, ${target.cx} ${target.topY - 2}`;

        let stroke = '#475569';
        let marker = 'url(#arrow-premise)';
        let dash = '';
        if (dep.kind === 'negation') {
          stroke = '#fb7185';
          marker = 'url(#arrow-negation)';
          dash = '5 4';
        } else if (dep.kind === 'join') {
          stroke = '#8b5cf6';
          marker = 'url(#arrow-join)';
        } else if (dep.kind === 'widen-prev' || dep.kind === 'widen-trig') {
          stroke = '#f97316';
          marker = 'url(#arrow-widen)';
        } else if (dep.kind === 'narrow-prior' || dep.kind === 'narrow-rhs') {
          stroke = '#34d399';
          marker = 'url(#arrow-narrow)';
          if (dep.kind === 'narrow-rhs') dash = '4 3';
        }

        const pathEl = svgEl('path', {
          d,
          fill: 'none',
          stroke,
          'stroke-width': '1.6',
          'stroke-opacity': ids.length > 60 ? '0.55' : '0.85',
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

    // Draw nodes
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

      if (isRoot) {
        g.appendChild(
          svgEl('rect', {
            x: -4,
            y: -4,
            width: nodeW + 8,
            height: nodeH + 8,
            rx: 12,
            fill: 'none',
            stroke: '#38bdf8',
            'stroke-width': '2',
            'stroke-dasharray': '4 3',
            opacity: '0.85',
          }),
        );
      }

      g.appendChild(
        svgEl('rect', {
          class: 'dag-node-box',
          x: 0,
          y: 0,
          width: nodeW,
          height: nodeH,
          rx: 9,
          fill: st.fill,
          stroke: st.stroke,
          'stroke-width': isRoot ? '2.2' : '1.4',
        }),
      );

      const badgeLabel = isRoot
        ? `#${id} ${meta.short} · ${dict.svgRootSuffix}`
        : `#${id} ${meta.short}`;
      const badgeText = svgEl('text', {
        x: 10,
        y: 16,
        fill: st.badgeText,
        'font-size': compact ? '9.5' : '10',
        'font-weight': '600',
        'font-family': 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace',
      });
      badgeText.textContent = badgeLabel;
      g.appendChild(badgeText);
      this.nodeBadgeElements.set(id, badgeText);

      const titleEl = svgEl('text', {
        x: 10,
        y: compact ? 33 : 36,
        fill: '#f1f5f9',
        'font-size': compact ? '11' : '12',
        'font-weight': '600',
        'font-family': 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace',
      });
      titleEl.textContent = truncate(summary.title, compact ? 25 : 28);
      g.appendChild(titleEl);

      const subEl = svgEl('text', {
        x: 10,
        y: compact ? 48 : 53,
        fill: '#94a3b8',
        'font-size': compact ? '10' : '10.5',
        'font-family': 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace',
      });
      subEl.textContent = truncate(summary.sub, compact ? 27 : 31);
      g.appendChild(subEl);

      g.addEventListener('click', (ev) => {
        ev.stopPropagation();
        this.selectNode(id);
      });

      nodesG.appendChild(g);
      this.nodeElements.set(id, g);
    }

    this.container.appendChild(svg);
    this.bindPanZoom(svg);
    // Select root first so the inspector assumes its final height before fitting!
    this.selectNode(rootId);
    this.fitToView();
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
  }

  zoomBy(factor) {
    const rect = this.container.getBoundingClientRect();
    const cx = rect.width / 2;
    const cy = rect.height / 2;
    const nextScale = Math.min(2.4, Math.max(0.05, this.scale * factor));
    const ratio = nextScale / this.scale;
    this.tx = cx - (cx - this.tx) * ratio;
    this.ty = cy - (cy - this.ty) * ratio;
    this.scale = nextScale;
    this.applyTransform();
  }

  fitToView() {
    const rect = this.container.getBoundingClientRect();
    const w = Math.max(320, rect.width || 560);
    const h = Math.max(260, rect.height || 400);
    const s = Math.min(1.15, Math.min((w - 28) / this.contentW, (h - 28) / this.contentH));
    this.scale = Math.max(0.05, s);
    this.tx = (w - this.contentW * this.scale) / 2;
    this.ty = Math.max(12, (h - this.contentH * this.scale) / 2);
    this.applyTransform();
  }

  selectNode(id) {
    this.selectedId = id;
    for (const [nid, el] of this.nodeElements.entries()) {
      el.classList.toggle('is-selected', nid === id);
    }
    for (const edge of this.edgeElements) {
      const active = edge.from === id || edge.to === id;
      edge.el.setAttribute('stroke-width', active ? '2.6' : '1.5');
      edge.el.setAttribute('stroke-opacity', active ? '1' : '0.4');
      if (active) {
        edge.el.setAttribute('stroke', '#38bdf8');
        edge.el.setAttribute('marker-end', 'url(#arrow-active)');
      } else {
        edge.el.setAttribute('stroke', edge.baseStroke);
        edge.el.setAttribute('marker-end', edge.baseMarker);
      }
    }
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

    // Header pill + root tag
    const head = document.createElement('div');
    head.className = 'inspector-head';

    const pill = document.createElement('span');
    pill.className = 'node-pill';
    pill.style.background = st.badgeBg;
    pill.style.color = st.badgeText;
    pill.style.borderColor = st.stroke;
    pill.textContent = `#${id} · ${meta.legend}`;
    head.appendChild(pill);

    if (id === Number(this.dag.root)) {
      const rootTag = document.createElement('span');
      rootTag.className = 'root-tag';
      rootTag.textContent = dict.rootTag;
      head.appendChild(rootTag);
    }
    frag.appendChild(head);

    // Plain-language natural summary
    const summaryText = this.buildNaturalSummary(node);
    if (summaryText) {
      const sumEl = document.createElement('p');
      sumEl.className = 'inspector-summary';
      sumEl.textContent = summaryText;
      frag.appendChild(sumEl);
    }

    // Detail grid (pure createElement + textContent)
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
