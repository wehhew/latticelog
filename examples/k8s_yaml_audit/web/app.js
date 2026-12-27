// Interactive controller for the latticelog × moonmark Offline Kubernetes YAML RBAC Auditor.
// Strictly zero innerHTML: all DOM nodes are created via createElement + textContent.

import { ProofDagViewer } from './dag.js';
import {
  buildK8sSarifReport,
  buildStandaloneProofDagSvg,
  formatK8sSubject,
  riskSeverity,
} from './export.js';
import {
  DOCS_URL,
  I18N,
  NODE_TYPE_META,
  PLAYGROUND_URL,
  PRESETS,
  SCENARIO_CARDS,
  loadGuideHidden,
  persistGuideHidden,
  persistLang,
  resolveInitialLang,
} from './i18n.js';
import { loadRuntime } from './runtime.js';

const $ = (id) => document.getElementById(id);

const state = {
  lang: resolveInitialLang(window.location.search),
  guideHidden: loadGuideHidden(),
  mode: 'audit', // 'audit' | 'editor'
  mobilePane: 'primary', // 'primary' | 'dag' | 'secondary'
  rt: null,
  sourceKind: 'sample', // 'sample' | 'omitted' | 'custom'
  sourceName: PRESETS.sample.filename,
  rawYaml: PRESETS.sample.yaml,
  defaultNs: PRESETS.sample.defaultNs,
  auditData: null,
  lastElapsedMs: 0,
  lastWhatIfAction: null,
  lastWhatIfElapsedMs: 0,
  activeTab: 'bindings', // 'bindings' | 'subjects'
  selectedRowKey: null,
  dag: null,
  dagNodeCount: 0,
  dagElapsedMs: 0,
  dagTargetText: '',
  dagMetaText: '',
  dagJsonVisible: false,
  rulesDsl: '',
};

let dagViewer = null;

function dict() {
  return I18N[state.lang] || I18N.en;
}

function fmtMs(ms) {
  if (!Number.isFinite(ms)) return '—';
  if (ms < 1) return `${ms.toFixed(2)} ms`;
  if (ms < 100) return `${ms.toFixed(1)} ms`;
  return `${Math.round(ms)} ms`;
}

function sevBadgeClass(sev) {
  if (sev >= 95) return 'critical';
  if (sev >= 80) return 'high';
  return 'medium';
}

