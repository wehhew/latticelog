import { createWorkerRuntime } from './runtime.js';
import {
  SAMPLE_NPM_LOCKFILE,
  SAMPLE_CYCLONEDX_SBOM,
  PLAYGROUND_PRESETS,
  E006_ERROR_SNIPPET,
} from './samples.js';
import { ProofDagViewer, formatProofValue } from './dag.js';
import { DslCodeEditor } from './editor.js';
import {
  buildShareUrl,
  decodeShareHash,
  encodeSharePayload,
  generateCoreTsSnippet,
} from './share.js';
import { buildSarifReport, buildStandaloneProofDagSvg } from './export.js';
import {
  DOCS_URL,
  DSL_CHEATSHEET,
  I18N,
  NODE_TYPE_META,
  SCENARIO_CARDS,
  loadGuideHidden,
  persistGuideHidden,
  persistLang,
  resolveInitialLang,
} from './i18n.js';

const $ = (id) => document.getElementById(id);

const SAMPLE_520_URL = new URL('./samples/npm-lock-520pkgs.json', import.meta.url);

const state = {
  rt: null,
  lang: 'en',
  guideHidden: false,
  mode: 'audit', // 'audit' | 'playground'
  workerBusy: false,
  auditSeq: 0,
  pgSeq: 0,
  dagSeq: 0,
  hashSeq: 0,
  auditWorkerGen: -1,
  pgWorkerGen: -1,
  auditOps: [],
  lastPgRun: null,
  // Audit state
  auditInitialized: false,
  auditBackend: null,
  auditElapsedMs: null,
  lastAuditErrCode: null,
  auditRawDoc: null,
  auditSourceKind: 'npm', // 'npm' | 'cdx' | '520' | 'custom'
  auditCustomName: '',
  auditData: null,
  auditBaseline: null,
  auditTab: 'vuln', // 'vuln' | 'lic' | 'hops' | 'translic'
  auditSearch: '',
  auditSelectedKey: null,
  edgeFilter: '',
  lastWhatIfAction: null,
  // Playground state
  pgInitialized: false,
  pgBackend: null,
  pgElapsedMs: null,
  pgProvEnabled: true,
  lastQueryNeedRun: false,
  pgData: null,
  pgActiveRel: null,
  pgPreset: 'sbom',
  pgScenario: 'sbom', // 'sbom' | 'guard' | 'rbac' | 'mesh' | 'ssa' | 'e006' | 'audit-rules' | 'shared'
  pgSelectedRowIdx: 0,
  lastDiagCode: null,
  lastDiagLine: null,
  editor: null,
  // Top stats cache for live language switch
  lastStats: null,
  lastElapsedMs: null,
  // DAG state
  dagJsonMode: false,
  lastDag: null,
  lastDagMeta: { kind: 'idle' },
  dagViewer: null,
};

function dict() {
  return I18N[state.lang] || I18N.en;
}

async function copyTextToClipboard(text) {
  if (typeof navigator !== 'undefined' && navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      // Fall through to execCommand fallback on restricted / non-secure origins
    }
  }
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.setAttribute('readonly', '');
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  let ok = false;
  try {
    ok = document.execCommand('copy');
  } finally {
    document.body.removeChild(ta);
  }
  if (!ok) throw new Error('Clipboard write unavailable');
  return true;
}

