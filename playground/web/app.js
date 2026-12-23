import { loadRuntime } from './runtime.js';
import {
  SAMPLE_NPM_LOCKFILE,
  SAMPLE_CYCLONEDX_SBOM,
  PLAYGROUND_PRESETS,
  E006_ERROR_SNIPPET,
} from './samples.js';
import { ProofDagViewer, formatProofValue } from './dag.js';

const $ = (id) => document.getElementById(id);

const SAMPLE_520_URL = new URL('./samples/npm-lock-520pkgs.json', import.meta.url);

const state = {
  rt: null,
  mode: 'audit', // 'audit' | 'playground'
  // Audit state
  auditRawDoc: null,
  auditSourceName: '',
  auditData: null,
  auditBaseline: null,
  auditTab: 'vuln', // 'vuln' | 'lic' | 'hops' | 'translic'
  auditSearch: '',
  edgeFilter: '',
  // Playground state
  pgData: null,
  pgActiveRel: null,
  pgPreset: 'sbom',
  // DAG state
  dagJsonMode: false,
  lastDag: null,
  dagViewer: null,
};

function fmtMs(ms) {
  if (ms < 1) return `${(ms * 1000).toFixed(0)} µs`;
  return `${ms.toFixed(2)} ms`;
}

function escHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function showAuditError(msg) {
  $('audit-error').classList.add('visible');
  $('audit-error-pre').textContent = String(msg || 'Unknown audit engine error');
}

function clearAuditError() {
  $('audit-error').classList.remove('visible');
  $('audit-error-pre').textContent = '';
}

function showBootError(err) {
  const box = $('boot-error');
  const pre = $('boot-error-pre');
  if (box && pre) {
    box.classList.add('visible');
    pre.textContent = err?.stack || err?.message || String(err);
  }
}

function updateTopStats(stats, elapsedMs) {
  $('stat-time').textContent = `eval: ${fmtMs(elapsedMs)}`;
  if (!stats) return;
  $('stat-facts').textContent = `facts: ${stats.total_facts}`;
  $('stat-iters').textContent = `iters: ${stats.iterations}`;
  $('stat-strata').textContent = `strata: ${stats.strata_evaluated}`;
  $('stat-proofs').textContent = `proofs: ${stats.proof_nodes}`;
}

function setMode(mode) {
  state.mode = mode;
  $('mode-audit-btn').classList.toggle('active', mode === 'audit');
  $('mode-playground-btn').classList.toggle('active', mode === 'playground');
  $('audit-view').classList.toggle('hidden', mode !== 'audit');
  $('playground-view').classList.toggle('hidden', mode !== 'playground');
  if (mode === 'playground' && !state.pgData) {
    loadPlaygroundPreset(state.pgPreset, true);
  } else if (mode === 'audit' && !state.auditData) {
    loadAuditDocument(JSON.stringify(SAMPLE_NPM_LOCKFILE), 'fintech-checkout package-lock.json (built-in)');
  }
}

// ============================================================
// Proof DAG helper
// ============================================================
function showProofDag(rel, keyArr, respJsonStr, elapsedMs) {
  const res = JSON.parse(respJsonStr);
  if (!res.ok) {
    state.lastDag = null;
    $('dag-meta').textContent = `error ${res.code}`;
    $('dag-target').textContent = `${rel}(${keyArr.join(', ')}) — ${res.message}`;
    state.dagViewer.clear(res.diagnostic || res.message);
    $('dag-json-pre').textContent = JSON.stringify(res, null, 2);
    return;
  }
  if (!res.found || !res.dag) {
    state.lastDag = null;
    $('dag-meta').textContent = 'not found';
    $('dag-target').textContent = `${rel}(${keyArr.join(', ')}) — tuple absent or provenance disabled`;
    state.dagViewer.clear('Tuple not found or provenance was disabled for this run.');
    $('dag-json-pre').textContent = JSON.stringify(res, null, 2);
    return;
  }
  state.lastDag = res.dag;
  const nodeCount = Object.keys(res.dag.nodes || {}).length;
  $('dag-meta').textContent = `${nodeCount} nodes · ${fmtMs(elapsedMs)}`;
  $('dag-target').textContent = `explain("${rel}", ${JSON.stringify(keyArr)})`;
  $('dag-json-pre').textContent = JSON.stringify(res.dag, null, 2);
  state.dagViewer.render(res.dag);
}