function triggerDownload(filename, content, mimeType) {
  const blob = new Blob([content], { type: mimeType });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function syncLangToggle() {
  const btn = $('lang-toggle');
  btn.replaceChildren();
  const zhSpan = document.createElement('span');
  zhSpan.textContent = '中文';
  if (state.lang === 'zh') zhSpan.className = 'lang-active';
  const sep = document.createElement('span');
  sep.className = 'lang-sep';
  sep.textContent = ' / ';
  const enSpan = document.createElement('span');
  enSpan.textContent = 'EN';
  if (state.lang === 'en') enSpan.className = 'lang-active';
  btn.append(zhSpan, sep, enSpan);
}

function updateScenarioCard() {
  const cards = SCENARIO_CARDS[state.lang] || SCENARIO_CARDS.en;
  const key = state.mode === 'editor' ? 'editor' : state.sourceKind;
  const card = cards[key] || cards.sample;
  $('scenario-badge').textContent = card.badge;
  $('scenario-title').textContent = card.title;
  $('scenario-what').textContent = card.what;
  $('scenario-try').textContent = card.tryNext;
}

function updateLegend() {
  const metaMap = NODE_TYPE_META[state.lang] || NODE_TYPE_META.en;
  const present = dagViewer?.presentTypes || new Set();
  for (const chip of $('dag-legend').querySelectorAll('.legend-chip')) {
    const t = chip.dataset.legendType;
    const m = metaMap[t];
    if (m) {
      chip.setAttribute('title', m.tip);
      const txt = chip.querySelector('.legend-text');
      if (txt) txt.textContent = m.legend;
    }
    if (present.size > 0) {
      chip.classList.toggle('hidden', !present.has(t));
    } else {
      chip.classList.remove('hidden');
    }
  }
}

function syncCameraButtons(mode) {
  $('btn-dag-focus').classList.toggle('is-active', mode === 'focus');
  $('btn-dag-fit').classList.toggle('is-active', mode === 'fit');
}

function setDagEmptyState(isEmpty) {
  $('dag-pane').classList.toggle('is-empty', Boolean(isEmpty));
}

function updateMobileTabLabels() {
  const d = dict();
  $('mobile-tab-primary').textContent = state.mode === 'audit' ? d.mobileTabResults : d.mobileTabYaml;
  $('mobile-tab-dag').textContent = d.mobileTabDag;
  $('mobile-tab-secondary').textContent = state.mode === 'audit' ? d.mobileTabWhatif : d.mobileTabRules;
}

function setMobilePane(pane) {
  state.mobilePane = pane;
  $('workspace').dataset.mobileActive = pane;
  for (const btn of $('mobile-pane-tabs').querySelectorAll('.mobile-tab-btn')) {
    btn.classList.toggle('active', btn.dataset.mobilePane === pane);
  }
  if (pane === 'dag' && dagViewer && state.dag) {
    requestAnimationFrame(() => dagViewer.reframe());
  }
}

function setMode(mode) {
  state.mode = mode === 'editor' ? 'editor' : 'audit';
  $('mode-audit-btn').classList.toggle('active', state.mode === 'audit');
  $('mode-editor-btn').classList.toggle('active', state.mode === 'editor');
  $('audit-view').classList.toggle('hidden', state.mode !== 'audit');
  $('editor-view').classList.toggle('hidden', state.mode !== 'editor');
  if (state.mode === 'editor') {
    $('yaml-editor').value = state.rawYaml;
  }
  updateScenarioCard();
  updateMobileTabLabels();
}

function applyI18n() {
  const d = dict();
  document.documentElement.lang = state.lang === 'zh' ? 'zh-CN' : 'en';
  document.title = d.pageTitle;
  syncLangToggle();

  if (state.rt) {
    $('engine-version').textContent = d.versionLabel(state.rt.version);
  } else {
    $('engine-version').textContent = d.loading;
  }

  $('mode-audit-btn').textContent = d.modeAudit;
  $('mode-editor-btn').textContent = d.modeEditor;
  $('pill-offline').textContent = d.offlinePill;
  $('pill-offline-wrap').title = d.offlineTitle;
  $('btn-show-guide').title = d.guideRestoreTitle;
  $('onboarding-text').textContent = d.onboardingText;
  $('btn-hide-guide').textContent = d.hideGuideBtn;
  $('onboarding-guide').classList.toggle('hidden', state.guideHidden);

  $('link-playground').textContent = d.navPlayground;
  $('link-playground').href = PLAYGROUND_URL[state.lang];
  $('link-open-playground').textContent = d.editorOpenPlayground;
  $('link-open-playground').href = PLAYGROUND_URL[state.lang];
  $('link-docs').textContent = d.navDocs;
  $('link-docs').href = DOCS_URL[state.lang];
  $('link-latticelog').textContent = d.navLatticelog;
  $('link-moonmark').textContent = d.navMoonmark;

  $('drop-overlay-title').textContent = d.dropOverlayTitle;
  $('boot-error-title').textContent = d.bootErrorTitle;
  $('audit-error-title').textContent = d.auditErrorTitle;

  $('btn-preset-sample').textContent = d.presetSample;
  $('btn-preset-omitted').textContent = d.presetOmitted;
  $('btn-editor-sample').textContent = d.presetSample;
  $('btn-editor-omitted').textContent = d.presetOmitted;
  $('ns-label').textContent = d.nsLabel;
  $('ns-input').placeholder = d.nsPlaceholder;
  $('ns-control').title = d.nsTitle;
  $('btn-ns-apply').textContent = d.nsApply;
  $('btn-export-sarif').textContent = d.btnExportSarif;
  $('btn-export-sarif').title = d.btnExportSarifTitle;
  $('btn-export-json').textContent = d.btnExportJson;
  $('btn-export-json').title = d.btnExportJsonTitle;
  $('choose-file-text').textContent = d.chooseFile;
  $('pipeline-label').textContent = d.sourcePipeline;
  $('ns-hint-text').textContent = d.nsHintText;
  $('btn-ns-hint-apply').textContent = d.nsHintApplyBtn;

  $('kpi-docs-label').textContent = d.kpiDocs;
  $('kpi-findings-label').textContent = d.kpiFindings;
  $('kpi-subjects-label').textContent = d.kpiSubjects;
  $('kpi-time-label').textContent = d.kpiTime;
  $('btn-reset-whatif').textContent = d.btnResetWhatif;

  $('tab-bindings-label').textContent = d.tabBindings;
  $('tab-subjects-label').textContent = d.tabSubjects;
  $('audit-search').placeholder = d.searchPlaceholder;

  $('whatif-title').textContent = d.whatifTitle;
  $('whatif-filter').placeholder = d.whatifFilterPlaceholder;

  $('editor-yaml-title').textContent = d.editorYamlTitle;
  $('btn-editor-run').textContent = d.editorRunBtn;
  $('editor-rules-title').textContent = d.editorRulesTitle;
  $('btn-copy-rules').textContent = d.editorCopyRules;

  $('dag-heading').textContent = d.dagHeading;
  $('btn-dag-focus').textContent = d.btnFocusRoot;
  $('btn-dag-focus').title = d.btnFocusRootTitle;
  $('btn-dag-zoom-out').title = d.btnZoomOutTitle;
  $('btn-dag-fit').textContent = d.btnFit;
  $('btn-dag-fit').title = d.btnFitTitle;
  $('btn-dag-zoom-in').title = d.btnZoomInTitle;
  $('btn-dag-export-svg').textContent = d.btnExportSvg;
  $('btn-dag-export-svg').title = d.btnExportSvgTitle;
  $('btn-dag-toggle-json').textContent = state.dagJsonVisible ? d.btnSvgGraph : d.btnRawJson;
  $('backend-toggle').title = d.backendSwitchTitle;

  if (!state.dag) {
    $('dag-meta').textContent = d.dagMetaIdle;
    $('dag-target').textContent = d.dagTargetDefault;
  } else {
    state.dagMetaText = d.dagMetaNodes(state.dagNodeCount, fmtMs(state.dagElapsedMs));
    $('dag-meta').textContent = state.dagMetaText;
  }

  updateScenarioCard();
  updateMobileTabLabels();
  if (dagViewer) dagViewer.setLang(state.lang);
  updateLegend();
  renderAll();
}

function updateSourceStrip() {
  const d = dict();
  const el = $('loaded-source-label');
  el.replaceChildren();
  const strong = document.createElement('strong');
  strong.textContent = state.sourceName;
  const byteLen = new TextEncoder().encode(state.rawYaml).length;
  const sizeLabel = byteLen >= 100000 ? `${(byteLen / 1000000).toFixed(2)} MB` : `${(byteLen / 1000).toFixed(1)} KB`;
  el.append(
    document.createTextNode(`${d.sourcePrefix}: `),
    strong,
    document.createTextNode(` · ${sizeLabel} · ${d.sourceNsTag(state.defaultNs)}`),
  );
}

function updateStatsBar(data, elapsedMs) {
  const d = dict();
  $('stat-time').textContent = d.statEval(fmtMs(elapsedMs));
  $('stat-facts').textContent = d.statFacts(data ? data.total_facts : '—');
  $('stat-iters').textContent = d.statIters(data ? data.iterations : '—');
  $('stat-strata').textContent = d.statStrata(data ? data.strata : '—');
  $('stat-proofs').textContent = d.statProofs(data ? data.proof_nodes : '—');
}

function renderKpis() {
  const d = dict();
  const data = state.auditData;
  if (!data) {
    $('kpi-docs').textContent = '—';
    $('kpi-docs-sub').textContent = '—';
    $('kpi-findings').textContent = '—';
    $('kpi-findings-sub').textContent = '—';
    $('kpi-subjects').textContent = '—';
    $('kpi-subjects-sub').textContent = '—';
    $('kpi-time').textContent = '—';
    $('kpi-time-sub').textContent = '—';
    $('whatif-banner').classList.remove('visible');
    $('ns-hint-bar').classList.remove('visible');
    return;
  }

  const bindings = data.high_risk_bindings || [];
  const subjects = data.subject_max_risk || [];
  const critHigh = bindings.filter((b) => riskSeverity(b.risk_type) >= 80).length;
  const maxSev = subjects.reduce((m, s) => Math.max(m, Number(s.max_sev || 0)), 0);

  $('kpi-docs').textContent = String(data.doc_count);
  $('kpi-docs-sub').textContent = d.kpiDocsSub(data.shredded_rows);

  const findingsEl = $('kpi-findings');
  findingsEl.textContent = String(bindings.length);
  findingsEl.className = `metric-val ${bindings.length > 0 ? 'danger' : 'good'}`;
  $('kpi-findings-sub').textContent = d.kpiFindingsSub(data.base_high_risk_count, critHigh);

  const subjectsEl = $('kpi-subjects');
  subjectsEl.textContent = String(subjects.length);
  subjectsEl.className = `metric-val ${subjects.length > 0 ? 'warn' : 'good'}`;
  $('kpi-subjects-sub').textContent = d.kpiSubjectsSub(maxSev);

  $('kpi-time').textContent = fmtMs(state.lastElapsedMs);
  $('kpi-time-sub').textContent = d.kpiTimeSub(data.strata, data.iterations);

  $('cnt-bindings').textContent = String(bindings.length);
  $('cnt-subjects').textContent = String(subjects.length);

  // Show omitted-namespace guidance banner if any RoleBinding SA has empty subj_ns and defaultNs is empty
  const hasOmittedRoleBindingNs =
    !data.default_namespace &&
    bindings.some((b) => b.b_kind === 'RoleBinding' && b.subj_kind === 'ServiceAccount' && !b.subj_ns);
  $('ns-hint-bar').classList.toggle('visible', hasOmittedRoleBindingNs);

  // What-If delta banner
  const exemptCount = (data.exempt_sas || []).length;
  const banner = $('whatif-banner');
  if (exemptCount > 0) {
    const diff = bindings.length - data.base_high_risk_count;
    const diffStr = diff > 0 ? `+${diff}` : String(diff);
    $('whatif-banner-text').textContent = d.whatifBanner(
      state.lastWhatIfAction || 'What-If',
      fmtMs(state.lastWhatIfElapsedMs),
      data.base_high_risk_count,
      bindings.length,
      diffStr,
      exemptCount,
      String(Boolean(data.parent_unchanged)),
    );
    banner.classList.add('visible');
  } else {
    banner.classList.remove('visible');
  }

  updateStatsBar(data, state.lastElapsedMs);
}

function bindingRowKey(b) {
  return JSON.stringify([
    'HighRiskBinding',
    b.subj_kind,
    b.subj_ns,
    b.subj_name,
    b.b_kind,
    b.b_ns,
    b.b_name,
    b.role_kind,
    b.role_name,
    b.risk_type,
    b.resource,
    b.verb,
  ]);
}

function subjectRowKey(s) {
  return JSON.stringify(['SubjectMaxRisk', s.subj_kind, s.subj_ns, s.subj_name]);
}

function renderAuditTable() {
  const d = dict();
  const thead = $('audit-thead');
  const tbody = $('audit-tbody');
  thead.replaceChildren();
  tbody.replaceChildren();

  const q = $('audit-search').value.trim().toLowerCase();
  const data = state.auditData;

  if (state.activeTab === 'bindings') {
    $('audit-table').classList.add('bindings-table');
    const trHead = document.createElement('tr');
    for (const label of [d.colSubject, d.colBindingRole, d.colRisk, d.colResourceVerb]) {
      const th = document.createElement('th');
      th.textContent = label;
      trHead.appendChild(th);
    }
    thead.appendChild(trHead);

    const rows = (data?.high_risk_bindings || [])
      .slice()
      .sort((a, b) => riskSeverity(b.risk_type) - riskSeverity(a.risk_type) || String(a.subj_name).localeCompare(String(b.subj_name)));

    const filtered = q
      ? rows.filter((r) =>
          [r.subj_kind, r.subj_ns, r.subj_name, r.b_kind, r.b_name, r.role_kind, r.role_name, r.risk_type, r.resource, r.verb]
            .join(' ')
            .toLowerCase()
            .includes(q),
        )
      : rows;

    if (filtered.length === 0) {
      const tr = document.createElement('tr');
      const td = document.createElement('td');
      td.colSpan = 4;
      td.className = 'empty-cell';
      td.textContent = rows.length === 0 ? d.emptyBindings : d.emptyFiltered;
      tr.appendChild(td);
      tbody.appendChild(tr);
      return;
    }

    for (const r of filtered) {
      const key = bindingRowKey(r);
      const sev = riskSeverity(r.risk_type);
      const tr = document.createElement('tr');
      tr.className = `clickable-row${state.selectedRowKey === key ? ' is-selected' : ''}`;
      tr.dataset.rowKey = key;

      // Subject col
      const tdSubj = document.createElement('td');
      const kindBadge = document.createElement('span');
      kindBadge.className = `badge ${r.subj_kind === 'Group' ? 'violet' : 'accent'}`;
      kindBadge.textContent = r.subj_kind === 'Group' ? 'GRP' : 'SA';
      kindBadge.style.marginRight = '6px';
      tdSubj.appendChild(kindBadge);
      tdSubj.appendChild(
        document.createTextNode(formatK8sSubject(r.subj_kind, r.subj_ns, r.subj_name, r.b_kind)),
      );

      // Binding -> Role col
      const tdBind = document.createElement('td');
      tdBind.textContent = `${r.b_kind === 'ClusterRoleBinding' ? 'CRB' : 'RB'}/${r.b_name}`;
      const subRole = document.createElement('span');
      subRole.className = 'cell-sub';
      subRole.textContent = `→ ${r.role_kind}/${r.role_name}`;
      tdBind.appendChild(subRole);

      // Risk col
      const tdRisk = document.createElement('td');
      const rBadge = document.createElement('span');
      rBadge.className = `badge ${sevBadgeClass(sev)}`;
      rBadge.textContent = `${r.risk_type} (${sev})`;
      tdRisk.appendChild(rBadge);

      // Resource / Verb col
      const tdRes = document.createElement('td');
      tdRes.textContent = `${r.resource}:${r.verb}`;

      tr.append(tdSubj, tdBind, tdRisk, tdRes);
      tr.addEventListener('click', () => {
        explainBindingRow(r, key);
        if (window.innerWidth <= 1120) setMobilePane('dag');
      });
      tbody.appendChild(tr);
    }
  } else {
    $('audit-table').classList.remove('bindings-table');
    const trHead = document.createElement('tr');
    for (const label of [d.colKind, d.colNamespace, d.colSubject, d.colMaxRisk]) {
      const th = document.createElement('th');
      th.textContent = label;
      trHead.appendChild(th);
    }
    thead.appendChild(trHead);

    const rows = (data?.subject_max_risk || [])
      .slice()
      .sort((a, b) => Number(b.max_sev || 0) - Number(a.max_sev || 0) || String(a.subj_name).localeCompare(String(b.subj_name)));

    const filtered = q
      ? rows.filter((r) => [r.subj_kind, r.subj_ns, r.subj_name, r.max_sev].join(' ').toLowerCase().includes(q))
      : rows;

    if (filtered.length === 0) {
      const tr = document.createElement('tr');
      const td = document.createElement('td');
      td.colSpan = 4;
      td.className = 'empty-cell';
      td.textContent = rows.length === 0 ? d.emptySubjects : d.emptyFiltered;
      tr.appendChild(td);
      tbody.appendChild(tr);
      return;
    }

    for (const r of filtered) {
      const key = subjectRowKey(r);
      const sev = Number(r.max_sev || 0);
      const tr = document.createElement('tr');
      tr.className = `clickable-row${state.selectedRowKey === key ? ' is-selected' : ''}`;
      tr.dataset.rowKey = key;

      const tdKind = document.createElement('td');
      const kb = document.createElement('span');
      kb.className = `badge ${r.subj_kind === 'Group' ? 'violet' : 'accent'}`;
      kb.textContent = r.subj_kind;
      tdKind.appendChild(kb);

      const tdNs = document.createElement('td');
      tdNs.textContent = r.subj_ns || (r.subj_kind === 'Group' ? '<cluster>' : '<unspecified-ns>');

      const tdName = document.createElement('td');
      tdName.textContent = r.subj_name;

      const tdMax = document.createElement('td');
      const mb = document.createElement('span');
      mb.className = `badge ${sevBadgeClass(sev)}`;
      mb.textContent = `Max = ${sev}`;
      tdMax.appendChild(mb);

      tr.append(tdKind, tdNs, tdName, tdMax);
      tr.addEventListener('click', () => {
        explainSubjectRow(r, key);
        if (window.innerWidth <= 1120) setMobilePane('dag');
      });
      tbody.appendChild(tr);
    }
  }
}

function renderWhatIfList() {
  const d = dict();
  const listEl = $('whatif-list');
  listEl.replaceChildren();
  const data = state.auditData;
  const baseSubjects = (data?.base_subjects || [])
    .slice()
    .sort((a, b) => Number(b.max_sev || 0) - Number(a.max_sev || 0) || String(a.subj_name).localeCompare(String(b.subj_name)));

  const exemptSet = new Set((data?.exempt_sas || []).map((x) => `${x.ns}\0${x.sa}`));
  const saSubjects = baseSubjects.filter((s) => s.subj_kind === 'ServiceAccount');
  $('whatif-count-pill').textContent = d.whatifCount(saSubjects.length, exemptSet.size);

  const q = $('whatif-filter').value.trim().toLowerCase();
  const visible = q
    ? baseSubjects.filter((s) => `${s.subj_kind} ${s.subj_ns} ${s.subj_name}`.toLowerCase().includes(q))
    : baseSubjects;

  if (visible.length === 0) {
    const empty = document.createElement('div');
    empty.className = 'empty-cell';
    empty.textContent = baseSubjects.length === 0 ? d.whatifEmpty : d.emptyFiltered;
    listEl.appendChild(empty);
    return;
  }

  for (const s of visible) {
    const isSa = s.subj_kind === 'ServiceAccount';
    const isExempt = isSa && exemptSet.has(`${s.subj_ns}\0${s.subj_name}`);
    const sev = Number(s.max_sev || 0);

    const item = document.createElement('div');
    item.className = `whatif-item${isExempt ? ' exempted' : ''}`;
    item.dataset.testid = `whatif-item-${s.subj_ns || 'none'}-${s.subj_name}`;

    const main = document.createElement('div');
    main.className = 'subj-main';

    const kindBadge = document.createElement('span');
    kindBadge.className = `badge ${isSa ? 'accent' : 'violet'}`;
    kindBadge.textContent = isSa ? 'SA' : 'GRP';

    const nameSpan = document.createElement('span');
    nameSpan.className = 'subj-name-label';
    nameSpan.textContent = formatK8sSubject(s.subj_kind, s.subj_ns, s.subj_name, '');

    const sevBadge = document.createElement('span');
    sevBadge.className = `badge ${isExempt ? 'safe' : sevBadgeClass(sev)}`;
    sevBadge.textContent = isExempt ? d.badgeExempt : d.badgeBaseSev(sev);

    main.append(kindBadge, nameSpan, sevBadge);
    item.appendChild(main);

    if (isSa) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `ghost-btn sm ${isExempt ? 'restore-hover' : 'danger-hover'}`;
      btn.textContent = isExempt ? d.btnRestore : d.btnExempt;
      btn.dataset.testid = `whatif-toggle-${s.subj_name}`;
      btn.addEventListener('click', () => {
        toggleExemptSa(s.subj_ns, s.subj_name, !isExempt);
      });
      item.appendChild(btn);
    } else {
      const note = document.createElement('span');
      note.className = 'subj-meta';
      note.textContent = d.groupNotExemptable;
      item.appendChild(note);
    }

    listEl.appendChild(item);
  }
}