function triggerFileDownload(filename, content, mimeType) {
  const blob = new Blob([content], { type: mimeType });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  a.style.display = 'none';
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

const feedbackTimers = new WeakMap();
function flashButtonFeedback(btn, tempText, restoreText, ok = true) {
  if (!btn) return;
  const prev = feedbackTimers.get(btn);
  if (prev) clearTimeout(prev);
  btn.textContent = tempText;
  btn.classList.toggle('copied-ok', ok);
  const t = setTimeout(() => {
    btn.classList.remove('copied-ok');
    btn.textContent = restoreText();
    feedbackTimers.delete(btn);
  }, 1600);
  feedbackTimers.set(btn, t);
}

function syncWorkerBusyUi(busy) {
  state.workerBusy = Boolean(busy);
  const cancelBtn = $('btn-pg-cancel');
  if (cancelBtn) {
    cancelBtn.classList.toggle('hidden', !state.workerBusy || !state.rt?.usingWorker);
  }
  if (state.workerBusy) {
    const statTime = $('stat-time');
    if (statTime) statTime.textContent = dict().statusRunning;
  } else {
    updateTopStats(state.lastStats, state.lastElapsedMs);
  }
}

function registerServiceWorker() {
  if (typeof navigator === 'undefined' || !('serviceWorker' in navigator)) return;
  if (typeof window === 'undefined') return;
  const proto = window.location.protocol;
  if (proto !== 'https:' && proto !== 'http:') return;
  navigator.serviceWorker.register('./sw.js', { scope: './' }).catch((err) => {
    console.info('[latticelog] Service Worker registration skipped:', err?.message || err);
  });
}

function fmtMs(ms) {
  if (ms < 1) return `${(ms * 1000).toFixed(0)} µs`;
  return `${ms.toFixed(2)} ms`;
}

function makeEl(tag, className, text) {
  const el = document.createElement(tag);
  if (className) el.className = className;
  if (text !== undefined) el.textContent = String(text);
  return el;
}

function makeCode(text) {
  const el = document.createElement('code');
  el.textContent = String(text ?? '');
  return el;
}

function getAuditSourceDisplayName() {
  const d = dict();
  if (state.auditSourceKind === 'npm') return d.sampleNpmName;
  if (state.auditSourceKind === 'cdx') return d.sampleCdxName;
  if (state.auditSourceKind === '520') return d.sample520Name;
  return state.auditCustomName || 'custom.json';
}

function getAuditSourceFilename() {
  if (state.auditSourceKind === 'npm') return 'package-lock.json';
  if (state.auditSourceKind === 'cdx') return 'cyclonedx-sbom.json';
  if (state.auditSourceKind === '520') return 'npm-lock-520pkgs.json';
  return state.auditCustomName || 'manifest.json';
}

function renderLoadedSourceLabel() {
  const el = $('loaded-source-label');
  const d = dict();
  if (!state.auditData) {
    el.textContent = d.dropzoneDefaultHint;
    return;
  }
  const parts = d.loadedSource(getAuditSourceDisplayName(), state.auditData.format, state.auditData.root);
  const frag = document.createDocumentFragment();
  frag.appendChild(document.createTextNode(parts.prefix));
  const strong = document.createElement('strong');
  strong.textContent = parts.name;
  frag.appendChild(strong);
  frag.appendChild(document.createTextNode(parts.mid1));
  frag.appendChild(makeCode(parts.fmt));
  frag.appendChild(document.createTextNode(parts.mid2));
  frag.appendChild(makeCode(parts.root));
  el.replaceChildren(frag);
}

function showAuditError(msg) {
  $('audit-error').classList.add('visible');
  $('audit-error-pre').textContent = String(msg || dict().auditUnknownError);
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
  state.lastStats = stats;
  state.lastElapsedMs = elapsedMs;
  const d = dict();
  $('stat-time').textContent = d.statEval(elapsedMs === null || elapsedMs === undefined ? '—' : fmtMs(elapsedMs));
  $('stat-facts').textContent = d.statFacts(stats ? stats.total_facts : '—');
  $('stat-iters').textContent = d.statIters(stats ? stats.iterations : '—');
  $('stat-strata').textContent = d.statStrata(stats ? stats.strata_evaluated : '—');
  $('stat-proofs').textContent = d.statProofs(stats ? stats.proof_nodes : '—');
}

function renderScenarioCard() {
  const cards = SCENARIO_CARDS[state.lang] || SCENARIO_CARDS.en;
  let key;
  if (state.mode === 'audit') {
    key = `audit-${state.auditSourceKind}`;
  } else {
    key = state.pgScenario || state.pgPreset || 'sbom';
  }
  const card = cards[key] || cards['audit-npm'];
  $('scenario-badge').textContent = card.badge;
  $('scenario-title').textContent = card.title;
  $('scenario-what').textContent = card.what;
  $('scenario-try').textContent = card.tryNext;
}

function renderDslCheatsheet() {
  const sheet = DSL_CHEATSHEET[state.lang] || DSL_CHEATSHEET.en;
  $('dsl-cheatsheet-summary').textContent = sheet.summary;
  const body = $('dsl-cheatsheet-body');
  const frag = document.createDocumentFragment();
  for (const item of sheet.items) {
    const codeWrap = makeEl('div', 'cheatsheet-code');
    codeWrap.appendChild(makeCode(item.code));
    const descWrap = makeEl('div', 'cheatsheet-desc', item.desc);
    frag.appendChild(codeWrap);
    frag.appendChild(descWrap);
  }
  body.replaceChildren(frag);
}

function applyGuideVisibility() {
  const bar = $('onboarding-guide');
  const btn = $('btn-show-guide');
  bar.classList.toggle('hidden', state.guideHidden);
  btn.classList.toggle('accent', state.guideHidden);
}

function renderLangToggleButton() {
  const btn = $('lang-toggle');
  const zhSpan = makeEl('span', state.lang === 'zh' ? 'lang-active' : '', '中文');
  const sepSpan = makeEl('span', 'lang-sep', '/');
  const enSpan = makeEl('span', state.lang === 'en' ? 'lang-active' : '', 'EN');
  btn.replaceChildren(zhSpan, document.createTextNode(' '), sepSpan, document.createTextNode(' '), enSpan);
}

function renderBackendBadge() {
  const d = dict();
  const btn = $('backend-toggle');
  btn.title = d.backendSwitchTitle;
  if (!state.rt) {
    btn.textContent = d.backendLabel('…');
    return;
  }
  const label = state.rt.backend === 'wasm-gc' ? 'Wasm-GC' : 'JS ESM';
  btn.textContent = d.backendLabel(label);
}

function parseDiagnosticLine(diagText) {
  if (!diagText || typeof diagText !== 'string') return null;
  const m = diagText.match(/-->\s*line\s+(\d+)/i) || diagText.match(/\bline\s+(\d+)\b/i);
  if (!m) return null;
  const n = Number(m[1]);
  return Number.isInteger(n) && n > 0 ? n : null;
}

function jumpToEditorLine(line) {
  if (!line || !state.editor) return;
  const ws = $('workspace');
  if (ws && ws.dataset.mobileActive !== 'primary') {
    setMobilePane('primary');
  }
  state.editor.scrollToLine(line);
}

function makeDiagJumpAction() {
  if (!state.lastDiagLine) return null;
  const line = state.lastDiagLine;
  return {
    label: dict().btnJumpLine(line),
    onClick: () => jumpToEditorLine(line),
  };
}

function syncDiagJumpButton() {
  const btn = $('btn-diag-jump');
  if (!btn) return;
  if (state.lastDiagLine) {
    btn.textContent = dict().btnJumpLine(state.lastDiagLine);
    btn.classList.remove('hidden');
  } else {
    btn.classList.add('hidden');
  }
}

function syncDagPaneChrome() {
  const hasDag = Boolean(state.lastDag);
  const pane = $('dag-pane');
  if (pane) pane.classList.toggle('is-empty', !hasDag);
  const present = state.dagViewer?.presentTypes || new Set();
  document.querySelectorAll('#dag-legend .legend-chip').forEach((chip) => {
    const type = chip.getAttribute('data-legend-type');
    chip.classList.toggle('hidden', !hasDag || !present.has(type));
  });
}

function renderMobileTabLabels() {
  const d = dict();
  const p = $('mobile-tab-primary');
  const dg = $('mobile-tab-dag');
  const s = $('mobile-tab-secondary');
  if (!p || !dg || !s) return;
  if (state.mode === 'audit') {
    p.textContent = d.mobileTabResults;
    dg.textContent = d.mobileTabDag;
    s.textContent = d.mobileTabWhatif;
  } else {
    p.textContent = d.mobileTabEditor;
    dg.textContent = d.mobileTabDag;
    s.textContent = d.mobileTabResults;
  }
}

function setMobilePane(pane) {
  const ws = $('workspace');
  if (!ws) return;
  ws.dataset.mobileActive = pane;
  document.querySelectorAll('#mobile-pane-tabs .mobile-tab-btn').forEach((b) => {
    b.classList.toggle('active', b.getAttribute('data-mobile-pane') === pane);
  });
  if (pane === 'dag' && state.lastDag && state.dagViewer) {
    requestAnimationFrame(() => state.dagViewer.focusRoot());
  }
}

function syncActiveSampleButtons(sourceKind) {
  const map = {
    npm: 'btn-sample-npm',
    cdx: 'btn-sample-cdx',
    520: 'btn-sample-520',
  };
  for (const [kind, id] of Object.entries(map)) {
    const btn = $(id);
    if (btn) btn.classList.toggle('active-sample', kind === sourceKind);
  }
}

function syncCameraModeButtons(mode) {
  const f = $('btn-dag-focus');
  const fit = $('btn-dag-fit');
  if (f) f.classList.toggle('is-active', mode === 'focus');
  if (fit) fit.classList.toggle('is-active', mode === 'fit');
}

function formatDagTargetSummary(rel, keyArr) {
  const parts = (keyArr || []).map((k) => (typeof k === 'string' ? k : formatProofValue(k))).filter(Boolean);
  if (parts.length <= 2) return [rel, ...parts].join(' · ');
  return `${rel} · ${parts[0]} · ${parts[2] || parts[1]}`;
}

function renderDagHeaderText() {
  const d = dict();
  $('dag-heading').textContent = d.dagHeading;
  $('btn-dag-focus').textContent = d.btnFocusRoot;
  $('btn-dag-focus').title = d.btnFocusRootTitle;
  $('btn-dag-zoom-out').title = d.btnZoomOutTitle;
  $('btn-dag-fit').textContent = d.btnFit;
  $('btn-dag-fit').title = d.btnFitTitle;
  $('btn-dag-zoom-in').title = d.btnZoomInTitle;
  const svgBtn = $('btn-dag-export-svg');
  if (svgBtn) {
    svgBtn.textContent = d.btnExportSvg;
    svgBtn.title = d.btnExportSvgTitle;
  }
  $('btn-dag-toggle-json').textContent = state.dagJsonMode ? d.btnSvgGraph : d.btnRawJson;
  syncCameraModeButtons(state.dagViewer?.cameraMode || 'fit');

  const meta = state.lastDagMeta || { kind: 'idle' };
  const targetEl = $('dag-target');
  if (meta.kind === 'ok') {
    $('dag-meta').textContent = d.dagMetaNodes(meta.nodeCount, fmtMs(meta.elapsedMs));
    targetEl.textContent = formatDagTargetSummary(meta.rel, meta.keyArr);
    targetEl.title = `explain("${meta.rel}", ${JSON.stringify(meta.keyArr)})`;
  } else if (meta.kind === 'error') {
    $('dag-meta').textContent = d.dagMetaError(meta.code);
    targetEl.textContent = `${meta.rel}(${meta.keyArr.join(', ')}) — ${meta.message}`;
    targetEl.title = targetEl.textContent;
  } else if (meta.kind === 'diag_error') {
    $('dag-meta').textContent = d.dagMetaDiagError(meta.code);
    targetEl.textContent = d.dagTargetDiagError(meta.code);
    targetEl.title = '';
  } else if (meta.kind === 'not_found') {
    $('dag-meta').textContent = d.dagMetaNotFound;
    targetEl.textContent = d.dagTargetAbsent(meta.rel, meta.keyArr.join(', '));
    targetEl.title = '';
  } else if (meta.kind === 'empty_rows') {
    $('dag-meta').textContent = d.dagMetaIdle;
    targetEl.textContent = d.dagTargetDefault;
    targetEl.title = '';
  } else {
    $('dag-meta').textContent = d.dagMetaIdle;
    targetEl.textContent = d.dagTargetDefault;
    targetEl.title = '';
  }

  const legendMeta = NODE_TYPE_META[state.lang] || NODE_TYPE_META.en;
  document.querySelectorAll('#dag-legend .legend-chip').forEach((chip) => {
    const type = chip.getAttribute('data-legend-type');
    const info = legendMeta[type];
    if (!info) return;
    chip.title = info.tip;
    const txt = chip.querySelector('.legend-text');
    if (txt) txt.textContent = info.legend;
  });
}

function applyLanguage(lang, { persist = false } = {}) {
  state.lang = lang === 'zh' ? 'zh' : 'en';
  if (persist) persistLang(state.lang);

  const d = dict();
  document.documentElement.lang = state.lang;
  document.title = d.pageTitle;

  renderLangToggleButton();
  $('pill-offline').textContent = d.offlinePill;
  $('pill-offline-wrap').title = d.offlineTitle;
  renderBackendBadge();
  $('btn-show-guide').textContent = d.guideRestoreBtn;
  $('btn-show-guide').title = d.guideRestoreTitle;

  const docsLink = $('link-docs');
  docsLink.href = DOCS_URL[state.lang] || DOCS_URL.en;
  docsLink.textContent = d.navDocs;
  const npmLink = $('link-npm');
  if (npmLink) {
    npmLink.textContent = d.navNpm;
    npmLink.title = d.navNpmTitle;
  }
  $('link-github').textContent = d.navGithub;
  $('link-mcp').textContent = d.navMcp;

  $('mode-audit-btn').textContent = d.modeAudit;
  $('mode-playground-btn').textContent = d.modePlayground;
  renderMobileTabLabels();

  $('boot-error-title').textContent = d.bootErrorTitle;
  $('onboarding-text').textContent = d.onboardingText;
  $('btn-hide-guide').textContent = d.hideGuideBtn;
  applyGuideVisibility();
  $('drop-overlay-title').textContent = d.dropOverlayTitle;

  // Dropzone & Audit labels
  $('choose-file-text').textContent = d.chooseFile;
  $('btn-sample-npm').textContent = d.btnSampleNpm;
  $('btn-sample-cdx').textContent = d.btnSampleCdx;
  $('btn-sample-520').textContent = d.btnSample520;
  const auditSarifBtn = $('btn-audit-export-sarif');
  if (auditSarifBtn) {
    auditSarifBtn.textContent = d.btnExportSarif;
    auditSarifBtn.title = d.btnExportSarifTitle;
  }
  $('btn-open-audit-rules').textContent = d.btnInspectRules;
  $('btn-open-audit-rules').title = d.btnInspectRulesTitle;
  $('audit-error-title').textContent = d.auditErrorTitle;
  renderLoadedSourceLabel();

  $('kpi-prod-label').textContent = d.kpiProd;
  $('kpi-vuln-label').textContent = d.kpiVuln;
  $('kpi-lic-label').textContent = d.kpiLic;
  $('kpi-time-label').textContent = d.kpiTime;
  $('btn-reset-whatif').textContent = d.btnResetWhatif;

  $('tab-vuln-label').textContent = d.tabVuln;
  $('tab-lic-label').textContent = d.tabLic;
  $('tab-hops-label').textContent = d.tabHops;
  $('tab-translic-label').textContent = d.tabTranslic;
  $('audit-search').placeholder = d.auditSearchPlaceholder;

  $('whatif-title').textContent = d.whatifTitlePrefix;
  $('whatif-tab-edges').textContent = d.whatifTabEdges;
  $('whatif-tab-vex').textContent = d.whatifTabVex;
  $('edge-filter').placeholder = d.edgeFilterPlaceholder;
  $('cve-pkg').placeholder = d.cvePkgPlaceholder;
  $('cve-id').placeholder = d.cveIdPlaceholder;
  $('cve-sum').placeholder = d.cveSumPlaceholder;
  if ($('cve-sum').value === I18N.en.cveSumDefault || $('cve-sum').value === I18N.zh.cveSumDefault) {
    $('cve-sum').value = d.cveSumDefault;
  }
  $('btn-add-cve').textContent = d.btnAddCve;

  // Playground labels
  document.querySelectorAll('[data-preset]').forEach((btn) => {
    const key = btn.getAttribute('data-preset');
    if (d.presetLabels[key]) btn.textContent = d.presetLabels[key];
  });
  $('btn-inject-e006').textContent = d.btnInjectE006;
  $('pg-prov-label').textContent = d.pgProvLabel;
  $('pg-narrow-label').textContent = d.pgNarrowLabel;
  $('pg-thresh-label').textContent = d.pgThreshLabel;
  if ($('pg-timeout-label')) $('pg-timeout-label').textContent = d.pgTimeoutLabel;
  if ($('pg-timeout-off-opt')) $('pg-timeout-off-opt').textContent = d.pgTimeoutOff;
  const shareBtn = $('btn-pg-share');
  if (shareBtn && !feedbackTimers.has(shareBtn)) {
    shareBtn.textContent = d.btnShareLink;
    shareBtn.title = d.btnShareLinkTitle;
  }
  const copyTsBtn = $('btn-pg-copy-ts');
  if (copyTsBtn && !feedbackTimers.has(copyTsBtn)) {
    copyTsBtn.textContent = d.btnCopyTs;
    copyTsBtn.title = d.btnCopyTsTitle;
  }
  const cancelBtn = $('btn-pg-cancel');
  if (cancelBtn) {
    cancelBtn.textContent = d.btnCancelRun;
    cancelBtn.title = d.btnCancelRunTitle;
  }
  const pgSarifBtn = $('btn-pg-export-sarif');
  if (pgSarifBtn) {
    pgSarifBtn.textContent = d.btnExportSarif;
    pgSarifBtn.title = d.btnExportSarifTitle;
  }
  const isMac = typeof navigator !== 'undefined' && /mac/i.test(navigator.platform || '');
  $('btn-pg-run').textContent = d.btnPgRun;
  $('btn-pg-run').title = `${d.btnPgRun} (${isMac ? '⌘↵' : 'Ctrl+↵'})`;
  $('pg-diag-title').textContent = state.lastDiagCode ? d.pgDiagTitle(state.lastDiagCode) : d.pgDiagDefault;
  syncDiagJumpButton();

  $('pg-query-title').textContent = d.pgQueryTitlePrefix;
  $('pg-rel-input').placeholder = d.pgRelPlaceholder;
  $('btn-pg-query-rel').textContent = d.btnPgQueryRel;
  $('pg-derived-title').textContent = d.pgDerivedTitle;

  renderScenarioCard();
  renderDslCheatsheet();
  updateTopStats(state.lastStats, state.lastElapsedMs);
  renderDagHeaderText();

  if (state.auditData) {
    renderAuditAll(state.auditElapsedMs ?? 0, state.lastWhatIfAction, { autoExplain: false });
  } else {
    $('kpi-prod-sub').textContent = d.kpiProdSubInit;
    $('kpi-vuln-sub').textContent = d.kpiVulnSubInit;
    $('kpi-lic-sub').textContent = d.kpiLicSubInit;
    $('kpi-time-sub').textContent = d.kpiTimeSubInit;
    $('edge-count-pill').textContent = d.edgeCount(0, false);
  }

  if (state.pgData) {
    renderPlaygroundTabs();
    renderPlaygroundTable({ autoExplainFirst: false });
  } else if (state.lastQueryNeedRun && $('pg-query-diag').classList.contains('visible')) {
    $('pg-query-diag-pre').textContent = d.pgQueryNeedRun;
  }

  if (state.dagViewer) {
    state.dagViewer.setLang(state.lang);
    if (!state.lastDag) {
      const kind = state.lastDagMeta?.kind;
      if (kind === 'diag_error') {
        state.dagViewer.clear(
          d.dagEmptyDiagError(state.lastDagMeta.code),
          state.mode === 'playground' ? makeDiagJumpAction() : null,
        );
      } else if (kind === 'empty_rows') {
        state.dagViewer.clear(d.dagEmptyNoRows);
      } else if (kind === 'prov_disabled' || kind === 'not_found') {
        state.dagViewer.clear(d.dagEmptyAbsent);
      } else if (kind === 'idle' || !kind) {
        state.dagViewer.clear(d.dagEmptyDefault);
      }
    } else {
      // Reframe after language switch because wrapped inspector text can alter SVG stage height
      requestAnimationFrame(() => state.dagViewer?.reframe());
    }
  }
  syncDagPaneChrome();
}

function setMode(mode) {
  state.mode = mode;
  $('mode-audit-btn').classList.toggle('active', mode === 'audit');
  $('mode-playground-btn').classList.toggle('active', mode === 'playground');
  $('audit-view').classList.toggle('hidden', mode !== 'audit');
  $('playground-view').classList.toggle('hidden', mode !== 'playground');
  renderMobileTabLabels();
  renderScenarioCard();
  if (mode === 'playground') {
    if (state.editor) state.editor.updateMetrics();
    if (!state.pgInitialized) {
      loadPlaygroundPreset(state.pgPreset, true);
    } else if (state.pgData && (state.pgBackend !== state.rt?.backend || state.pgWorkerGen !== state.rt?.generation)) {
      runPlayground(state.pgActiveRel);
    } else if (state.pgData) {
      updateTopStats(state.pgData.stats, state.pgElapsedMs);
      renderPlaygroundTabs();
      renderPlaygroundTable({ autoExplainFirst: state.pgProvEnabled });
      if (!state.pgProvEnabled) {
        clearProofDag(dict().dagEmptyAbsent, { kind: 'prov_disabled' });
      }
    } else {
      updateTopStats(null, state.pgElapsedMs);
      const code = state.lastDiagCode || 'ERR';
      clearProofDag(dict().dagEmptyDiagError(code), { kind: 'diag_error', code }, makeDiagJumpAction());
    }
  } else if (mode === 'audit') {
    if (!state.auditInitialized) {
      loadAuditDocument(JSON.stringify(SAMPLE_NPM_LOCKFILE), 'npm');
    } else if (
      state.auditData &&
      (state.auditBackend !== state.rt?.backend || state.auditWorkerGen !== state.rt?.generation)
    ) {
      loadAuditDocument(state.auditRawDoc, state.auditSourceKind, state.auditCustomName);
    } else if (state.auditData) {
      updateTopStats(state.auditData.stats, state.auditElapsedMs);
      renderAuditTable({ autoExplainFirst: true });
    } else {
      updateTopStats(null, state.auditElapsedMs);
      const code = state.lastAuditErrCode || 'AUDIT';
      clearProofDag(dict().dagEmptyDiagError(code), { kind: 'diag_error', code });
    }
  }
}

// ============================================================
// Proof DAG helper
// ============================================================
function clearProofDag(placeholderText, meta = { kind: 'idle' }, action = null) {
  state.lastDag = null;
  state.lastDagMeta = meta;
  if (state.dagJsonMode) {
    state.dagJsonMode = false;
    $('dag-svg-container').classList.remove('hidden');
    $('dag-json-wrap').classList.remove('visible');
  }
  renderDagHeaderText();
  $('dag-json-pre').textContent = '';
  if (state.dagViewer) {
    state.dagViewer.clear(placeholderText, action);
  }
  syncDagPaneChrome();
}

function showProofDag(rel, keyArr, respJsonStr, elapsedMs) {
  const d = dict();
  const res = JSON.parse(respJsonStr);
  if (!res.ok) {
    state.lastDag = null;
    state.lastDagMeta = { kind: 'error', rel, keyArr, code: res.code, message: res.message };
    renderDagHeaderText();
    state.dagViewer.clear(res.diagnostic || res.message);
    $('dag-json-pre').textContent = JSON.stringify(res, null, 2);
    syncDagPaneChrome();
    return;
  }
  if (!res.found || !res.dag) {
    state.lastDag = null;
    state.lastDagMeta = { kind: 'not_found', rel, keyArr };
    renderDagHeaderText();
    state.dagViewer.clear(d.dagEmptyAbsent);
    $('dag-json-pre').textContent = JSON.stringify(res, null, 2);
    syncDagPaneChrome();
    return;
  }
  state.lastDag = res.dag;
  const nodeCount = Object.keys(res.dag.nodes || {}).length;
  const present = new Set();
  for (const n of Object.values(res.dag.nodes || {})) {
    if (n && n.type) present.add(n.type);
  }
  state.lastDagMeta = { kind: 'ok', rel, keyArr, nodeCount, elapsedMs };
  renderDagHeaderText();
  $('dag-json-pre').textContent = JSON.stringify(res.dag, null, 2);
  // Show DAG chrome (controls, legend, inspector) BEFORE render() so focusRoot()
  // measures the real post-layout SVG stage height instead of the empty full-height stage.
  const pane = $('dag-pane');
  if (pane) pane.classList.remove('is-empty');
  document.querySelectorAll('#dag-legend .legend-chip').forEach((chip) => {
    const type = chip.getAttribute('data-legend-type');
    chip.classList.toggle('hidden', !present.has(type));
  });
  state.dagViewer.render(res.dag);
  syncDagPaneChrome();
}

function setDagJsonMode(showJson) {
  state.dagJsonMode = showJson;
  $('dag-svg-container').classList.toggle('hidden', showJson);
  $('dag-json-wrap').classList.toggle('visible', showJson);
  renderDagHeaderText();
  if (!showJson && state.lastDag) {
    state.dagViewer.focusRoot();
  }
}

// ============================================================
// AUDIT MODE
// ============================================================
function setActiveAuditTab(tab) {
  state.auditTab = tab;
  $('audit-tabs')
    .querySelectorAll('.tab-btn')
    .forEach((b) => b.classList.toggle('active', b.getAttribute('data-tab') === tab));
}

function clearAuditDisplay() {
  const t = dict();
  state.auditData = null;
  state.auditBaseline = null;
  state.auditSelectedKey = null;
  state.lastWhatIfAction = null;
  $('kpi-prod').textContent = '—';
  $('kpi-prod-sub').textContent = t.kpiProdSubInit;
  $('kpi-vuln').textContent = '—';
  $('kpi-vuln').className = 'metric-val';
  $('kpi-vuln-sub').textContent = t.kpiVulnSubInit;
  $('kpi-lic').textContent = '—';
  $('kpi-lic').className = 'metric-val';
  $('kpi-lic-sub').textContent = t.kpiLicSubInit;
  $('kpi-time').textContent = '—';
  $('kpi-time-sub').textContent = t.kpiTimeSubInit;
  $('cnt-vuln').textContent = '0';
  $('cnt-lic').textContent = '0';
  $('cnt-hops').textContent = '0';
  $('cnt-translic').textContent = '0';
  $('audit-thead').replaceChildren();
  $('audit-tbody').replaceChildren();
  $('edge-list').replaceChildren();
  $('vex-list').replaceChildren();
  $('edge-count-pill').textContent = t.edgeCount(0, false);
  $('whatif-banner').classList.remove('visible');
  renderLoadedSourceLabel();
}

async function ensureAuditSessionLive() {
  if (
    state.auditRawDoc &&
    (state.auditWorkerGen !== state.rt.generation || state.auditBackend !== state.rt.backend)
  ) {
    const { result: reloadRaw } = await state.rt.call('audit_load', [state.auditRawDoc, '[]']);
    let latest = JSON.parse(reloadRaw);
    if (!latest.ok) {
      throw new Error(latest.diagnostic || latest.message || 'Failed to restore audit session');
    }
    for (const op of state.auditOps) {
      const { result: opRaw } = await state.rt.call(op.method, op.args);
      const opRes = JSON.parse(opRaw);
      if (opRes.ok) latest = opRes;
    }
    state.auditData = latest;
    state.auditWorkerGen = state.rt.generation;
    state.auditBackend = state.rt.backend;
  }
}

async function loadAuditDocument(jsonStr, sourceKind = 'custom', customName = '') {
  const reqSeq = ++state.auditSeq;
  state.auditInitialized = true;
  state.auditRawDoc = jsonStr;
  state.auditSourceKind = sourceKind;
  state.auditCustomName = customName;
  state.auditOps = [];
  syncActiveSampleButtons(sourceKind);
  state.lastWhatIfAction = null;
  state.auditSelectedKey = null;
  state.lastAuditErrCode = null;
  state.auditSearch = '';
  state.edgeFilter = '';
  if ($('audit-search')) $('audit-search').value = '';
  if ($('edge-filter')) $('edge-filter').value = '';
  clearAuditError();
  $('whatif-banner').classList.remove('visible');

  let raw;
  let elapsed = 0;
  try {
    const res = await state.rt.call('audit_load', [jsonStr, '[]']);
    raw = res.result;
    elapsed = res.elapsedMs;
  } catch (err) {
    if (reqSeq !== state.auditSeq) return;
    const code = err?.code || 'E_WORKER';
    clearAuditDisplay();
    state.auditBackend = null;
    state.lastAuditErrCode = code;
    renderScenarioCard();
    showAuditError(err?.diagnostic || err?.message || String(err));
    if (state.mode === 'audit') {
      updateTopStats(null, elapsed);
      clearProofDag(dict().dagEmptyDiagError(code), { kind: 'diag_error', code });
    }
    return;
  }
  if (reqSeq !== state.auditSeq) return;

  const data = JSON.parse(raw);
  state.auditElapsedMs = elapsed;

  if (!data.ok) {
    const code = data.code || 'AUDIT';
    clearAuditDisplay();
    state.auditBackend = null;
    state.lastAuditErrCode = code;
    renderScenarioCard();
    showAuditError(data.diagnostic || data.message);
    if (state.mode === 'audit') {
      updateTopStats(null, elapsed);
      clearProofDag(dict().dagEmptyDiagError(code), { kind: 'diag_error', code });
    }
    return;
  }

  state.auditData = data;
  state.auditBackend = state.rt.backend;
  state.auditWorkerGen = state.rt.generation;
  state.auditBaseline = {
    prod: data.prod_dist.length,
    vuln: data.vuln_impacts.length,
    lic: data.license_conflicts.length,
    copyleft: data.copyleft_risks.length,
  };

  // Pick first non-empty tab so row 0 is immediately highlighted and explained
  if (data.vuln_impacts.length > 0) {
    setActiveAuditTab('vuln');
  } else if (data.license_conflicts.length + data.copyleft_risks.length > 0) {
    setActiveAuditTab('lic');
  } else if (data.prod_dist.length > 0) {
    setActiveAuditTab('hops');
  } else {
    setActiveAuditTab('translic');
  }

  renderScenarioCard();
  renderLoadedSourceLabel();
  renderAuditAll(elapsed, null, { autoExplain: true });
}

function renderAuditAll(elapsedMs, whatIfAction, { autoExplain = false } = {}) {
  const d = state.auditData;
  if (!d) return;
  const t = dict();
  state.auditElapsedMs = elapsedMs;
  state.lastWhatIfAction = whatIfAction;
  if (state.mode === 'audit') {
    updateTopStats(d.stats, elapsedMs);
  }

  const totalPkgs = d.all_pkgs.length;
  const devFiltered = Math.max(0, totalPkgs - d.prod_dist.length);
  $('kpi-prod').textContent = d.prod_dist.length;
  $('kpi-prod-sub').textContent = t.kpiProdSub(totalPkgs, devFiltered);

  $('kpi-vuln').textContent = d.vuln_impacts.length;
  $('kpi-vuln').className = `metric-val ${d.vuln_impacts.length > 0 ? 'danger' : 'good'}`;
  const activeCveIds = new Set(d.vuln_impacts.map((r) => r.cve)).size;
  $('kpi-vuln-sub').textContent = t.kpiVulnSub(activeCveIds);

  $('kpi-lic').textContent = d.license_conflicts.length;
  $('kpi-lic').className = `metric-val ${d.license_conflicts.length > 0 ? 'warn' : 'good'}`;
  $('kpi-lic-sub').textContent = t.kpiLicSub(d.copyleft_risks.length);

  const timeStr = fmtMs(elapsedMs);
  const timeMatch = timeStr.match(/^([0-9.]+)\s*(.+)$/);
  const kpiTimeEl = $('kpi-time');
  if (timeMatch) {
    kpiTimeEl.replaceChildren(
      document.createTextNode(timeMatch[1]),
      makeEl('span', 'metric-unit', timeMatch[2]),
    );
  } else {
    kpiTimeEl.textContent = timeStr;
  }
  $('kpi-time-sub').textContent = t.kpiTimeSub(d.stats.strata_evaluated, d.stats.iterations);

  $('cnt-vuln').textContent = d.vuln_impacts.length;
  $('cnt-lic').textContent = d.license_conflicts.length + d.copyleft_risks.length;
  $('cnt-hops').textContent = d.prod_dist.length;
  $('cnt-translic').textContent = d.trans_lic.length;

  if (whatIfAction && state.auditBaseline) {
    const dv = d.vuln_impacts.length - state.auditBaseline.vuln;
    const dl = d.license_conflicts.length - state.auditBaseline.lic;
    const dp = d.prod_dist.length - state.auditBaseline.prod;
    const sign = (n) => (n > 0 ? `+${n}` : `${n}`);
    $('whatif-banner-text').textContent = t.whatifBanner(
      whatIfAction,
      fmtMs(elapsedMs),
      d.stats.strata_evaluated,
      state.auditBaseline.vuln,
      d.vuln_impacts.length,
      sign(dv),
      state.auditBaseline.lic,
      d.license_conflicts.length,
      sign(dl),
      state.auditBaseline.prod,
      d.prod_dist.length,
      sign(dp),
    );
    $('whatif-banner').classList.add('visible');
  }

  renderAuditTable({ autoExplainFirst: autoExplain });
  renderWhatIfEdges();
  renderWhatIfVex();
}

async function explainAuditRow(rel, keyArr) {
  const dagSeq = ++state.dagSeq;
  try {
    await ensureAuditSessionLive();
    const { result: resp, elapsedMs } = await state.rt.call('audit_explain', [rel, JSON.stringify(keyArr)]);
    if (dagSeq !== state.dagSeq) return;
    showProofDag(rel, keyArr, resp, elapsedMs);
  } catch (err) {
    if (dagSeq !== state.dagSeq) return;
    const errPayload = JSON.stringify({
      ok: false,
      code: err?.code || 'E_WORKER',
      message: err?.message || String(err),
      diagnostic: err?.diagnostic || err?.message || String(err),
    });
    showProofDag(rel, keyArr, errPayload, 0);
  }
}

function buildTableHead(cols) {
  const tr = document.createElement('tr');
  for (const label of cols) {
    const th = document.createElement('th');
    th.textContent = label;
    tr.appendChild(th);
  }
  return tr;
}

function buildEmptyRow(colSpan, text) {
  const tr = document.createElement('tr');
  const td = document.createElement('td');
  td.colSpan = colSpan;
  td.className = 'empty-cell';
  td.textContent = text;
  tr.appendChild(td);
  return tr;
}

function renderAuditTable({ autoExplainFirst = false, syncSelection = false } = {}) {
  const d = state.auditData;
  if (!d) return;
  const t = dict();
  const q = state.auditSearch.trim().toLowerCase();
  const thead = $('audit-thead');
  const tbody = $('audit-tbody');

  const matchQ = (vals) => !q || vals.some((v) => String(v).toLowerCase().includes(q));
  const rowEntries = [];
  let emptyColSpan = 4;
  let emptyCellText = t.emptyRows;

  $('audit-table').classList.toggle('audit-vuln-table', state.auditTab === 'vuln');

  if (state.auditTab === 'vuln') {
    emptyColSpan = 4;
    emptyCellText = q ? t.emptyRows : t.emptyVuln;
    thead.replaceChildren(buildTableHead([t.colImpactedPkg, t.colVulnOrigin, t.colCve, t.colSeverity]));
    const rows = [...d.vuln_impacts]
      .sort((a, b) => (a.pkg === d.root ? -1 : b.pkg === d.root ? 1 : a.pkg.localeCompare(b.pkg)))
      .filter((r) => matchQ([r.pkg, r.origin_pkg, r.cve, r.sev]));
    for (const r of rows) {
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      const tdPkg = document.createElement('td');
      const pkgLine = document.createElement('div');
      pkgLine.appendChild(document.createTextNode(r.pkg));
      if (r.pkg === d.root) {
        pkgLine.appendChild(makeEl('span', 'badge neutral root-inline', t.badgeRoot));
      }
      tdPkg.appendChild(pkgLine);
      if (r.origin_pkg !== r.pkg) {
        tdPkg.appendChild(makeEl('div', 'mobile-origin-sub', `← ${r.origin_pkg}`));
      }
      const tdOrig = makeEl('td', '', r.origin_pkg);
      const tdCve = document.createElement('td');
      tdCve.appendChild(makeEl('strong', '', r.cve));
      const tdSev = document.createElement('td');
      tdSev.appendChild(makeEl('span', `badge ${r.sev}`, r.sev));
      tr.append(tdPkg, tdOrig, tdCve, tdSev);
      const key = [r.pkg, r.origin_pkg, r.cve, r.sev];
      rowEntries.push({ tr, rel: 'VulnImpact', key, sig: JSON.stringify(['VulnImpact', ...key]) });
    }
  } else if (state.auditTab === 'lic') {
    emptyColSpan = 4;
    emptyCellText = q ? t.emptyRows : t.emptyLic;
    thead.replaceChildren(buildTableHead([t.colKind, t.colPackage, t.colDetail, t.colCopyleftLic]));
    const combined = [
      ...d.license_conflicts.map((c) => ({
        kind: 'LicenseConflict',
        pkg: c.root,
        detail: t.detailPermissiveRoot(c.root_lic),
        lic: c.bad_lic,
        key: [c.root, c.root_lic, c.bad_lic],
      })),
      ...d.copyleft_risks.map((c) => ({
        kind: 'CopyleftRisk',
        pkg: c.pkg,
        detail: t.detailTransitiveCopyleft,
        lic: c.lic,
        key: [c.pkg, c.lic],
      })),
    ].filter((r) => matchQ([r.kind, r.pkg, r.detail, r.lic]));
    for (const r of combined) {
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      const tdKind = document.createElement('td');
      tdKind.appendChild(makeEl('span', `badge ${r.kind === 'LicenseConflict' ? 'critical' : 'copyleft'}`, r.kind));
      const tdPkg = makeEl('td', '', r.pkg);
      const tdDetail = makeEl('td', '', r.detail);
      const tdLic = document.createElement('td');
      tdLic.appendChild(makeEl('span', 'badge copyleft', r.lic));
      tr.append(tdKind, tdPkg, tdDetail, tdLic);
      rowEntries.push({ tr, rel: r.kind, key: r.key, sig: JSON.stringify([r.kind, ...r.key]) });
    }
  } else if (state.auditTab === 'hops') {
    emptyColSpan = 2;
    emptyCellText = t.emptyRows;
    thead.replaceChildren(buildTableHead([t.colProdPkg, t.colShortestHops]));
    const rows = [...d.prod_dist]
      .sort((a, b) => Number(a.hops) - Number(b.hops) || a.pkg.localeCompare(b.pkg))
      .filter((r) => matchQ([r.pkg, r.hops]));
    for (const r of rows) {
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      const tdPkg = document.createElement('td');
      tdPkg.appendChild(document.createTextNode(r.pkg));
      if (r.pkg === d.root) {
        tdPkg.appendChild(makeEl('span', 'badge neutral root-inline', t.badgeRoot));
      }
      const tdHops = document.createElement('td');
      tdHops.appendChild(makeEl('span', `badge ${Number(r.hops) <= 1 ? 'safe' : 'neutral'}`, t.hopsUnit(r.hops)));
      tr.append(tdPkg, tdHops);
      const key = [r.pkg];
      rowEntries.push({ tr, rel: 'ProdDist', key, sig: JSON.stringify(['ProdDist', ...key]) });
    }
  } else if (state.auditTab === 'translic') {
    emptyColSpan = 2;
    emptyCellText = t.emptyRows;
    thead.replaceChildren(buildTableHead([t.colProdPkg, t.colTransLicSet]));
    const rows = [...d.trans_lic]
      .sort((a, b) => (a.pkg === d.root ? -1 : b.pkg === d.root ? 1 : a.pkg.localeCompare(b.pkg)))
      .filter((r) => matchQ([r.pkg, formatProofValue(r.lics)]));
    for (const r of rows) {
      const items = r.lics?.$set || (Array.isArray(r.lics) ? r.lics : []);
      const tr = document.createElement('tr');
      tr.className = 'clickable-row';
      const tdPkg = makeEl('td', '', r.pkg);
      const tdLics = document.createElement('td');
      if (items.length === 0) {
        tdLics.textContent = '—';
      } else {
        for (const l of items) {
          const isBad = /GPL|AGPL|SSPL/i.test(String(l));
          const badge = makeEl('span', `badge ${isBad ? 'copyleft' : 'neutral'}`, l);
          badge.style.marginRight = '4px';
          tdLics.appendChild(badge);
        }
      }
      tr.append(tdPkg, tdLics);
      const key = [r.pkg];
      rowEntries.push({ tr, rel: 'TransLic', key, sig: JSON.stringify(['TransLic', ...key]) });
    }
  }

  if (rowEntries.length === 0) {
    state.auditSelectedKey = null;
    tbody.replaceChildren(buildEmptyRow(emptyColSpan, emptyCellText));
    if (state.mode === 'audit') {
      clearProofDag(t.dagEmptyNoRows, { kind: 'empty_rows' });
    }
    return;
  }

  const frag = document.createDocumentFragment();
  let selectedEntry = rowEntries.find((e) => e.sig === state.auditSelectedKey) || null;
  let selectionChanged = false;
  if (!selectedEntry && (autoExplainFirst || syncSelection)) {
    selectedEntry = rowEntries[0];
    state.auditSelectedKey = selectedEntry.sig;
    selectionChanged = true;
  }

  for (const entry of rowEntries) {
    if (selectedEntry && entry.sig === selectedEntry.sig) {
      entry.tr.classList.add('is-selected', 'selected-row');
    }
    entry.tr.addEventListener('click', () => {
      state.auditSelectedKey = entry.sig;
      tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('is-selected', 'selected-row'));
      entry.tr.classList.add('is-selected', 'selected-row');
      explainAuditRow(entry.rel, entry.key);
    });
    frag.appendChild(entry.tr);
  }
  tbody.replaceChildren(frag);

  if (selectedEntry && (autoExplainFirst || (syncSelection && selectionChanged))) {
    explainAuditRow(selectedEntry.rel, selectedEntry.key);
  }
}