function setDagJsonMode(showJson) {
  state.dagJsonMode = showJson;
  $('dag-svg-container').classList.toggle('hidden', showJson);
  $('dag-json-wrap').classList.toggle('visible', showJson);
  $('btn-dag-toggle-json').textContent = showJson ? 'SVG Graph' : 'Raw JSON';
  if (!showJson && state.lastDag) {
    state.dagViewer.fitToView();
  }
}

// ============================================================
// AUDIT MODE
// ============================================================
function loadAuditDocument(jsonStr, sourceName) {
  state.auditRawDoc = jsonStr;
  state.auditSourceName = sourceName;
  clearAuditError();
  $('whatif-banner').classList.remove('visible');

  const t0 = performance.now();
  const raw = state.rt.api.audit_load(jsonStr, '[]');
  const elapsed = performance.now() - t0;
  const data = JSON.parse(raw);

  if (!data.ok) {
    showAuditError(data.diagnostic || data.message);
    return;
  }

  state.auditData = data;
  state.auditBaseline = {
    prod: data.prod_dist.length,
    vuln: data.vuln_impacts.length,
    lic: data.license_conflicts.length,
    copyleft: data.copyleft_risks.length,
  };
  $('loaded-source-label').innerHTML = `Loaded <strong>${escHtml(sourceName)}</strong> · format <code>${escHtml(data.format)}</code> · root <code>${escHtml(data.root)}</code>`;
  renderAuditAll(elapsed, null);

  // Auto-explain the first vulnerability or license conflict so Proof DAG is immediately alive
  if (data.vuln_impacts.length > 0) {
    const v = data.vuln_impacts.find((x) => x.pkg === data.root) || data.vuln_impacts[0];
    explainAuditRow('VulnImpact', [v.pkg, v.origin_pkg, v.cve, v.sev]);
  } else if (data.license_conflicts.length > 0) {
    const c = data.license_conflicts[0];
    explainAuditRow('LicenseConflict', [c.root, c.root_lic, c.bad_lic]);
  } else if (data.prod_dist.length > 0) {
    const p = data.prod_dist[0];
    explainAuditRow('ProdDist', [p.pkg]);
  }
}

function renderAuditAll(elapsedMs, whatIfAction) {
  const d = state.auditData;
  if (!d) return;
  updateTopStats(d.stats, elapsedMs);

  const totalPkgs = d.all_pkgs.length;
  const devFiltered = Math.max(0, totalPkgs - d.prod_dist.length);
  $('kpi-prod').textContent = d.prod_dist.length;
  $('kpi-prod-sub').textContent = `${totalPkgs} total (${devFiltered} dev/unreached filtered)`;

  $('kpi-vuln').textContent = d.vuln_impacts.length;
  $('kpi-vuln').className = `kpi-val ${d.vuln_impacts.length > 0 ? 'danger' : 'good'}`;
  const activeCveIds = new Set(d.vuln_impacts.map((r) => r.cve)).size;
  $('kpi-vuln-sub').textContent = `${activeCveIds} active CVE(s) across prod paths`;

  $('kpi-lic').textContent = d.license_conflicts.length;
  $('kpi-lic').className = `kpi-val ${d.license_conflicts.length > 0 ? 'warn' : 'good'}`;
  $('kpi-lic-sub').textContent = `${d.copyleft_risks.length} copyleft package hit(s)`;

  $('kpi-time').textContent = fmtMs(elapsedMs);
  $('kpi-time-sub').textContent = `${d.stats.strata_evaluated} strata · ${d.stats.iterations} iters`;

  $('cnt-vuln').textContent = d.vuln_impacts.length;
  $('cnt-lic').textContent = d.license_conflicts.length + d.copyleft_risks.length;
  $('cnt-hops').textContent = d.prod_dist.length;
  $('cnt-translic').textContent = d.trans_lic.length;

  if (whatIfAction && state.auditBaseline) {
    const dv = d.vuln_impacts.length - state.auditBaseline.vuln;
    const dl = d.license_conflicts.length - state.auditBaseline.lic;
    const dp = d.prod_dist.length - state.auditBaseline.prod;
    const sign = (n) => (n > 0 ? `+${n}` : `${n}`);
    $('whatif-banner-text').textContent =
      `What-If [${whatIfAction}] recomputed in ${fmtMs(elapsedMs)} (${d.stats.strata_evaluated} strata) · ` +
      `CVE Impacts: ${state.auditBaseline.vuln} → ${d.vuln_impacts.length} (${sign(dv)}) · ` +
      `Lic Conflicts: ${state.auditBaseline.lic} → ${d.license_conflicts.length} (${sign(dl)}) · ` +
      `Prod Pkgs: ${state.auditBaseline.prod} → ${d.prod_dist.length} (${sign(dp)})`;
    $('whatif-banner').classList.add('visible');
  }

  renderAuditTable();
  renderWhatIfEdges();
  renderWhatIfVex();
}