function renderAll() {
  updateSourceStrip();
  renderKpis();
  renderAuditTable();
  renderWhatIfList();
}

function showDagResult(dag, targetText, elapsedMs) {
  const d = dict();
  state.dag = dag;
  state.dagTargetText = targetText;
  const nodeCount = dag && dag.nodes ? Object.keys(dag.nodes).length : 0;
  state.dagNodeCount = nodeCount;
  state.dagElapsedMs = elapsedMs;
  state.dagMetaText = d.dagMetaNodes(nodeCount, fmtMs(elapsedMs));

  $('dag-target').textContent = targetText;
  $('dag-meta').textContent = state.dagMetaText;
  $('dag-json-pre').textContent = JSON.stringify(dag, null, 2);
  setDagEmptyState(false);
  dagViewer.render(dag);
  updateLegend();
}

function clearDag(message, metaText) {
  const d = dict();
  state.dag = null;
  state.selectedRowKey = null;
  $('dag-target').textContent = d.dagTargetDefault;
  $('dag-meta').textContent = metaText || d.dagMetaIdle;
  $('dag-json-pre').textContent = '';
  setDagEmptyState(true);
  dagViewer.clear(message || d.dagEmptyDefault);
  updateLegend();
}

function explainBindingRow(row, key) {
  if (!state.rt) return;
  state.selectedRowKey = key;
  renderAuditTable();

  const t0 = performance.now();
  const raw = state.rt.api.k8s_explain('HighRiskBinding', JSON.stringify(row));
  const elapsedMs = performance.now() - t0;
  const parsed = JSON.parse(raw);
  const subj = formatK8sSubject(row.subj_kind, row.subj_ns, row.subj_name, row.b_kind);
  const targetText = `HighRiskBinding(${subj}, ${row.role_name}, ${row.risk_type}, ${row.resource}:${row.verb})`;

  if (parsed.ok && parsed.proof) {
    showDagResult(parsed.proof, targetText, elapsedMs);
  } else {
    clearDag(parsed.error || dict().dagEmptyNoNodes, dict().dagMetaNotFound);
  }
}