function renderWhatIfEdges() {
  const d = state.auditData;
  if (!d) return;
  const t = dict();
  const q = state.edgeFilter.trim().toLowerCase();

  const cveCounts = new Map();
  const hotPkgs = new Set();
  for (const v of d.vuln_impacts) {
    hotPkgs.add(v.pkg);
    hotPkgs.add(v.origin_pkg);
    cveCounts.set(v.origin_pkg, (cveCounts.get(v.origin_pkg) || 0) + 1);
    if (v.pkg !== v.origin_pkg) {
      cveCounts.set(v.pkg, (cveCounts.get(v.pkg) || 0) + 1);
    }
  }
  const licPkgs = new Set();
  for (const c of d.copyleft_risks) {
    hotPkgs.add(c.pkg);
    licPkgs.add(c.pkg);
  }

  const edges = [...d.edges]
    .filter((e) => !q || e.src.toLowerCase().includes(q) || e.dst.toLowerCase().includes(q))
    .sort((a, b) => {
      const score = (e) => (e.removed ? 3 : 0) + (hotPkgs.has(e.dst) ? 2 : 0) + (hotPkgs.has(e.src) ? 1 : 0);
      return score(b) - score(a) || a.src.localeCompare(b.src);
    });

  $('edge-count-pill').textContent = t.edgeCount(edges.length, edges.length > 80);
  const list = $('edge-list');
  const frag = document.createDocumentFragment();

  const slice = edges.slice(0, 80);
  for (const e of slice) {
    const isHot = hotPkgs.has(e.dst);
    const row = makeEl('div', `whatif-item${e.removed ? ' removed' : ''}${isHot && !e.removed ? ' hot' : ''}`);
    const mainSpan = makeEl('div', 'edge-main');
    const labelSpan = makeEl('span', 'edge-label');
    labelSpan.appendChild(document.createTextNode(e.src));
    labelSpan.appendChild(makeEl('span', 'edge-arrow', '→'));
    labelSpan.appendChild(document.createTextNode(e.dst));
    mainSpan.appendChild(labelSpan);

    if (!e.removed) {
      const cveN = cveCounts.get(e.dst) || 0;
      if (cveN > 0) {
        mainSpan.appendChild(makeEl('span', 'badge critical', t.edgeImpactCve(cveN)));
      }
      if (licPkgs.has(e.dst)) {
        mainSpan.appendChild(makeEl('span', 'badge copyleft', t.edgeImpactLic));
      }
    }

    const btn = makeEl(
      'button',
      `ghost-btn sm ${e.removed ? 'restore-hover' : 'danger-hover'}`,
      e.removed ? t.btnRestoreEdge : t.btnBreakEdge,
    );
    btn.type = 'button';
    btn.setAttribute('data-edge-toggle', '');
    btn.addEventListener('click', async () => {
      const reqSeq = ++state.auditSeq;
      try {
        await ensureAuditSessionLive();
        const { result: raw, elapsedMs: elapsed } = await state.rt.call('audit_toggle_edge', [
          e.src,
          e.dst,
          !e.removed,
        ]);
        if (reqSeq !== state.auditSeq) return;
        const next = JSON.parse(raw);
        if (next.ok) {
          clearAuditError();
          state.auditOps.push({ method: 'audit_toggle_edge', args: [e.src, e.dst, !e.removed] });
          state.auditData = next;
          state.auditBackend = state.rt.backend;
          state.auditWorkerGen = state.rt.generation;
          renderAuditAll(elapsed, `${!e.removed ? 'retract' : 'add_fact'} ${e.src}→${e.dst}`, { autoExplain: true });
        } else {
          showAuditError(next.diagnostic || next.message);
        }
      } catch (err) {
        if (reqSeq !== state.auditSeq) return;
        showAuditError(err?.diagnostic || err?.message || String(err));
      }
    });

    row.append(mainSpan, btn);
    frag.appendChild(row);
  }
  list.replaceChildren(frag);
}

