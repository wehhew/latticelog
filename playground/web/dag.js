// Zero-dependency pure-SVG layered topological Proof DAG viewer.
// Handles all 6 latticelog ProofNode types:
//   EdbFact | RuleDerivation (+aggregates) | LatticeJoin | Widened | Narrowed | NegatedAbsence

const SVG_NS = 'http://www.w3.org/2000/svg';

const NODE_STYLES = {
  EdbFact: {
    label: 'EDB Fact',
    fill: '#13243b',
    stroke: '#38bdf8',
    badgeBg: '#0c4a6e',
    badgeText: '#7dd3fc',
  },
  RuleDerivation: {
    label: 'Rule',
    fill: '#102a29',
    stroke: '#2dd4bf',
    badgeBg: '#134e4a',
    badgeText: '#99f6e4',
  },
  LatticeJoin: {
    label: 'Lattice Join',
    fill: '#23193b',
    stroke: '#a78bfa',
    badgeBg: '#4c1d95',
    badgeText: '#ddd6fe',
  },
  Widened: {
    label: 'Widened',
    fill: '#362111',
    stroke: '#fb923c',
    badgeBg: '#7c2d12',
    badgeText: '#fed7aa',
  },
  Narrowed: {
    label: 'Narrowed',
    fill: '#0f2d24',
    stroke: '#34d399',
    badgeBg: '#065f46',
    badgeText: '#a7f3d0',
  },
  NegatedAbsence: {
    label: 'Negated Absence',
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
      line2 = `${a.op}(${a.rel})=${a.result} (n=${a.matched_count})`;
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

export class ProofDagViewer {
  constructor(svgContainerEl, inspectorEl) {
    this.container = svgContainerEl;
    this.inspector = inspectorEl;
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
    this.edgeElements = [];
  }

  clear(placeholderText = 'Click any table row to inspect its causal Proof DAG.') {
    this.dag = null;
    this.selectedId = null;
    const emptyEl = document.createElement('div');
    emptyEl.className = 'dag-empty';
    emptyEl.textContent = String(placeholderText ?? '');
    this.container.replaceChildren(emptyEl);

    const insEl = document.createElement('div');
    insEl.className = 'inspector-empty';
    insEl.textContent = 'No node selected.';
    this.inspector.replaceChildren(insEl);
  }

  render(dag) {
    this.dag = dag;
    if (!dag || !dag.nodes || Object.keys(dag.nodes).length === 0) {
      this.clear('No proof nodes available (was provenance enabled?).');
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
      const isRoot = id === rootId;
      const summary = getNodeSummaryLines(id, node);

      const g = svgEl('g', {
        class: `dag-node${isRoot ? ' is-root' : ''}`,
        transform: `translate(${p.x}, ${p.y})`,
        'data-node-id': id,
        'data-node-type': node.type,
        tabindex: '0',
      });

      // Root glow halo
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

      // Top badge pill
      const badgeLabel = isRoot ? `#${id} ${st.label} · ROOT` : `#${id} ${st.label}`;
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

      // Main tuple title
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

      // Subtitle (value / rule / reason)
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

  renderInspector(id) {
    const node = this.dag?.nodes?.[String(id)];
    if (!node) {
      const el = document.createElement('div');
      el.className = 'inspector-empty';
      el.textContent = `Node #${id} not found.`;
      this.inspector.replaceChildren(el);
      return;
    }
    const st = NODE_STYLES[node.type] || NODE_STYLES.EdbFact;
    const esc = (s) =>
      String(s ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;');

    const rows = [];
    if (node.type === 'EdbFact') {
      rows.push(['Relation', `<code>${esc(node.rel)}</code>`]);
      rows.push(['Key', `<code>[${esc((node.key || []).map(formatProofValue).join(', '))}]</code>`]);
      if (node.value !== undefined) rows.push(['Value', `<code>${esc(formatProofValue(node.value))}</code>`]);
      rows.push(['Epoch', `<code>${esc(node.epoch)}</code>`]);
    } else if (node.type === 'RuleDerivation') {
      const h = node.head || {};
      rows.push(['Derived', `<code>${esc(h.rel)}(${esc((h.key || []).map(formatProofValue).join(', '))})${h.value !== undefined ? ` ; ${esc(formatProofValue(h.value))}` : ''}</code>`]);
      rows.push([`Rule #${esc(node.rule_id)}`, `<code class="rule-code">${esc(node.rule_name)}</code>`]);
      if (node.premises?.length) rows.push(['Premises', node.premises.map((p) => `<button class="node-jump" data-jump="${esc(p)}">#${esc(p)}</button>`).join(' ')]);
      if (node.negations?.length) rows.push(['Negations', node.negations.map((n) => `<button class="node-jump neg" data-jump="${esc(n)}">#${esc(n)}</button>`).join(' ')]);
      if (node.aggregates?.length) {
        const aggHtml = node.aggregates
          .map(
            (a) =>
              `<code>${esc(a.op)} over ${esc(a.rel)}[group=${esc((a.group_key || []).map(formatProofValue).join(','))}] → ${esc(formatProofValue(a.result))} (${esc(a.matched_count)} rows)</code>`,
          )
          .join('<br>');
        rows.push(['Aggregates', aggHtml]);
      }
    } else if (node.type === 'LatticeJoin') {
      rows.push(['Relation', `<code>${esc(node.rel)}(${esc((node.key || []).map(formatProofValue).join(', '))})</code>`]);
      rows.push(['Joined Value', `<code>${esc(formatProofValue(node.value))}</code>`]);
      rows.push(['Inputs', (node.inputs || []).map((i) => `<button class="node-jump" data-jump="${esc(i)}">#${esc(i)}</button>`).join(' ')]);
    } else if (node.type === 'Widened') {
      rows.push(['Relation', `<code>${esc(node.rel)}(${esc((node.key || []).map(formatProofValue).join(', '))})</code>`]);
      rows.push(['Previous', `<button class="node-jump" data-jump="${esc(node.prev_node)}">#${esc(node.prev_node)}</button> <code>${esc(formatProofValue(node.prev_value))}</code>`]);
      rows.push(['Trigger', `<button class="node-jump" data-jump="${esc(node.trigger_node)}">#${esc(node.trigger_node)}</button> <code>${esc(formatProofValue(node.trigger_value))}</code>`]);
      rows.push(['Joined → Widened', `<code>${esc(formatProofValue(node.joined_value))}</code> → <code class="warn-code">${esc(formatProofValue(node.widened_value))}</code>`]);
      rows.push(['Upgrades / Delay k', `<code>${esc(node.upgrades_count)} / ${esc(node.threshold_k)}</code>`]);
    } else if (node.type === 'Narrowed') {
      rows.push(['Relation', `<code>${esc(node.rel)}(${esc((node.key || []).map(formatProofValue).join(', '))})</code>`]);
      rows.push(['Prior (Widened)', `<button class="node-jump" data-jump="${esc(node.prior_node)}">#${esc(node.prior_node)}</button> <code>${esc(formatProofValue(node.prior_value))}</code>`]);
      rows.push(['RHS Bound', `<button class="node-jump" data-jump="${esc(node.rhs_node)}">#${esc(node.rhs_node)}</button> <code>${esc(formatProofValue(node.rhs_value))}</code>`]);
      rows.push(['Prior → Narrowed', `<code>${esc(formatProofValue(node.prior_value))}</code> → <code style="color:#6ee7b7;font-weight:700;">${esc(formatProofValue(node.narrowed_value))}</code>`]);
      rows.push(['Narrowing Step', `<code>step #${esc(node.step)}</code>`]);
    } else if (node.type === 'NegatedAbsence') {
      rows.push(['Negated Atom', `<code>not ${esc(node.rel)}(${esc((node.key_pattern || []).map(formatProofValue).join(', '))})</code>`]);
      rows.push(['Reason', `<code class="neg-code">${esc(node.reason)}</code>`]);
      rows.push(['Stratum / Epoch', `<code>stratum ${esc(node.stratum)} · epoch ${esc(node.epoch)}</code>`]);
      const expVal = node.expected !== undefined ? node.expected : node.expected_value;
      const actVal = node.actual !== undefined ? node.actual : node.actual_value;
      if (expVal !== undefined) {
        rows.push(['Expected vs Actual', `<code>${esc(formatProofValue(expVal))}</code> vs <code>${esc(formatProofValue(actVal))}</code>`]);
      }
    }

    this.inspector.innerHTML = `
      <div class="inspector-head">
        <span class="node-pill" style="background:${st.badgeBg};color:${st.badgeText};border-color:${st.stroke}">#${esc(id)} · ${esc(st.label)}</span>
        ${id === Number(this.dag.root) ? '<span class="root-tag">ROOT CONCLUSION</span>' : ''}
      </div>
      <div class="inspector-grid">
        ${rows.map(([k, v]) => `<div class="ins-k">${k}</div><div class="ins-v">${v}</div>`).join('')}
      </div>
    `;

    this.inspector.querySelectorAll('.node-jump').forEach((btn) => {
      btn.addEventListener('click', () => {
        const targetId = Number(btn.getAttribute('data-jump'));
        this.selectNode(targetId);
      });
    });
  }
}