function explainSubjectRow(row, key) {
  if (!state.rt) return;
  state.selectedRowKey = key;
  renderAuditTable();

  const t0 = performance.now();
  const raw = state.rt.api.k8s_explain(
    'SubjectMaxRisk',
    JSON.stringify({
      subj_kind: row.subj_kind,
      subj_ns: row.subj_ns,
      subj_name: row.subj_name,
    }),
  );
  const elapsedMs = performance.now() - t0;
  const parsed = JSON.parse(raw);
  const subj = formatK8sSubject(row.subj_kind, row.subj_ns, row.subj_name, '');
  const targetText = `SubjectMaxRisk(${row.subj_kind} ${subj} ; Max = ${row.max_sev})`;

  if (parsed.ok && parsed.proof) {
    showDagResult(parsed.proof, targetText, elapsedMs);
  } else {
    clearDag(parsed.error || dict().dagEmptyNoNodes, dict().dagMetaNotFound);
  }
}

function autoExplainFirstRow() {
  const data = state.auditData;
  if (!data) {
    clearDag(dict().dagEmptyDefault);
    return;
  }
  if (state.activeTab === 'bindings' && data.high_risk_bindings?.length > 0) {
    const sorted = data.high_risk_bindings
      .slice()
      .sort((a, b) => riskSeverity(b.risk_type) - riskSeverity(a.risk_type) || String(a.subj_name).localeCompare(String(b.subj_name)));
    explainBindingRow(sorted[0], bindingRowKey(sorted[0]));
  } else if (data.subject_max_risk?.length > 0) {
    const sorted = data.subject_max_risk
      .slice()
      .sort((a, b) => Number(b.max_sev || 0) - Number(a.max_sev || 0) || String(a.subj_name).localeCompare(String(b.subj_name)));
    explainSubjectRow(sorted[0], subjectRowKey(sorted[0]));
  } else {
    clearDag(dict().dagEmptyNoRows, dict().dagMetaIdle);
  }
}