function renderWhatIfVex() {
  const d = state.auditData;
  if (!d) return;
  const t = dict();
  const list = $('vex-list');
  if (d.cves.length === 0) {
    list.replaceChildren(makeEl('div', 'inspector-empty', t.noCvesYet));
    return;
  }

  const frag = document.createDocumentFragment();
  for (const c of d.cves) {
    const row = makeEl('div', `whatif-item${c.exempt ? ' removed' : ''}`);
    const label = document.createElement('label');
    label.style.display = 'flex';
    label.style.alignItems = 'center';
    label.style.gap = '8px';
    label.style.cursor = 'pointer';
    label.style.flex = '1';

    const cb = document.createElement('input');
    cb.type = 'checkbox';
    cb.checked = Boolean(c.exempt);
    cb.setAttribute('data-vex-toggle', '');
    cb.addEventListener('change', async (ev) => {
      const exempt = ev.target.checked;
      const reqSeq = ++state.auditSeq;
      try {
        await ensureAuditSessionLive();
        const { result: raw, elapsedMs: elapsed } = await state.rt.call('audit_toggle_vex', [c.pkg, c.cve, exempt]);
        if (reqSeq !== state.auditSeq) return;
        const next = JSON.parse(raw);
        if (next.ok) {
          clearAuditError();
          state.auditOps.push({ method: 'audit_toggle_vex', args: [c.pkg, c.cve, exempt] });
          state.auditData = next;
          state.auditBackend = state.rt.backend;
          state.auditWorkerGen = state.rt.generation;
          renderAuditAll(elapsed, `${exempt ? 'VEX exempt' : 'un-exempt'} ${c.cve}`, { autoExplain: true });
        } else {
          ev.target.checked = !exempt;
          showAuditError(next.diagnostic || next.message);
        }
      } catch (err) {
        if (reqSeq !== state.auditSeq) return;
        ev.target.checked = !exempt;
        showAuditError(err?.diagnostic || err?.message || String(err));
      }
    });

    const onSpan = document.createElement('span');
    onSpan.appendChild(document.createTextNode(`${t.vexOnPkg} `));
    onSpan.appendChild(makeCode(c.pkg));

    const sumSpan = makeEl('span', '', c.summary);
    sumSpan.style.color = 'var(--text-muted)';
    sumSpan.style.fontSize = '11px';

    label.append(cb, makeEl('span', `badge ${c.sev}`, c.sev), makeEl('strong', '', c.cve), onSpan, sumSpan);
    const statusBadge = makeEl('span', `badge ${c.exempt ? 'safe' : 'neutral'}`, c.exempt ? t.badgeVexExempt : t.badgeActive);
    row.append(label, statusBadge);
    frag.appendChild(row);
  }
  list.replaceChildren(frag);
}