function explainAuditRow(rel, keyArr) {
  const t0 = performance.now();
  const resp = state.rt.api.audit_explain(rel, JSON.stringify(keyArr));
  const elapsed = performance.now() - t0;
  showProofDag(rel, keyArr, resp, elapsed);
}

function renderAuditTable() {
  const d = state.auditData;
  if (!d) return;
  const q = state.auditSearch.trim().toLowerCase();
  const thead = $('audit-thead');
  const tbody = $('audit-tbody');
  tbody.innerHTML = '';

  const matchQ = (vals) => !q || vals.some((v) => String(v).toLowerCase().includes(q));

  if (state.auditTab === 'vuln') {
    thead.innerHTML = '<tr><th>Impacted Package</th><th>Vulnerable Origin</th><th>CVE</th><th>Severity</th></tr>';
    const rows = [...d.vuln_impacts]
      .sort((a, b) => (a.pkg === d.root ? -1 : b.pkg === d.root ? 1 : a.pkg.localeCompare(b.pkg)))
      .filter((r) => matchQ([r.pkg, r.origin_pkg, r.cve, r.sev]));
    if (rows.length === 0) {
      tbody.innerHTML = '<tr><td colspan="4" class="empty-cell">No active production CVE impacts!</td></tr>';
      return;
    }
    for (const r of rows) {
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      tr.innerHTML = `
        <td>${r.pkg === d.root ? '<span class="badge neutral">ROOT</span> ' : ''}${escHtml(r.pkg)}</td>
        <td>${escHtml(r.origin_pkg)}</td>
        <td><strong>${escHtml(r.cve)}</strong></td>
        <td><span class="badge ${escHtml(r.sev)}">${escHtml(r.sev)}</span></td>
      `;
      tr.addEventListener('click', () => {
        tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('selected-row'));
        tr.classList.add('selected-row');
        explainAuditRow('VulnImpact', [r.pkg, r.origin_pkg, r.cve, r.sev]);
      });
      tbody.appendChild(tr);
    }
  } else if (state.auditTab === 'lic') {
    thead.innerHTML = '<tr><th>Kind</th><th>Package</th><th>Detail</th><th>Copyleft License</th></tr>';
    const combined = [
      ...d.license_conflicts.map((c) => ({
        kind: 'LicenseConflict',
        pkg: c.root,
        detail: `Permissive root (${c.root_lic})`,
        lic: c.bad_lic,
        key: [c.root, c.root_lic, c.bad_lic],
      })),
      ...d.copyleft_risks.map((c) => ({
        kind: 'CopyleftRisk',
        pkg: c.pkg,
        detail: 'Transitive copyleft contagion',
        lic: c.lic,
        key: [c.pkg, c.lic],
      })),
    ].filter((r) => matchQ([r.kind, r.pkg, r.detail, r.lic]));
    if (combined.length === 0) {
      tbody.innerHTML = '<tr><td colspan="4" class="empty-cell">No strong copyleft license risks in production graph!</td></tr>';
      return;
    }
    for (const r of combined) {
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      tr.innerHTML = `
        <td><span class="badge ${r.kind === 'LicenseConflict' ? 'critical' : 'copyleft'}">${escHtml(r.kind)}</span></td>
        <td>${escHtml(r.pkg)}</td>
        <td>${escHtml(r.detail)}</td>
        <td><span class="badge copyleft">${escHtml(r.lic)}</span></td>
      `;
      tr.addEventListener('click', () => {
        tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('selected-row'));
        tr.classList.add('selected-row');
        explainAuditRow(r.kind, r.key);
      });
      tbody.appendChild(tr);
    }
  } else if (state.auditTab === 'hops') {
    thead.innerHTML = '<tr><th>Production Package</th><th>Shortest Hops (Min&lt;Int&gt;)</th></tr>';
    const rows = [...d.prod_dist]
      .sort((a, b) => Number(a.hops) - Number(b.hops) || a.pkg.localeCompare(b.pkg))
      .filter((r) => matchQ([r.pkg, r.hops]));
    for (const r of rows) {
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      tr.innerHTML = `
        <td>${r.pkg === d.root ? '<span class="badge neutral">ROOT</span> ' : ''}${escHtml(r.pkg)}</td>
        <td><span class="badge ${Number(r.hops) <= 1 ? 'safe' : 'neutral'}">${escHtml(r.hops)} hop${Number(r.hops) === 1 ? '' : 's'}</span></td>
      `;
      tr.addEventListener('click', () => {
        tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('selected-row'));
        tr.classList.add('selected-row');
        explainAuditRow('ProdDist', [r.pkg]);
      });
      tbody.appendChild(tr);
    }
  } else if (state.auditTab === 'translic') {
    thead.innerHTML = '<tr><th>Production Package</th><th>Transitive License Set (SetUnion)</th></tr>';
    const rows = [...d.trans_lic]
      .sort((a, b) => (a.pkg === d.root ? -1 : b.pkg === d.root ? 1 : a.pkg.localeCompare(b.pkg)))
      .filter((r) => matchQ([r.pkg, formatProofValue(r.lics)]));
    for (const r of rows) {
      const items = r.lics?.$set || (Array.isArray(r.lics) ? r.lics : []);
      const pills = items
        .map((l) => {
          const isBad = /GPL|AGPL|SSPL/i.test(l);
          return `<span class="badge ${isBad ? 'copyleft' : 'neutral'}" style="margin-right:4px;">${escHtml(l)}</span>`;
        })
        .join('');
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      tr.innerHTML = `<td>${escHtml(r.pkg)}</td><td>${pills || '—'}</td>`;
      tr.addEventListener('click', () => {
        tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('selected-row'));
        tr.classList.add('selected-row');
        explainAuditRow('TransLic', [r.pkg]);
      });
      tbody.appendChild(tr);
    }
  }
}