function setActivePresetButtons(kind) {
  $('btn-preset-sample').classList.toggle('active-sample', kind === 'sample');
  $('btn-preset-omitted').classList.toggle('active-sample', kind === 'omitted');
}

function runAudit(rawYaml, defaultNs, { sourceKind, sourceName } = {}) {
  if (!state.rt) return;
  if (sourceKind) state.sourceKind = sourceKind;
  if (sourceName) state.sourceName = sourceName;
  state.rawYaml = rawYaml;
  state.defaultNs = String(defaultNs || '').trim();
  $('ns-input').value = state.defaultNs;
  $('yaml-editor').value = rawYaml;
  setActivePresetButtons(state.sourceKind);
  updateScenarioCard();

  const errBox = $('audit-error');
  const t0 = performance.now();
  const raw = state.rt.api.k8s_load(state.rawYaml, state.defaultNs);
  const elapsedMs = performance.now() - t0;
  const parsed = JSON.parse(raw);

  if (!parsed.ok) {
    errBox.classList.add('visible');
    $('audit-error-pre').textContent = `[${parsed.stage || 'error'}] ${parsed.error || 'Unknown error'}`;
    state.auditData = null;
    renderAll();
    clearDag(parsed.error || dict().dagEmptyNoNodes, dict().dagMetaError(parsed.code || parsed.stage || 'ERR'));
    return;
  }

  errBox.classList.remove('visible');
  state.auditData = parsed;
  state.lastElapsedMs = elapsedMs;
  state.lastWhatIfAction = null;
  state.lastWhatIfElapsedMs = 0;
  state.selectedRowKey = null;
  renderAll();
  autoExplainFirstRow();
}