// ============================================================
// PLAYGROUND MODE
// ============================================================
function loadPlaygroundPreset(key, autoRun = true) {
  const preset = PLAYGROUND_PRESETS[key];
  if (!preset) return;
  state.pgInitialized = true;
  state.pgPreset = key;
  state.pgScenario = key;
  document.querySelectorAll('[data-preset]').forEach((b) => {
    b.classList.toggle('active-preset', b.getAttribute('data-preset') === key);
  });
  if (state.editor) {
    state.editor.setValue(preset.dsl);
  } else {
    $('dsl-editor').value = preset.dsl;
  }
  $('pg-query-diag').classList.remove('visible');
  state.lastQueryNeedRun = false;
  renderScenarioCard();
  if (autoRun) runPlayground(preset.defaultRel);
}

function collectRuleHeadNames(src) {
  const heads = new Set();
  const re = /^\s*([A-Z][A-Za-z0-9_]*)\s*\([^;\n]*\)\s*:-/gm;
  let m;
  while ((m = re.exec(String(src || ''))) !== null) {
    heads.add(m[1]);
  }
  return heads;
}

function syncQueryBarEnabled() {
  const enabled = Boolean(state.pgData);
  const inp = $('pg-rel-input');
  const btn = $('btn-pg-query-rel');
  if (inp) inp.disabled = !enabled;
  if (btn) btn.disabled = !enabled;
}