function renderWhatIfEdges() {
  const d = state.auditData;
  if (!d) return;
  const q = state.edgeFilter.trim().toLowerCase();

  // Prioritize edges that touch risky packages (CVE origins, copyleft risks, or already removed)
  const hotPkgs = new Set();
  for (const v of d.vuln_impacts) {
    hotPkgs.add(v.pkg);
    hotPkgs.add(v.origin_pkg);
  }
  for (const c of d.copyleft_risks) hotPkgs.add(c.pkg);

  const edges = [...d.edges]
    .filter((e) => !q || e.src.toLowerCase().includes(q) || e.dst.toLowerCase().includes(q))
    .sort((a, b) => {
      const score = (e) => (e.removed ? 3 : 0) + (hotPkgs.has(e.dst) ? 2 : 0) + (hotPkgs.has(e.src) ? 1 : 0);
      return score(b) - score(a) || a.src.localeCompare(b.src);
    });

  $('edge-count-pill').textContent = `${edges.length} edges${edges.length > 80 ? ' (top 80 shown)' : ''}`;
  const list = $('edge-list');
  list.innerHTML = '';

  const slice = edges.slice(0, 80);
  for (const e of slice) {
    const isHot = hotPkgs.has(e.dst);
    const row = document.createElement('div');
    row.className = `whatif-item${e.removed ? ' removed' : ''}${isHot && !e.removed ? ' hot' : ''}`;
    row.innerHTML = `
      <span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">
        ${escHtml(e.src)}<span class="edge-arrow">→</span>${escHtml(e.dst)}
      </span>
      <button class="btn sm ${e.removed ? 'restore' : 'danger'}" data-edge-toggle>
        ${e.removed ? 'Restore (add_fact)' : 'Break (retract)'}
      </button>
    `;
    row.querySelector('[data-edge-toggle]').addEventListener('click', () => {
      const t0 = performance.now();
      const raw = state.rt.api.audit_toggle_edge(e.src, e.dst, !e.removed);
      const elapsed = performance.now() - t0;
      const next = JSON.parse(raw);
      if (next.ok) {
        clearAuditError();
        state.auditData = next;
        renderAuditAll(elapsed, `${!e.removed ? 'retract' : 'add_fact'} ${e.src}→${e.dst}`);
      } else {
        showAuditError(next.diagnostic || next.message);
      }
    });
    list.appendChild(row);
  }
}