function toggleExemptSa(ns, sa, exempt) {
  if (!state.rt || !state.auditData) return;
  const t0 = performance.now();
  const raw = state.rt.api.k8s_toggle_exempt(ns, sa, exempt ? 1 : 0);
  const elapsedMs = performance.now() - t0;
  const parsed = JSON.parse(raw);
  if (!parsed.ok) {
    $('audit-error').classList.add('visible');
    $('audit-error-pre').textContent = parsed.error || 'fork() failed';
    return;
  }
  $('audit-error').classList.remove('visible');
  state.auditData = parsed;
  state.lastWhatIfElapsedMs = elapsedMs;
  const label = ns ? `${ns}/${sa}` : sa;
  state.lastWhatIfAction = exempt ? `exempt ${label}` : `restore ${label}`;
  state.selectedRowKey = null;
  renderAll();
  autoExplainFirstRow();
}

function resetWhatIf() {
  if (!state.rt || !state.auditData) return;
  const t0 = performance.now();
  const raw = state.rt.api.k8s_toggle_exempt('', '', -1);
  const elapsedMs = performance.now() - t0;
  const parsed = JSON.parse(raw);
  if (!parsed.ok) return;
  state.auditData = parsed;
  state.lastWhatIfAction = null;
  state.lastWhatIfElapsedMs = elapsedMs;
  state.selectedRowKey = null;
  renderAll();
  autoExplainFirstRow();
}