function showPlaygroundErrorState(code, diagText, prov, elapsed) {
  state.lastDiagCode = code;
  state.lastDiagLine = parseDiagnosticLine(diagText);
  state.pgData = null;
  state.pgBackend = null;
  state.pgActiveRel = null;
  state.pgSelectedRowIdx = -1;
  state.pgProvEnabled = prov;
  syncQueryBarEnabled();
  if (state.editor) state.editor.setErrorLine(state.lastDiagLine);
  $('pg-diag-box').classList.add('visible');
  $('pg-diag-title').textContent = dict().pgDiagTitle(code);
  $('pg-diag-pre').textContent = diagText;
  syncDiagJumpButton();
  renderPlaygroundTabs();
  renderPlaygroundTable({ autoExplainFirst: false });
  if (state.mode === 'playground') {
    clearProofDag(
      dict().dagEmptyDiagError(code),
      { kind: 'diag_error', code },
      makeDiagJumpAction(),
    );
    updateTopStats(null, elapsed);
  }
}

async function ensurePlaygroundSessionLive() {
  if (
    state.lastPgRun &&
    (state.pgWorkerGen !== state.rt.generation || state.pgBackend !== state.rt.backend)
  ) {
    const { src, prov, narrowIters, thresholdsCsv } = state.lastPgRun;
    const { result: raw } = await state.rt.call('playground_run_opts', [src, prov, narrowIters, thresholdsCsv]);
    const data = JSON.parse(raw);
    if (!data.ok) {
      throw new Error(data.diagnostic || data.message || 'Failed to restore playground session');
    }
    state.pgWorkerGen = state.rt.generation;
    state.pgBackend = state.rt.backend;
  }
}

async function runPlayground(preferredRel = null) {
  const reqSeq = ++state.pgSeq;
  state.pgInitialized = true;
  const src = $('dsl-editor').value;
  const prov = $('pg-prov-toggle').checked;
  const narrowIters = Number($('pg-narrow-iters')?.value ?? 4) || 0;
  const thresholdsCsv = $('pg-thresholds')?.value ?? '0,8,64,128';
  $('pg-diag-box').classList.remove('visible');
  $('pg-query-diag').classList.remove('visible');
  state.lastDiagCode = null;
  state.lastDiagLine = null;
  state.lastQueryNeedRun = false;
  if (state.editor) state.editor.setErrorLine(null);
  syncDiagJumpButton();

  let raw;
  let elapsed = 0;
  try {
    const res = await state.rt.call('playground_run_opts', [src, prov, narrowIters, thresholdsCsv]);
    raw = res.result;
    elapsed = res.elapsedMs;
  } catch (err) {
    if (reqSeq !== state.pgSeq) return;
    const code = err?.code || 'E_WORKER';
    const diagText = err?.diagnostic || err?.message || String(err);
    state.pgElapsedMs = elapsed;
    showPlaygroundErrorState(code, diagText, prov, elapsed);
    return;
  }
  if (reqSeq !== state.pgSeq) return;

  const data = JSON.parse(raw);
  state.pgElapsedMs = elapsed;

  if (!data.ok) {
    showPlaygroundErrorState(data.code || 'ERR', data.diagnostic || data.message, prov, elapsed);
    return;
  }

  state.pgData = data;
  state.lastPgRun = { src, prov, narrowIters, thresholdsCsv };
  state.pgBackend = state.rt.backend;
  state.pgWorkerGen = state.rt.generation;
  state.pgProvEnabled = prov;
  syncQueryBarEnabled();
  if (state.mode === 'playground') {
    updateTopStats(data.stats, elapsed);
  }

  const rels = data.relations || [];
  const active =
    preferredRel && rels.some((r) => r.name === preferredRel)
      ? preferredRel
      : rels.find((r) => r.is_lat)?.name || rels[rels.length - 1]?.name || null;
  state.pgActiveRel = active;
  state.pgSelectedRowIdx = 0;
  renderPlaygroundTabs();
  renderPlaygroundTable({ autoExplainFirst: prov });
  if (!prov && state.mode === 'playground') {
    clearProofDag(dict().dagEmptyAbsent, { kind: 'prov_disabled' });
  }
}

function renderPlaygroundTabs() {
  const wrap = $('pg-rel-tabs');
  const d = dict();
  const rels = state.pgData?.relations || [];
  if (rels.length === 0) {
    wrap.replaceChildren();
    return;
  }

  const headNames = collectRuleHeadNames($('dsl-editor').value);
  const presetDefault = PLAYGROUND_PRESETS[state.pgPreset]?.defaultRel || null;
  const outputRe = /^(Deny|Allow|Vuln|Sla|License|Copyleft|Blocked|Alert|Violation|LoopRange|Proven|Out)/;

  const outputs = [];
  const derived = [];
  const inputs = [];

  for (const r of rels) {
    const isConclusion =
      (state.pgScenario === state.pgPreset && r.name === presetDefault) ||
      (headNames.has(r.name) && outputRe.test(r.name));
    if (isConclusion) {
      outputs.push(r);
    } else if (headNames.has(r.name) || r.is_lat) {
      derived.push(r);
    } else {
      inputs.push(r);
    }
  }

  const groups = [
    { label: d.relGroupOutput, items: outputs },
    { label: d.relGroupDerived, items: derived },
    { label: d.relGroupInput, items: inputs },
  ].filter((g) => g.items.length > 0);

  const frag = document.createDocumentFragment();
  for (const g of groups) {
    const row = makeEl('div', 'rel-group-row');
    row.appendChild(makeEl('span', 'rel-group-label', g.label));
    const itemsWrap = makeEl('div', 'rel-group-items');
    for (const r of g.items) {
      const classes = ['rel-pill-btn'];
      if (r.name === state.pgActiveRel) classes.push('active');
      if (r.rows.length === 0) classes.push('is-empty-rel');
      const btn = makeEl('button', classes.join(' '));
      btn.type = 'button';
      btn.appendChild(document.createTextNode(r.name));
      btn.appendChild(makeEl('span', 'tab-count', r.rows.length));
      btn.addEventListener('click', () => {
        state.pgActiveRel = r.name;
        state.pgSelectedRowIdx = 0;
        renderPlaygroundTabs();
        renderPlaygroundTable({ autoExplainFirst: state.pgProvEnabled });
        if (!state.pgProvEnabled && state.mode === 'playground') {
          clearProofDag(dict().dagEmptyAbsent, { kind: 'prov_disabled' });
        }
      });
      itemsWrap.appendChild(btn);
    }
    row.appendChild(itemsWrap);
    frag.appendChild(row);
  }
  wrap.replaceChildren(frag);
}