function renderWhatIfVex() {
  const d = state.auditData;
  if (!d) return;
  const list = $('vex-list');
  list.innerHTML = '';
  if (d.cves.length === 0) {
    list.innerHTML = '<div class="inspector-empty">No CVEs registered yet. Add a custom advisory below.</div>';
    return;
  }
  for (const c of d.cves) {
    const row = document.createElement('div');
    row.className = `whatif-item${c.exempt ? ' removed' : ''}`;
    row.innerHTML = `
      <label style="display:flex;align-items:center;gap:8px;cursor:pointer;flex:1;">
        <input type="checkbox" ${c.exempt ? 'checked' : ''} data-vex-toggle />
        <span class="badge ${escHtml(c.sev)}">${escHtml(c.sev)}</span>
        <strong>${escHtml(c.cve)}</strong>
        <span>on <code>${escHtml(c.pkg)}</code></span>
        <span style="color:var(--text-muted);font-size:11px;">${escHtml(c.summary)}</span>
      </label>
      <span class="badge ${c.exempt ? 'safe' : 'neutral'}">${c.exempt ? 'VEX Exempt' : 'Active'}</span>
    `;
    row.querySelector('[data-vex-toggle]').addEventListener('change', (ev) => {
      const exempt = ev.target.checked;
      const t0 = performance.now();
      const raw = state.rt.api.audit_toggle_vex(c.pkg, c.cve, exempt);
      const elapsed = performance.now() - t0;
      const next = JSON.parse(raw);
      if (next.ok) {
        clearAuditError();
        state.auditData = next;
        renderAuditAll(elapsed, `${exempt ? 'VEX exempt' : 'un-exempt'} ${c.cve}`);
      } else {
        ev.target.checked = !exempt;
        showAuditError(next.diagnostic || next.message);
      }
    });
    list.appendChild(row);
  }
}

// ============================================================
// PLAYGROUND MODE
// ============================================================
function loadPlaygroundPreset(key, autoRun = true) {
  const preset = PLAYGROUND_PRESETS[key];
  if (!preset) return;
  state.pgPreset = key;
  document.querySelectorAll('[data-preset]').forEach((b) => {
    b.classList.toggle('active-preset', b.getAttribute('data-preset') === key);
  });
  $('dsl-editor').value = preset.dsl;
  $('pg-query-diag').classList.remove('visible');
  if (autoRun) runPlayground(preset.defaultRel);
}