function loadPreset(presetId) {
  const p = PRESETS[presetId] || PRESETS.sample;
  runAudit(p.yaml, p.defaultNs, { sourceKind: p.id, sourceName: p.filename });
}

function handleFileUpload(file) {
  if (!file) return;
  const reader = new FileReader();
  reader.onload = () => {
    const text = typeof reader.result === 'string' ? reader.result : '';
    runAudit(text, $('ns-input').value.trim(), { sourceKind: 'custom', sourceName: file.name });
    if (state.mode === 'editor') setMode('audit');
  };
  reader.readAsText(file);
}

async function switchBackend() {
  if (!state.rt) return;
  const next = state.rt.backend === 'wasm-gc' ? 'js-esm' : 'wasm-gc';
  const btn = $('backend-toggle');
  btn.disabled = true;
  try {
    state.rt = await loadRuntime(next);
    btn.textContent = state.rt.backend;
    runAudit(state.rawYaml, state.defaultNs);
  } catch (err) {
    btn.textContent = dict().backendSwitchFailed(next);
    console.warn('[latticelog × moonmark] Backend switch failed:', err);
    setTimeout(() => {
      if (state.rt) btn.textContent = state.rt.backend;
    }, 1800);
  } finally {
    btn.disabled = false;
  }
}

function bindEvents() {
  $('mode-audit-btn').addEventListener('click', () => setMode('audit'));
  $('mode-editor-btn').addEventListener('click', () => setMode('editor'));

  $('lang-toggle').addEventListener('click', () => {
    state.lang = state.lang === 'zh' ? 'en' : 'zh';
    persistLang(state.lang);
    applyI18n();
  });

  $('btn-show-guide').addEventListener('click', () => {
    state.guideHidden = !state.guideHidden;
    persistGuideHidden(state.guideHidden);
    $('onboarding-guide').classList.toggle('hidden', state.guideHidden);
  });

  $('btn-hide-guide').addEventListener('click', () => {
    state.guideHidden = true;
    persistGuideHidden(true);
    $('onboarding-guide').classList.add('hidden', true);
  });

  for (const btn of $('mobile-pane-tabs').querySelectorAll('.mobile-tab-btn')) {
    btn.addEventListener('click', () => setMobilePane(btn.dataset.mobilePane));
  }

  $('btn-preset-sample').addEventListener('click', () => loadPreset('sample'));
  $('btn-preset-omitted').addEventListener('click', () => loadPreset('omitted'));
  $('btn-editor-sample').addEventListener('click', () => {
    $('yaml-editor').value = PRESETS.sample.yaml;
    $('ns-input').value = PRESETS.sample.defaultNs;
  });
  $('btn-editor-omitted').addEventListener('click', () => {
    $('yaml-editor').value = PRESETS.omitted.yaml;
    $('ns-input').value = PRESETS.omitted.defaultNs;
  });

  const applyNs = () => {
    runAudit(state.rawYaml, $('ns-input').value.trim());
  };
  $('btn-ns-apply').addEventListener('click', applyNs);
  $('ns-input').addEventListener('keydown', (ev) => {
    if (ev.key === 'Enter') {
      ev.preventDefault();
      applyNs();
    }
  });
  $('btn-ns-hint-apply').addEventListener('click', () => {
    $('ns-input').value = 'argocd';
    applyNs();
  });

  $('btn-reset-whatif').addEventListener('click', resetWhatIf);

  for (const btn of $('audit-tabs').querySelectorAll('.tab-btn')) {
    btn.addEventListener('click', () => {
      state.activeTab = btn.dataset.tab;
      for (const b of $('audit-tabs').querySelectorAll('.tab-btn')) {
        b.classList.toggle('active', b === btn);
      }
      renderAuditTable();
      autoExplainFirstRow();
    });
  }

  $('audit-search').addEventListener('input', () => renderAuditTable());
  $('whatif-filter').addEventListener('input', () => renderWhatIfList());

  $('file-input').addEventListener('change', (ev) => {
    const file = ev.target.files?.[0];
    if (file) handleFileUpload(file);
    ev.target.value = '';
  });

  // Full-workspace drag-and-drop for any .yaml / .yml manifest
  let dragDepth = 0;
  const ws = $('workspace');
  ws.addEventListener('dragenter', (ev) => {
    ev.preventDefault();
    dragDepth += 1;
    ws.classList.add('drag-active');
  });
  ws.addEventListener('dragover', (ev) => {
    ev.preventDefault();
  });
  ws.addEventListener('dragleave', () => {
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) ws.classList.remove('drag-active');
  });
  ws.addEventListener('drop', (ev) => {
    ev.preventDefault();
    dragDepth = 0;
    ws.classList.remove('drag-active');
    const file = ev.dataTransfer?.files?.[0];
    if (file) handleFileUpload(file);
  });

  // YAML & Rules editor actions
  const runFromEditor = () => {
    const edited = $('yaml-editor').value;
    const kind =
      edited === PRESETS.sample.yaml
        ? 'sample'
        : edited === PRESETS.omitted.yaml
          ? 'omitted'
          : 'custom';
    const name = kind === 'custom' ? 'edited-manifest.yaml' : PRESETS[kind].filename;
    runAudit(edited, $('ns-input').value.trim(), { sourceKind: kind, sourceName: name });
    if (state.auditData) setMode('audit');
  };
  $('btn-editor-run').addEventListener('click', runFromEditor);
  $('yaml-editor').addEventListener('keydown', (ev) => {
    if ((ev.metaKey || ev.ctrlKey) && ev.key === 'Enter') {
      ev.preventDefault();
      runFromEditor();
    }
  });

  $('btn-copy-rules').addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(state.rulesDsl);
      const btn = $('btn-copy-rules');
      btn.textContent = dict().editorCopied;
      btn.classList.add('copied-ok');
      setTimeout(() => {
        btn.textContent = dict().editorCopyRules;
        btn.classList.remove('copied-ok');
      }, 1500);
    } catch {
      // Clipboard blocked in non-HTTPS contexts
    }
  });

  // Export JSON & SARIF 2.1.0
  $('btn-export-json').addEventListener('click', () => {
    if (!state.auditData) return;
    triggerDownload(
      `${state.sourceName.replace(/\.ya?ml$/i, '')}.audit.json`,
      `${JSON.stringify(state.auditData, null, 2)}\n`,
      'application/json',
    );
  });

  $('btn-export-sarif').addEventListener('click', () => {
    if (!state.auditData) return;
    const sarif = buildK8sSarifReport({
      auditData: state.auditData,
      sourceName: state.sourceName,
      engineVersion: state.rt?.version || '0.2.2',
    });
    triggerDownload(
      `${state.sourceName.replace(/\.ya?ml$/i, '')}.sarif.json`,
      `${JSON.stringify(sarif, null, 2)}\n`,
      'application/sarif+json',
    );
  });

  // Proof DAG controls
  $('btn-dag-focus').addEventListener('click', () => dagViewer?.focusRoot());
  $('btn-dag-fit').addEventListener('click', () => dagViewer?.fitToView());
  $('btn-dag-zoom-in').addEventListener('click', () => dagViewer?.zoomBy(1.2));
  $('btn-dag-zoom-out').addEventListener('click', () => dagViewer?.zoomBy(0.82));

  $('btn-dag-export-svg').addEventListener('click', () => {
    if (!state.dag) return;
    const svgText = buildStandaloneProofDagSvg(state.dag, {
      lang: state.lang,
      title: state.dagTargetText || 'latticelog × moonmark Proof DAG',
    });
    triggerDownload('k8s-rbac-proof-dag.svg', svgText, 'image/svg+xml');
  });

  $('btn-dag-toggle-json').addEventListener('click', () => {
    state.dagJsonVisible = !state.dagJsonVisible;
    $('dag-json-wrap').classList.toggle('visible', state.dagJsonVisible);
    $('dag-svg-container').classList.toggle('hidden', state.dagJsonVisible);
    $('btn-dag-toggle-json').textContent = state.dagJsonVisible ? dict().btnSvgGraph : dict().btnRawJson;
  });

  $('backend-toggle').addEventListener('click', () => switchBackend());

  window.addEventListener('resize', () => {
    if (dagViewer && state.dag && !state.dagJsonVisible) {
      dagViewer.reframe();
    }
  });
}