async function explainPlaygroundRow(relObj, row) {
  const dagSeq = ++state.dagSeq;
  const keyArr = [];
  for (let i = 0; i < relObj.key_arity; i++) {
    keyArr.push(row[relObj.cols[i]]);
  }
  try {
    await ensurePlaygroundSessionLive();
    const { result: resp, elapsedMs } = await state.rt.call('playground_explain', [
      relObj.name,
      JSON.stringify(keyArr),
    ]);
    if (dagSeq !== state.dagSeq) return;
    showProofDag(relObj.name, keyArr, resp, elapsedMs);
  } catch (err) {
    if (dagSeq !== state.dagSeq) return;
    const errPayload = JSON.stringify({
      ok: false,
      code: err?.code || 'E_WORKER',
      message: err?.message || String(err),
      diagnostic: err?.diagnostic || err?.message || String(err),
    });
    showProofDag(relObj.name, keyArr, errPayload, 0);
  }
}

function renderPlaygroundTable({ autoExplainFirst = false } = {}) {
  const t = dict();
  const relObj = (state.pgData?.relations || []).find((r) => r.name === state.pgActiveRel);
  const thead = $('pg-thead');
  const tbody = $('pg-tbody');
  if (!relObj) {
    thead.replaceChildren();
    tbody.replaceChildren();
    if (autoExplainFirst && state.mode === 'playground') {
      clearProofDag(t.dagEmptyNoRows, { kind: 'empty_rows' });
    }
    return;
  }

  const headers = relObj.cols.map(
    (c, idx) => `${c}${relObj.is_lat && idx === relObj.cols.length - 1 ? t.colLatticeSuffix : ''}`,
  );
  thead.replaceChildren(buildTableHead(headers));

  if (relObj.rows.length === 0) {
    state.pgSelectedRowIdx = -1;
    tbody.replaceChildren(buildEmptyRow(Math.max(1, relObj.cols.length), t.zeroRows));
    if (state.mode === 'playground') {
      clearProofDag(t.dagEmptyNoRows, { kind: 'empty_rows' });
    }
    return;
  }

  const selectedIdx =
    state.pgSelectedRowIdx >= 0 && state.pgSelectedRowIdx < relObj.rows.length ? state.pgSelectedRowIdx : 0;
  state.pgSelectedRowIdx = selectedIdx;

  const frag = document.createDocumentFragment();
  relObj.rows.forEach((row, idx) => {
    const tr = document.createElement('tr');
    tr.className = idx === selectedIdx ? 'clickable-row is-selected selected-row' : 'clickable-row';
    for (const c of relObj.cols) {
      tr.appendChild(makeEl('td', '', formatProofValue(row[c])));
    }
    tr.addEventListener('click', () => {
      state.pgSelectedRowIdx = idx;
      tbody.querySelectorAll('tr').forEach((x) => x.classList.remove('is-selected', 'selected-row'));
      tr.classList.add('is-selected', 'selected-row');
      explainPlaygroundRow(relObj, row);
    });
    frag.appendChild(tr);
  });
  tbody.replaceChildren(frag);

  if (autoExplainFirst && relObj.rows[selectedIdx]) {
    explainPlaygroundRow(relObj, relObj.rows[selectedIdx]);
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
  const lang = resolveInitialLang(window.location.search);
  return { backend, preset, mode, lang };
}

async function initBackend(preferred = 'auto') {
  if (!state.rt) {
    const initialTimeout = Number($('pg-timeout-ms')?.value ?? 10000);
    state.rt = createWorkerRuntime({
      preferred,
      timeoutMs: Number.isFinite(initialTimeout) ? initialTimeout : 10000,
      onBusyChange: syncWorkerBusyUi,
    });
  }
  await state.rt.init(preferred);
  $('engine-version').textContent = `v${state.rt.version}`;
  renderBackendBadge();
}

function hydrateSharedPayload(shared) {
  state.pgInitialized = true;
  const matchedPreset = shared.preset && Object.hasOwn(PLAYGROUND_PRESETS, shared.preset) ? shared.preset : null;
  if (matchedPreset) {
    state.pgPreset = matchedPreset;
  }
  state.pgScenario = matchedPreset || 'shared';
  document.querySelectorAll('[data-preset]').forEach((b) => {
    b.classList.toggle('active-preset', Boolean(matchedPreset && b.getAttribute('data-preset') === matchedPreset));
  });
  $('pg-prov-toggle').checked = shared.prov !== false;
  if ($('pg-narrow-iters')) $('pg-narrow-iters').value = String(shared.narrowIters ?? 4);
  if ($('pg-thresholds')) $('pg-thresholds').value = shared.thresholds ?? '0,8,64,128';
  if (state.editor) {
    state.editor.setValue(shared.dsl);
  } else {
    $('dsl-editor').value = shared.dsl;
  }
  state.mode = 'playground';
  $('mode-audit-btn').classList.remove('active');
  $('mode-playground-btn').classList.add('active');
  $('audit-view').classList.add('hidden');
  $('playground-view').classList.remove('hidden');
  renderMobileTabLabels();
  renderScenarioCard();
  if (state.editor) state.editor.updateMetrics();
  runPlayground(shared.activeRel || null);
}

async function main() {
  const boot = parseBootParams();
  state.lang = boot.lang;
  state.guideHidden = loadGuideHidden();
  state.editor = new DslCodeEditor(
    $('dsl-editor'),
    $('editor-gutter'),
    $('editor-highlight'),
    $('editor-error-band'),
  );
  state.dagViewer = new ProofDagViewer(
    $('dag-svg-container'),
    $('dag-inspector'),
    state.lang,
    syncCameraModeButtons,
  );
  if (typeof ResizeObserver !== 'undefined') {
    let roRaf = 0;
    const ro = new ResizeObserver(() => {
      if (roRaf) cancelAnimationFrame(roRaf);
      roRaf = requestAnimationFrame(() => state.dagViewer?.reframe());
    });
    ro.observe($('dag-svg-container'));
  }
  applyLanguage(state.lang, { persist: false });
  registerServiceWorker();

  await initBackend(boot.backend);

  // Language switcher (hot-switch without reload or losing editor / DAG state)
  $('lang-toggle').addEventListener('click', () => {
    const next = state.lang === 'zh' ? 'en' : 'zh';
    applyLanguage(next, { persist: true });
  });

  // Onboarding guide hide / restore controls
  $('btn-hide-guide').addEventListener('click', () => {
    state.guideHidden = true;
    persistGuideHidden(true);
    applyGuideVisibility();
  });
  $('btn-show-guide').addEventListener('click', () => {
    state.guideHidden = !state.guideHidden;
    persistGuideHidden(state.guideHidden);
    applyGuideVisibility();
  });

  // Mobile segmented pane switcher
  document.querySelectorAll('#mobile-pane-tabs .mobile-tab-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      setMobilePane(btn.getAttribute('data-mobile-pane'));
    });
  });

  // Backend switcher
  $('backend-toggle').addEventListener('click', async () => {
    const next = state.rt.backend === 'wasm-gc' ? 'js-esm' : 'wasm-gc';
    try {
      await initBackend(next);
      if (state.mode === 'audit' && state.auditRawDoc) {
        loadAuditDocument(state.auditRawDoc, state.auditSourceKind, state.auditCustomName);
      } else if (state.mode === 'playground') {
        runPlayground(state.pgActiveRel);
      }
    } catch {
      $('backend-toggle').textContent = dict().backendSwitchFailed(state.rt.backend);
    }
  });

  // Mode buttons
  $('mode-audit-btn').addEventListener('click', () => setMode('audit'));
  $('mode-playground-btn').addEventListener('click', () => setMode('playground'));

  // Sample loaders
  $('btn-sample-npm').addEventListener('click', () => {
    loadAuditDocument(JSON.stringify(SAMPLE_NPM_LOCKFILE), 'npm');
  });
  $('btn-sample-cdx').addEventListener('click', () => {
    loadAuditDocument(JSON.stringify(SAMPLE_CYCLONEDX_SBOM), 'cdx');
  });
  $('btn-sample-520').addEventListener('click', async () => {
    try {
      const resp = await fetch(SAMPLE_520_URL);
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const txt = await resp.text();
      loadAuditDocument(txt, '520');
    } catch (err) {
      showAuditError(dict().sample520Failed(err.message));
    }
  });
  $('btn-audit-export-sarif')?.addEventListener('click', () => {
    if (!state.auditData) {
      showAuditError(dict().auditNeedDocSarif);
      return;
    }
    const report = buildSarifReport({
      mode: 'audit',
      auditData: state.auditData,
      sourceName: getAuditSourceFilename(),
      engineVersion: state.rt?.version || '0.3.0',
    });
    triggerFileDownload(
      'latticelog-audit.sarif.json',
      `${JSON.stringify(report, null, 2)}\n`,
      'application/sarif+json;charset=utf-8',
    );
  });
  $('btn-open-audit-rules').addEventListener('click', async () => {
    state.pgInitialized = true;
    state.pgScenario = 'audit-rules';
    document.querySelectorAll('[data-preset]').forEach((b) => b.classList.remove('active-preset'));
    state.mode = 'playground';
    $('mode-audit-btn').classList.remove('active');
    $('mode-playground-btn').classList.add('active');
    $('audit-view').classList.add('hidden');
    $('playground-view').classList.remove('hidden');
    renderMobileTabLabels();
    renderScenarioCard();
    try {
      const { result: auditRules } = await state.rt.call('audit_rules_dsl', []);
      const rulesSrc =
        auditRules +
        '\n// Add facts below and click Run!\nRoot("app").\nPkg("app", "app", "1.0.0", false).\nPkgLic("app", "MIT").\n';
      state.editor.setValue(rulesSrc);
      state.editor.updateMetrics();
      runPlayground('ProdDist');
    } catch (err) {
      showPlaygroundErrorState(err?.code || 'E_WORKER', err?.diagnostic || err?.message || String(err), true, 0);
    }
  });

  // Full-workspace drag-and-drop overlay + toolbar file picker
  const ws = $('workspace');
  let dragDepth = 0;
  const hasFiles = (ev) => Array.from(ev.dataTransfer?.types || []).includes('Files');
  ws.addEventListener('dragenter', (e) => {
    if (!hasFiles(e)) return;
    e.preventDefault();
    dragDepth += 1;
    ws.classList.add('drag-active');
  });
  ws.addEventListener('dragover', (e) => {
    if (!hasFiles(e)) return;
    e.preventDefault();
    ws.classList.add('drag-active');
  });
  ws.addEventListener('dragleave', () => {
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) ws.classList.remove('drag-active');
  });
  ws.addEventListener('drop', async (e) => {
    if (!hasFiles(e)) return;
    e.preventDefault();
    dragDepth = 0;
    ws.classList.remove('drag-active');
    const file = e.dataTransfer?.files?.[0];
    if (!file) return;
    if (state.mode !== 'audit') {
      state.mode = 'audit';
      $('mode-audit-btn').classList.add('active');
      $('mode-playground-btn').classList.remove('active');
      $('audit-view').classList.remove('hidden');
      $('playground-view').classList.add('hidden');
      renderMobileTabLabels();
    }
    loadAuditDocument(await file.text(), 'custom', file.name);
  });
  const dz = $('dropzone');
  dz.addEventListener('dragover', (e) => {
    e.preventDefault();
    dz.classList.add('drag-over');
  });
  dz.addEventListener('dragleave', () => dz.classList.remove('drag-over'));
  dz.addEventListener('drop', async (e) => {
    e.preventDefault();
    e.stopPropagation();
    dragDepth = 0;
    ws.classList.remove('drag-active');
    dz.classList.remove('drag-over');
    const file = e.dataTransfer?.files?.[0];
    if (!file) return;
    loadAuditDocument(await file.text(), 'custom', file.name);
  });
  $('file-input').addEventListener('change', async (e) => {
    const file = e.target.files?.[0];
    if (!file) return;
    loadAuditDocument(await file.text(), 'custom', file.name);
    e.target.value = '';
  });

  // Audit tabs & search
  $('audit-tabs').querySelectorAll('.tab-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      setActiveAuditTab(btn.getAttribute('data-tab'));
      state.auditSelectedKey = null;
      renderAuditTable({ autoExplainFirst: true });
    });
  });
  $('audit-search').addEventListener('input', (e) => {
    state.auditSearch = e.target.value;
    renderAuditTable({ syncSelection: true });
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
    if (state.auditRawDoc) loadAuditDocument(state.auditRawDoc, state.auditSourceKind, state.auditCustomName);
  });
  $('custom-cve-form').addEventListener('submit', async (e) => {
    e.preventDefault();
    if (!state.auditData) {
      showAuditError(dict().auditNeedDoc);
      return;
    }
    const pkg = $('cve-pkg').value.trim();
    const cve = $('cve-id').value.trim();
    const sev = $('cve-sev').value;
    const sum = $('cve-sum').value.trim();
    if (!pkg || !cve) return;
    const reqSeq = ++state.auditSeq;
    try {
      await ensureAuditSessionLive();
      const { result: raw, elapsedMs: elapsed } = await state.rt.call('audit_add_cve', [pkg, cve, sev, sum]);
      if (reqSeq !== state.auditSeq) return;
      const next = JSON.parse(raw);
      if (next.ok) {
        clearAuditError();
        state.auditOps.push({ method: 'audit_add_cve', args: [pkg, cve, sev, sum] });
        state.auditData = next;
        state.auditBackend = state.rt.backend;
        state.auditWorkerGen = state.rt.generation;
        renderAuditAll(elapsed, `add_fact Cve(${pkg}, ${cve})`, { autoExplain: true });
        $('cve-pkg').value = '';
        $('cve-id').value = '';
      } else {
        showAuditError(next.diagnostic || next.message);
      }
    } catch (err) {
      if (reqSeq !== state.auditSeq) return;
      showAuditError(err?.diagnostic || err?.message || String(err));
    }
  });

  // Playground presets, timeout, cancel, share, TS export & execution
  document.querySelectorAll('[data-preset]').forEach((btn) => {
    btn.addEventListener('click', () => loadPlaygroundPreset(btn.getAttribute('data-preset'), true));
  });
  $('btn-inject-e006').addEventListener('click', () => {
    state.pgScenario = 'e006';
    document.querySelectorAll('[data-preset]').forEach((b) => b.classList.remove('active-preset'));
    renderScenarioCard();
    state.editor.setValue(E006_ERROR_SNIPPET);
    runPlayground();
  });
  $('pg-timeout-ms')?.addEventListener('change', (e) => {
    state.rt?.setTimeoutMs(Number(e.target.value));
  });
  $('btn-pg-cancel')?.addEventListener('click', async () => {
    await state.rt?.cancel();
  });
  $('btn-pg-share')?.addEventListener('click', async () => {
    const btn = $('btn-pg-share');
    try {
      const token = await encodeSharePayload({
        dsl: $('dsl-editor').value,
        prov: $('pg-prov-toggle').checked,
        narrowIters: Number($('pg-narrow-iters')?.value ?? 4) || 0,
        thresholds: $('pg-thresholds')?.value ?? '0,8,64,128',
        activeRel: state.pgActiveRel,
        preset: state.pgScenario === state.pgPreset ? state.pgPreset : null,
      });
      const shareUrl = buildShareUrl(window.location.href, token);
      try {
        window.history.replaceState(null, '', shareUrl);
      } catch {
        // Ignore history restrictions on opaque origins
      }
      await copyTextToClipboard(shareUrl);
      flashButtonFeedback(btn, dict().btnShareCopied, () => dict().btnShareLink, true);
    } catch {
      flashButtonFeedback(btn, dict().btnShareFailed, () => dict().btnShareLink, false);
    }
  });
  $('btn-pg-copy-ts')?.addEventListener('click', async () => {
    const btn = $('btn-pg-copy-ts');
    try {
      const snippet = generateCoreTsSnippet({
        dsl: $('dsl-editor').value,
        activeRel: state.pgActiveRel,
        prov: $('pg-prov-toggle').checked,
        narrowIters: Number($('pg-narrow-iters')?.value ?? 4) || 0,
        thresholds: $('pg-thresholds')?.value ?? '0,8,64,128',
      });
      await copyTextToClipboard(snippet);
      flashButtonFeedback(btn, dict().btnCopyTsCopied, () => dict().btnCopyTs, true);
    } catch {
      flashButtonFeedback(btn, dict().btnShareFailed, () => dict().btnCopyTs, false);
    }
  });
  $('btn-pg-export-sarif')?.addEventListener('click', () => {
    if (!state.pgData) return;
    const report = buildSarifReport({
      mode: 'playground',
      pgData: state.pgData,
      activeRel: state.pgActiveRel,
      sourceName: 'playground.dl',
      engineVersion: state.rt?.version || '0.3.0',
    });
    triggerFileDownload(
      'latticelog-playground.sarif.json',
      `${JSON.stringify(report, null, 2)}\n`,
      'application/sarif+json;charset=utf-8',
    );
  });
  $('btn-diag-jump').addEventListener('click', () => jumpToEditorLine(state.lastDiagLine));
  $('btn-pg-run').addEventListener('click', () => runPlayground(state.pgActiveRel));
  $('dsl-editor').addEventListener('keydown', (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
      e.preventDefault();
      runPlayground(state.pgActiveRel);
    }
  });
  $('btn-pg-query-rel').addEventListener('click', async () => {
    const rel = $('pg-rel-input').value.trim();
    if (!rel) return;
    const box = $('pg-query-diag');
    const pre = $('pg-query-diag-pre');
    box.classList.add('visible');
    if (!state.pgData) {
      state.lastQueryNeedRun = true;
      pre.textContent = dict().pgQueryNeedRun;
      return;
    }
    state.lastQueryNeedRun = false;
    try {
      await ensurePlaygroundSessionLive();
      const { result: raw } = await state.rt.call('playground_query_rel', [rel]);
      const res = JSON.parse(raw);
      if (!res.ok) {
        pre.textContent = res.diagnostic || res.message;
      } else {
        pre.textContent = `${dict().pgQueryOk(res.rel, res.rows.length)}\n${JSON.stringify(res.rows, null, 2)}`;
      }
    } catch (err) {
      pre.textContent = err?.diagnostic || err?.message || String(err);
    }
  });

  // DAG controls + standalone SVG download
  $('btn-dag-focus').addEventListener('click', () => state.dagViewer.focusRoot());
  $('btn-dag-zoom-in').addEventListener('click', () => state.dagViewer.zoomBy(1.2));
  $('btn-dag-zoom-out').addEventListener('click', () => state.dagViewer.zoomBy(0.83));
  $('btn-dag-fit').addEventListener('click', () => state.dagViewer.fitToView());
  $('btn-dag-export-svg')?.addEventListener('click', () => {
    if (!state.lastDag) return;
    const svgXml = buildStandaloneProofDagSvg(state.lastDag, {
      lang: state.lang,
      title: $('dag-target')?.textContent || 'latticelog Proof DAG',
    });
    triggerFileDownload('latticelog-proof-dag.svg', svgXml, 'image/svg+xml;charset=utf-8');
  });
  $('btn-dag-toggle-json').addEventListener('click', () => setDagJsonMode(!state.dagJsonMode));

  // React to `#code=` hash updates without reloading
  window.addEventListener('hashchange', async () => {
    const seq = ++state.hashSeq;
    const shared = await decodeShareHash(window.location.hash);
    if (seq !== state.hashSeq) return;
    if (shared) hydrateSharedPayload(shared);
  });

  // Race-free initial route: `#code=` hash takes precedence over URLSearchParams
  const initialShared = await decodeShareHash(window.location.hash);
  if (initialShared) {
    hydrateSharedPayload(initialShared);
  } else if (boot.preset) {
    state.pgPreset = boot.preset;
    state.pgScenario = boot.preset;
    setMode('playground');
  } else if (boot.mode === 'playground') {
    setMode('playground');
  } else {
    loadAuditDocument(JSON.stringify(SAMPLE_NPM_LOCKFILE), 'npm');
  }
}

main().catch((err) => {
  console.error('[latticelog-playground] boot failed:', err);
  $('engine-version').textContent = dict().bootErrorBadge;
  showBootError(err);
});