function runPlayground(preferredRel = null) {
  const src = $('dsl-editor').value;
  const prov = $('pg-prov-toggle').checked;
  const narrowIters = Number($('pg-narrow-iters')?.value ?? 4) || 0;
  const thresholdsCsv = $('pg-thresholds')?.value ?? '0,8,64,128';
  $('pg-diag-box').classList.remove('visible');
  $('pg-query-diag').classList.remove('visible');

  const t0 = performance.now();
  const raw = state.rt.api.playground_run_opts(src, prov, narrowIters, thresholdsCsv);
  const elapsed = performance.now() - t0;
  const data = JSON.parse(raw);

  if (!data.ok) {
    $('pg-diag-box').classList.add('visible');
    $('pg-diag-title').textContent = `Engine Diagnostic [${data.code}]`;
    $('pg-diag-pre').textContent = data.diagnostic || data.message;
    updateTopStats(null, elapsed);
    return;
  }

  state.pgData = data;
  updateTopStats(data.stats, elapsed);

  const rels = data.relations || [];
  const active =
    preferredRel && rels.some((r) => r.name === preferredRel)
      ? preferredRel
      : rels.find((r) => r.is_lat)?.name || rels[rels.length - 1]?.name || null;
  state.pgActiveRel = active;
  renderPlaygroundTabs();
  renderPlaygroundTable();

  // Auto-explain first row of selected relation when provenance is on
  if (prov && active) {
    const relObj = rels.find((r) => r.name === active);
    if (relObj && relObj.rows.length > 0) {
      explainPlaygroundRow(relObj, relObj.rows[0]);
    }
  }
}

function renderPlaygroundTabs() {
  const wrap = $('pg-rel-tabs');
  wrap.innerHTML = '';
  const rels = state.pgData?.relations || [];
  for (const r of rels) {
    const btn = document.createElement('button');
    btn.className = `tab-btn${r.name === state.pgActiveRel ? ' active' : ''}`;
    btn.innerHTML = `${escHtml(r.name)}<span class="tab-count">${r.rows.length}</span>`;
    btn.addEventListener('click', () => {
      state.pgActiveRel = r.name;
      renderPlaygroundTabs();
      renderPlaygroundTable();
    });
    wrap.appendChild(btn);
  }
}

function explainPlaygroundRow(relObj, row) {
  const keyArr = [];
  for (let i = 0; i < relObj.key_arity; i++) {
    keyArr.push(row[relObj.cols[i]]);
  }
  const t0 = performance.now();
  const resp = state.rt.api.playground_explain(relObj.name, JSON.stringify(keyArr));
  const elapsed = performance.now() - t0;
  showProofDag(relObj.name, keyArr, resp, elapsed);
}

function renderPlaygroundTable() {
  const relObj = (state.pgData?.relations || []).find((r) => r.name === state.pgActiveRel);
  const thead = $('pg-thead');
  const tbody = $('pg-tbody');
  tbody.innerHTML = '';
  if (!relObj) {
    thead.innerHTML = '';
    return;
  }
  thead.innerHTML = `<tr>${relObj.cols
    .map((c, idx) => `<th>${escHtml(c)}${relObj.is_lat && idx === relObj.cols.length - 1 ? ' (lattice)' : ''}</th>`)
    .join('')}</tr>`;
  if (relObj.rows.length === 0) {
    tbody.innerHTML = `<tr><td colspan="${Math.max(1, relObj.cols.length)}" class="empty-cell">0 rows</td></tr>`;
    return;
  }
  for (const row of relObj.rows) {
    const tr = document.createElement('tr');
    tr.className = 'clickable-row';
    tr.innerHTML = relObj.cols.map((c) => `<td>${escHtml(formatProofValue(row[c]))}</td>`).join('');
    tr.addEventListener('click', () => {
      tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('selected-row'));
      tr.classList.add('selected-row');
      explainPlaygroundRow(relObj, row);
    });
    tbody.appendChild(tr);
  }
}