async function boot() {
  dagViewer = new ProofDagViewer(
    $('dag-svg-container'),
    $('dag-inspector'),
    state.lang,
    syncCameraButtons,
  );
  bindEvents();
  applyI18n();

  try {
    state.rt = await loadRuntime('auto');
    state.rulesDsl = state.rt.api.k8s_rules_dsl();
    $('rules-pre').textContent = state.rulesDsl;
    $('engine-version').textContent = dict().versionLabel(state.rt.version);
    $('backend-toggle').textContent = state.rt.backend;
    const params = new URLSearchParams(window.location.search);
    const reqPreset = params.get('preset');
    const reqNs = params.get('ns');
    const initialPreset = reqPreset === 'omitted' ? 'omitted' : 'sample';
    const presetObj = PRESETS[initialPreset];
    runAudit(
      presetObj.yaml,
      reqNs !== null ? reqNs : presetObj.defaultNs,
      { sourceKind: presetObj.id, sourceName: presetObj.filename },
    );
  } catch (err) {
    $('boot-error').classList.add('visible');
    $('boot-error-pre').textContent = err instanceof Error ? err.stack || err.message : String(err);
    $('engine-version').textContent = dict().bootErrorBadge;
    $('backend-toggle').textContent = 'error';
  }
}

boot();