// ============================================================
// BOOT & EVENT WIRING
// ============================================================
function parseBootParams() {
  const params = new URLSearchParams(window.location.search);
  const rawBackend = params.get('backend');
  const backend = rawBackend === 'wasm-gc' || rawBackend === 'js-esm' ? rawBackend : 'auto';
  const rawPreset = params.get('preset');
  const preset = rawPreset && Object.hasOwn(PLAYGROUND_PRESETS, rawPreset) ? rawPreset : null;
  const rawMode = params.get('mode');
  const mode = preset ? 'playground' : rawMode === 'playground' || rawMode === 'audit' ? rawMode : 'audit';
  return { backend, preset, mode };
}

async function initBackend(preferred = 'auto') {
  state.rt = await loadRuntime(preferred);
  $('engine-version').textContent = `v${state.rt.version}`;
  $('backend-toggle').textContent = `Backend: ${state.rt.backend === 'wasm-gc' ? 'Wasm-GC' : 'JS ESM'}`;
}

async function main() {
  const boot = parseBootParams();
  state.dagViewer = new ProofDagViewer($('dag-svg-container'), $('dag-inspector'));
  await initBackend(boot.backend);

  // Backend switcher
  $('backend-toggle').addEventListener('click', async () => {
    const next = state.rt.backend === 'wasm-gc' ? 'js-esm' : 'wasm-gc';
    try {
      await initBackend(next);
      if (state.mode === 'audit' && state.auditRawDoc) {
        loadAuditDocument(state.auditRawDoc, state.auditSourceName);
      } else if (state.mode === 'playground') {
        runPlayground(state.pgActiveRel);
      }
    } catch {
      $('backend-toggle').textContent = `Backend: ${state.rt.backend} (switch failed)`;
    }
  });

  // Mode buttons
  $('mode-audit-btn').addEventListener('click', () => setMode('audit'));
  $('mode-playground-btn').addEventListener('click', () => setMode('playground'));

  // Sample loaders
  $('btn-sample-npm').addEventListener('click', () => {
    loadAuditDocument(JSON.stringify(SAMPLE_NPM_LOCKFILE), 'fintech-checkout package-lock.json (built-in)');
  });
  $('btn-sample-cdx').addEventListener('click', () => {
    loadAuditDocument(JSON.stringify(SAMPLE_CYCLONEDX_SBOM), 'payment-api CycloneDX 1.5 SBOM (built-in)');
  });
  $('btn-sample-520').addEventListener('click', async () => {
    try {
      const resp = await fetch(SAMPLE_520_URL);
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const txt = await resp.text();
      loadAuditDocument(txt, 'npm-lock-520pkgs.json (524 packages)');
    } catch (err) {
      showAuditError(`Failed to load 524-pkg sample: ${err.message}`);
    }
  });
  $('btn-open-audit-rules').addEventListener('click', () => {
    setMode('playground');
    $('dsl-editor').value =
      state.rt.api.audit_rules_dsl() +
      '\n// Add facts below and click Run!\nRoot("app").\nPkg("app", "app", "1.0.0", false).\nPkgLic("app", "MIT").\n';
    runPlayground('ProdDist');
  });

  // File drag-and-drop & file picker
  const dz = $('dropzone');
  dz.addEventListener('dragover', (e) => {
    e.preventDefault();
    dz.classList.add('drag-over');
  });
  dz.addEventListener('dragleave', () => dz.classList.remove('drag-over'));
  dz.addEventListener('drop', async (e) => {
    e.preventDefault();
    dz.classList.remove('drag-over');
    const file = e.dataTransfer?.files?.[0];
    if (!file) return;
    loadAuditDocument(await file.text(), file.name);
  });
  $('file-input').addEventListener('change', async (e) => {
    const file = e.target.files?.[0];
    if (!file) return;
    loadAuditDocument(await file.text(), file.name);
    e.target.value = '';
  });

  // Audit tabs & search
  $('audit-tabs').querySelectorAll('.tab-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      state.auditTab = btn.getAttribute('data-tab');
      $('audit-tabs').querySelectorAll('.tab-btn').forEach((b) => b.classList.toggle('active', b === btn));
      renderAuditTable();
    });
  });
  $('audit-search').addEventListener('input', (e) => {
    state.auditSearch = e.target.value;
    renderAuditTable();
  });

  // What-If tabs, filter, reset, custom CVE
  $('whatif-tab-edges').addEventListener('click', () => {
    $('whatif-tab-edges').classList.add('active');
    $('whatif-tab-vex').classList.remove('active');
    $('whatif-edges-pane').classList.remove('hidden');
    $('whatif-vex-pane').classList.add('hidden');
  });
  $('whatif-tab-vex').addEventListener('click', () => {
    $('whatif-tab-vex').classList.add('active');
    $('whatif-tab-edges').classList.remove('active');
    $('whatif-vex-pane').classList.remove('hidden');
    $('whatif-edges-pane').classList.add('hidden');
  });
  $('edge-filter').addEventListener('input', (e) => {
    state.edgeFilter = e.target.value;
    renderWhatIfEdges();
  });
  $('btn-reset-whatif').addEventListener('click', () => {
    if (state.auditRawDoc) loadAuditDocument(state.auditRawDoc, state.auditSourceName);
  });
  $('custom-cve-form').addEventListener('submit', (e) => {
    e.preventDefault();
    const pkg = $('cve-pkg').value.trim();
    const cve = $('cve-id').value.trim();
    const sev = $('cve-sev').value;
    const sum = $('cve-sum').value.trim();
    if (!pkg || !cve) return;
    const t0 = performance.now();
    const raw = state.rt.api.audit_add_cve(pkg, cve, sev, sum);
    const elapsed = performance.now() - t0;
    const next = JSON.parse(raw);
    if (next.ok) {
      clearAuditError();
      state.auditData = next;
      renderAuditAll(elapsed, `add_fact Cve(${pkg}, ${cve})`);
      $('cve-pkg').value = '';
      $('cve-id').value = '';
    } else {
      showAuditError(next.diagnostic || next.message);
    }
  });

  // Playground presets & execution
  document.querySelectorAll('[data-preset]').forEach((btn) => {
    btn.addEventListener('click', () => loadPlaygroundPreset(btn.getAttribute('data-preset'), true));
  });
  $('btn-inject-e006').addEventListener('click', () => {
    $('dsl-editor').value = E006_ERROR_SNIPPET;
    runPlayground();
  });
  $('btn-pg-run').addEventListener('click', () => runPlayground(state.pgActiveRel));
  $('dsl-editor').addEventListener('keydown', (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
      e.preventDefault();
      runPlayground(state.pgActiveRel);
    }
  });
  $('btn-pg-query-rel').addEventListener('click', () => {
    const rel = $('pg-rel-input').value.trim();
    if (!rel) return;
    const res = JSON.parse(state.rt.api.playground_query_rel(rel));
    const box = $('pg-query-diag');
    const pre = $('pg-query-diag-pre');
    box.classList.add('visible');
    if (!res.ok) {
      pre.textContent = res.diagnostic || res.message;
    } else {
      pre.textContent = `OK: ${res.rel} returned ${res.rows.length} row(s):\n${JSON.stringify(res.rows, null, 2)}`;
    }
  });

  // DAG controls
  $('btn-dag-zoom-in').addEventListener('click', () => state.dagViewer.zoomBy(1.2));
  $('btn-dag-zoom-out').addEventListener('click', () => state.dagViewer.zoomBy(0.83));
  $('btn-dag-fit').addEventListener('click', () => state.dagViewer.fitToView());
  $('btn-dag-toggle-json').addEventListener('click', () => setDagJsonMode(!state.dagJsonMode));

  // Race-free initial route based on URLSearchParams
  if (boot.preset) {
    state.pgPreset = boot.preset;
    setMode('playground');
  } else if (boot.mode === 'playground') {
    setMode('playground');
  } else {
    loadAuditDocument(JSON.stringify(SAMPLE_NPM_LOCKFILE), 'fintech-checkout package-lock.json (built-in)');
  }
}

main().catch((err) => {
  console.error('[latticelog-playground] boot failed:', err);
  $('engine-version').textContent = 'boot error';
  showBootError(err);
});
