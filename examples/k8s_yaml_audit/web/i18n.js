// Zero-dependency bilingual (EN / ZH) dictionary and built-in multi-document
// Kubernetes YAML presets for the latticelog × moonmark Offline RBAC Auditor.

export const LANG_STORAGE_KEY = 'latticelog_k8s_audit_lang';
export const GUIDE_STORAGE_KEY = 'latticelog_k8s_audit_guide_hidden';

export const DOCS_URL = {
  zh: 'https://wehhew.github.io/latticelog/zh/',
  en: 'https://wehhew.github.io/latticelog/',
};

export const PLAYGROUND_URL = {
  zh: 'https://wehhew.github.io/latticelog/playground/?lang=zh',
  en: 'https://wehhew.github.io/latticelog/playground/?lang=en',
};

function normalizeLangTag(raw) {
  if (!raw || typeof raw !== 'string') return null;
  const s = raw.trim().toLowerCase();
  if (s === 'zh' || s.startsWith('zh-') || s.startsWith('zh_')) return 'zh';
  if (s === 'en' || s.startsWith('en-') || s.startsWith('en_')) return 'en';
  return null;
}

export function resolveInitialLang(searchStr = '') {
  try {
    const params = new URLSearchParams(searchStr);
    const fromUrl = normalizeLangTag(params.get('lang'));
    if (fromUrl) return fromUrl;
  } catch {
    // Ignore malformed query string
  }

  try {
    if (typeof localStorage !== 'undefined') {
      const fromStorage = normalizeLangTag(localStorage.getItem(LANG_STORAGE_KEY));
      if (fromStorage) return fromStorage;
    }
  } catch {
    // Ignore storage access errors
  }

  try {
    if (typeof navigator !== 'undefined' && typeof navigator.language === 'string') {
      return navigator.language.toLowerCase().startsWith('zh') ? 'zh' : 'en';
    }
  } catch {
    // Ignore navigator errors
  }

  return 'en';
}

export function persistLang(lang) {
  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(LANG_STORAGE_KEY, lang);
    }
  } catch {
    // Ignore storage quota / privacy blocks
  }
}

export function loadGuideHidden() {
  try {
    if (typeof localStorage !== 'undefined') {
      const v = localStorage.getItem(GUIDE_STORAGE_KEY);
      return v === '0' ? false : true;
    }
  } catch {
    // Ignore storage access errors
  }
  return true;
}

export function persistGuideHidden(hidden) {
  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(GUIDE_STORAGE_KEY, hidden ? '1' : '0');
    }
  } catch {
    // Ignore storage access errors
  }
}

export const SAMPLE_RBAC_YAML = `---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: applications.demo.example.io
spec:
  versions:
    - name: v1alpha1
      schema:
        openAPIV3Schema:
          properties:
            image:
              description: KustomizeImage represents a Kustomize image
                definition in the format [old_image_name=]<image_name>:<image_tag>
              type: string
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: platform-ops
rules:
  - apiGroups: [""]
    resources: ["secrets", "pods/exec"]
    verbs: ["get", "create"]
  - nonResourceURLs: ["/metrics"]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: platform-ops-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: platform-ops
subjects:
  - kind: ServiceAccount
    name: deploy-bot
    namespace: platform
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: app-secret-reader
  namespace: payments
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: app-secret-reader-binding
  namespace: payments
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: app-secret-reader
subjects:
  - kind: ServiceAccount
    name: billing-worker
`;

export const OMITTED_NS_DEMO_YAML = `---
# Mirrors official Argo CD install.yaml pattern:
# Role and RoleBinding omit metadata.namespace (meant for \`kubectl apply -n argocd\`).
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: argocd-app-controller-role
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "update"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-app-controller-rb
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: argocd-app-controller-role
subjects:
  - kind: ServiceAccount
    name: argocd-application-controller
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-cluster-admin
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: argocd-cluster-admin-crb
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-cluster-admin
subjects:
  - kind: ServiceAccount
    name: argocd-application-controller
    namespace: argocd
  - kind: Group
    name: system:masters
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ops-secret-reader
  namespace: ops
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ops-secret-reader-rb
  namespace: ops
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: ops-secret-reader
subjects:
  - kind: ServiceAccount
    name: auditor-bot
`;

export const PRESETS = {
  sample: {
    id: 'sample',
    filename: 'sample_rbac.yaml',
    defaultNs: '',
    yaml: SAMPLE_RBAC_YAML,
  },
  omitted: {
    id: 'omitted',
    filename: 'argocd-style-omitted-ns.yaml',
    defaultNs: 'argocd',
    yaml: OMITTED_NS_DEMO_YAML,
  },
};

export const NODE_TYPE_META = {
  zh: {
    EdbFact: {
      short: '事实',
      legend: '事实',
      full: '原始事实',
      tip: 'EdbFact — 由 moonmark 解析 YAML 并经 ShredSpec 抽取的基础事实',
    },
    RuleDerivation: {
      short: '推导',
      legend: '推导',
      full: '规则推导',
      tip: 'RuleDerivation — 由 Datalog 规则根据前置事实推导得出',
    },
    LatticeJoin: {
      short: '合并',
      legend: '合并',
      full: '多路合并',
      tip: 'LatticeJoin — 同一主体收到多条权限路径，按 Max<Int> 格合并最高风险分',
    },
    Widened: {
      short: '放宽',
      legend: '放宽',
      full: '区间放宽',
      tip: 'Widened — 循环超过延迟阈值放宽上界',
    },
    Narrowed: {
      short: '收紧',
      legend: '收紧',
      full: '区间收紧',
      tip: 'Narrowed — 收敛后执行有界窄化',
    },
    NegatedAbsence: {
      short: '排除',
      legend: '排除',
      full: '未豁免验证',
      tip: 'NegatedAbsence — 分层否定 not ExemptSA 成立，确认该主体未被豁免',
    },
  },
  en: {
    EdbFact: {
      short: 'Fact',
      legend: 'Fact',
      full: 'Base Fact',
      tip: 'EdbFact — ground fact parsed from YAML via moonmark and shredded via ShredSpec',
    },
    RuleDerivation: {
      short: 'Rule',
      legend: 'Rule',
      full: 'Rule Step',
      tip: 'RuleDerivation — derived by firing a Datalog RBAC rule from premises',
    },
    LatticeJoin: {
      short: 'Join',
      legend: 'Join',
      full: 'Lattice Merge',
      tip: 'LatticeJoin — multiple RBAC grants merged via Max<Int> lattice join',
    },
    Widened: {
      short: 'Widen',
      legend: 'Widen',
      full: 'Widened Interval',
      tip: 'Widened — loop jumped to a safe threshold bound',
    },
    Narrowed: {
      short: 'Narrow',
      legend: 'Narrow',
      full: 'Narrowed Interval',
      tip: 'Narrowed — bounded narrowing tightened a widened interval',
    },
    NegatedAbsence: {
      short: 'Absent',
      legend: 'Absent',
      full: 'Not Exempted',
      tip: 'NegatedAbsence — stratified negation confirming not ExemptSA(ns, sa)',
    },
  },
};

export const SCENARIO_CARDS = {
  zh: {
    sample: {
      badge: '5 文档示例',
      title: '纯 MoonBit 离线解析多文档 K8s YAML 并审计 RBAC 提权',
      what: 'moonmark@0.36.3 解析含多行折行标量的 CRD + RBAC 清单，latticelog 抽取关系并推导高危绑定与 Max<Int> 风险。',
      tryNext: '点任意结果行查看右侧 15 节点 Proof DAG；在下方 What-If 一键豁免 platform/deploy-bot 看 fork() 瞬时差值。',
    },
    omitted: {
      badge: '省略 Namespace · Argo CD 模式',
      title: '复现 kubectl apply -n argocd 的命名空间归属与联合豁免',
      what: '当 Role / RoleBinding 省略 metadata.namespace 时，-n argocd 将其与 ClusterRoleBinding 准确合并到同一 SA。',
      tryNext: '先点豁免 argocd/argocd-application-controller（8→3），再清空上方 -n 输入框对比命名空间归属变化。',
    },
    custom: {
      badge: '本地 YAML 清单',
      title: '100% 浏览器本地审计你拖入或编辑的 Kubernetes 清单',
      what: '全程在本地 Wasm-GC 内存完成 YAML 解析与 Datalog 求值，零网络上传（可直接拖入 1.34 MB argocd.yaml）。',
      tryNext: '若清单省略了 metadata.namespace，可在工具栏填写 -n 命名空间；点击任意行追踪完整因果证明。',
    },
    editor: {
      badge: 'YAML 与规则源码',
      title: '直接编辑多文档 Kubernetes YAML 或审阅底层 Lattice Datalog 策略',
      what: '上方输入会实时交给 moonmark yaml_parse_all，下方是引擎真实执行的 115 行声明式 RBAC 规则。',
      tryNext: '修改任意 verb/resource 后按 ⌘↵ 重新审计，或复制规则到 Playground 继续扩展。',
    },
  },
  en: {
    sample: {
      badge: '5-Doc Sample',
      title: 'Pure MoonBit offline multi-document K8s YAML RBAC escalation audit',
      what: 'moonmark@0.36.3 parses a CRD (with multiline folded plain scalar) + RBAC docs; latticelog shreds facts and derives high-risk grants & Max<Int> scores.',
      tryNext: 'Click any row to inspect its 15-node SVG Proof DAG, or click Exempt (fork) on platform/deploy-bot below.',
    },
    omitted: {
      badge: 'Omitted-NS · Argo CD Pattern',
      title: 'kubectl apply -n argocd namespace scoping & unified fork() exemption',
      what: 'When Role/RoleBinding omit metadata.namespace, -n argocd merges them with ClusterRoleBindings onto one ServiceAccount (keeping Group <cluster>-scoped).',
      tryNext: 'Exempt argocd/argocd-application-controller (8→3), then clear -n above to see why namespace scoping matters.',
    },
    custom: {
      badge: 'Local YAML Manifest',
      title: '100% browser-local audit of your Kubernetes YAML (zero upload)',
      what: 'Parsed and evaluated entirely inside local Wasm-GC memory—drop even a 1.34 MB argocd.yaml release manifest.',
      tryNext: 'Set -n if Role/RoleBinding omit metadata.namespace; click any row to inspect its causal Proof DAG.',
    },
    editor: {
      badge: 'YAML & Policy Source',
      title: 'Edit multi-doc Kubernetes YAML live or inspect the Lattice Datalog rules',
      what: 'Edits run directly through moonmark yaml_parse_all into the exact 115-line declarative RBAC policy shown below.',
      tryNext: 'Change a verb or resource and press ⌘↵ to re-audit, or copy the rules into Playground.',
    },
  },
};

export const I18N = {
  zh: {
    pageTitle: 'latticelog × moonmark — 离线 Kubernetes YAML RBAC 审计台',
    offlinePill: '离线',
    offlineTitle: '100% 浏览器本地 Wasm-GC 运行 · 零网络上传',
    loading: '加载中…',
    versionLabel: (v) => `v${v} · moonmark 0.36.3`,
    modeAudit: 'RBAC 审计',
    modeEditor: 'YAML 与规则',
    navPlayground: 'Playground',
    navDocs: '文档',
    navLatticelog: 'latticelog',
    navMoonmark: 'moonmark',
    guideRestoreTitle: '展开或收起上手引导',
    onboardingText: '1 选样例或直接拖入任意 K8s .yaml（支持 1.34 MB argocd.yaml，零上传）  ·  2 点结果行查看 SVG 因果证明图  ·  3 点下方豁免按钮体验毫秒级 fork() What-If',
    hideGuideBtn: '收起',
    dropOverlayTitle: '松开以在本地离线审计此 Kubernetes YAML 文件',
    bootErrorTitle: '运行时启动失败',
    bootErrorBadge: '启动错误',
    presetSample: '5 文档示例',
    presetOmitted: '省略 NS 示例',
    nsLabel: '-n',
    nsPlaceholder: '默认命名空间',
    nsApply: '应用',
    nsTitle: '为省略 metadata.namespace 的 Role / RoleBinding 指定命名空间（等效 kubectl apply -n）',
    btnExportSarif: 'SARIF',
    btnExportSarifTitle: '导出标准 SARIF 2.1.0 JSON 审计报告',
    btnExportJson: 'JSON',
    btnExportJsonTitle: '导出当前审计会话 JSON 结果',
    chooseFile: '导入 .yaml',
    sourcePrefix: '清单',
    sourcePipeline: 'moonmark 0.36.3 → ShredSpec → latticelog',
    sourceNsTag: (ns) => (ns ? `-n ${ns}` : '-n (未指定)'),
    nsHintText: '检测到部分省略了 metadata.namespace 的 Role / RoleBinding；请在上方 -n 输入目标命名空间（如 argocd）以准确归属。',
    nsHintApplyBtn: '填入 argocd',
    auditErrorTitle: '解析 / 审计错误',
    kpiDocs: 'YAML 文档',
    kpiDocsSub: (rows) => `${rows} 行 ShredSpec 事实`,
    kpiFindings: '高危绑定',
    kpiFindingsSub: (base, crit) => `基线 ${base} · ${crit} 条高危/严重`,
    kpiSubjects: '风险主体',
    kpiSubjectsSub: (maxSev) => (maxSev > 0 ? `最高风险分 ${maxSev}` : '无高危主体'),
    kpiTime: '求值耗时',
    kpiTimeSub: (strata, iters) => `${strata} 层 · ${iters} 轮`,
    whatifBanner: (action, elapsed, baseN, curN, delta, exCount, parentOk) =>
      `[fork() ${action}] ${elapsed} · 高危绑定 ${baseN}→${curN} (${delta}) · 已豁免 ${exCount} 个 SA · parent_unchanged=${parentOk}`,
    btnResetWhatif: '重置豁免',
    tabBindings: '高危绑定',
    tabSubjects: '主体最高风险',
    searchPlaceholder: '筛选主体 / 角色 / 资源…',
    colSubject: '主体',
    colBindingRole: '绑定 → 角色',
    colRisk: '风险类型',
    colResourceVerb: '资源 / 动作',
    colKind: '类型',
    colNamespace: '命名空间',
    colMaxRisk: '最高风险 (Max<Int>)',
    emptyBindings: '当前策略下未检测到高危 RBAC 绑定。',
    emptySubjects: '当前策略下无高危风险主体。',
    emptyFiltered: '无匹配结果',
    whatifTitle: 'What-If 豁免推演（Engine::fork() 隔离沙盒）',
    whatifCount: (saCount, exCount) => `${saCount} 个 SA · 已豁免 ${exCount}`,
    whatifFilterPlaceholder: '筛选 ServiceAccount…',
    whatifEmpty: '当前清单中没有可豁免的 ServiceAccount 主体。',
    btnExempt: '豁免 (fork)',
    btnRestore: '恢复',
    groupNotExemptable: 'Group 非 SA 豁免对象',
    badgeExempt: '已豁免',
    badgeBaseSev: (sev) => `max ${sev}`,
    editorYamlTitle: 'Kubernetes YAML 输入（支持多文档 ---）',
    editorRunBtn: '运行审计 ⌘↵',
    editorRulesTitle: '底层 Lattice Datalog 规则（K8S_RBAC_RULES）',
    editorCopyRules: '复制规则',
    editorCopied: '已复制',
    editorOpenPlayground: '在 Playground 中打开',
    statEval: (v) => `求值 ${v}`,
    statFacts: (v) => `事实 ${v}`,
    statIters: (v) => `迭代 ${v}`,
    statStrata: (v) => `分层 ${v}`,
    statProofs: (v) => `证明 ${v}`,
    backendSwitchTitle: '切换 Wasm-GC / 压缩 JS ESM 后端',
    backendSwitchFailed: (name) => `${name} (失败)`,
    mobileTabResults: '审计结果',
    mobileTabDag: '证明图',
    mobileTabWhatif: 'What-If',
    mobileTabYaml: 'YAML 输入',
    mobileTabRules: 'Datalog 规则',
    dagHeading: '因果证明图',
    dagMetaIdle: '空闲',
    dagMetaError: (code) => `错误 ${code}`,
    dagMetaNotFound: '无证明',
    dagMetaNodes: (n, elapsed) => `${n} 节点 · ${elapsed}`,
    dagTargetDefault: '选择任意结果行查看因果链',
    dagEmptyDefault: '点击左侧任意高危绑定或风险主体查看 Proof DAG。',
    dagEmptyNoRows: '当前视图无高危结果行（可能已全部被 What-If 豁免）。',
    dagEmptyNoNodes: '无可用证明节点。',
    btnFocusRoot: '聚焦',
    btnFocusRootTitle: '聚焦最终结论与邻近前提',
    btnZoomOutTitle: '缩小',
    btnFit: '全图',
    btnFitTitle: '缩放至完整拓扑',
    btnZoomInTitle: '放大',
    btnExportSvg: 'SVG',
    btnExportSvgTitle: '下载独立内联样式 SVG 因果证明图',
    btnRawJson: 'JSON',
    btnSvgGraph: '图',
    minimapTitle: '点击或拖拽缩略图平移画布',
    inspectorNone: '未选中节点',
    inspectorNotFound: (id) => `未找到节点 #${id}`,
    rootTag: 'ROOT',
    svgRootSuffix: 'ROOT',
    insRelation: '关系',
    insKey: '主键',
    insValue: '值',
    insEpoch: '轮次',
    insDerived: '推导结论',
    insRule: (id) => `规则 #${id}`,
    insPremises: '前置证据',
    insNegations: '否定依据',
    insAggregates: '聚合计算',
    insJoinedVal: '合并结果',
    insInputs: '合并来源',
    insPrevious: '放宽前',
    insTrigger: '触发',
    insJoinedToWidened: '放宽前后',
    insUpgradesDelay: '更新 / 延迟 k',
    insPriorWidened: '放宽前',
    insRhsBound: '右部上界',
    insPriorToNarrowed: '收紧前后',
    insNarrowStep: '窄化步次',
    insNegAtom: '否定原子',
    insReason: '原因',
    insStratumEpoch: '分层 / 轮次',
    insExpectedActual: '期望 vs 实际',
    insStepText: (step) => `第 ${step} 步`,
    insStratumEpochText: (s, e) => `L${s} · E${e}`,
    insAggDetail: (op, rel, grp, res, cnt) => `${op} over ${rel}[${grp}] → ${res} (${cnt} 行)`,
    summarizeNode: {
      EdbFact: (rel, key, val, epoch) =>
        val !== undefined
          ? `由 YAML 抽取的基础事实 ${rel}(${key}) = ${val}（第 ${epoch} 轮）。`
          : `由 YAML 抽取的基础事实 ${rel}(${key})（第 ${epoch} 轮）。`,
      RuleDerivation: (rel, key, ruleId, pCnt, nCnt, aggCnt) => {
        const parts = [`规则 #${ruleId} 推导出 ${rel}(${key})，依赖 ${pCnt} 条前提`];
        if (nCnt > 0) parts.push(`${nCnt} 条否定验证`);
        if (aggCnt > 0) parts.push(`${aggCnt} 项聚合`);
        return `${parts.join('、')}。`;
      },
      LatticeJoin: (rel, key, count, val) =>
        `${rel}(${key}) 收到 ${count} 条风险路径，按 Max<Int> 合并为 ${val}。`,
      Widened: (rel, key, upgrades, k, joined, widened) =>
        `循环更新 ${upgrades} 次（k=${k}），从 ${joined} 放宽至 ${widened}。`,
      Narrowed: (rel, key, step, prior, narrowed) =>
        `第 ${step} 步有界窄化将 ${rel}(${key}) 从 ${prior} 收紧至 ${narrowed}。`,
      NegatedAbsence: (rel, pat, stratum, reason) =>
        `第 ${stratum} 层确认 not ${rel}(${pat}) 成立（${reason || 'absent'}）。`,
    },
  },
  en: {
    pageTitle: 'latticelog × moonmark — Offline Kubernetes YAML RBAC Auditor',
    offlinePill: 'Offline',
    offlineTitle: '100% browser-local Wasm-GC execution · Zero upload',
    loading: 'loading…',
    versionLabel: (v) => `v${v} · moonmark 0.36.3`,
    modeAudit: 'RBAC Audit',
    modeEditor: 'YAML & Rules',
    navPlayground: 'Playground',
    navDocs: 'Docs',
    navLatticelog: 'latticelog',
    navMoonmark: 'moonmark',
    guideRestoreTitle: 'Toggle quickstart guide',
    onboardingText: '1 Pick a preset or drop any K8s .yaml (even 1.34 MB argocd.yaml, zero upload)  ·  2 Click any row to trace its SVG Proof DAG  ·  3 Toggle Exempt (fork) below for sub-ms What-If simulation',
    hideGuideBtn: 'Hide',
    dropOverlayTitle: 'Drop Kubernetes YAML file to audit locally offline',
    bootErrorTitle: 'Runtime Boot Error',
    bootErrorBadge: 'boot error',
    presetSample: '5-Doc Sample',
    presetOmitted: 'Omitted-NS Demo',
    nsLabel: '-n',
    nsPlaceholder: 'default ns',
    nsApply: 'Apply',
    nsTitle: 'Default namespace for Role / RoleBinding manifests omitting metadata.namespace (matching kubectl apply -n)',
    btnExportSarif: 'SARIF',
    btnExportSarifTitle: 'Export findings as SARIF 2.1.0 JSON report',
    btnExportJson: 'JSON',
    btnExportJsonTitle: 'Export current audit session JSON',
    chooseFile: 'Import .yaml',
    sourcePrefix: 'Manifest',
    sourcePipeline: 'moonmark 0.36.3 → ShredSpec → latticelog',
    sourceNsTag: (ns) => (ns ? `-n ${ns}` : '-n (none)'),
    nsHintText: 'Some Role / RoleBinding documents omit metadata.namespace. Enter a target namespace in -n (e.g. argocd) to match kubectl apply -n.',
    nsHintApplyBtn: 'Set -n argocd',
    auditErrorTitle: 'Parse / Audit Error',
    kpiDocs: 'YAML Docs',
    kpiDocsSub: (rows) => `${rows} shredded rows`,
    kpiFindings: 'High-Risk Bindings',
    kpiFindingsSub: (base, crit) => `base ${base} · ${crit} crit/high`,
    kpiSubjects: 'Subjects at Risk',
    kpiSubjectsSub: (maxSev) => (maxSev > 0 ? `max severity ${maxSev}` : 'no high-risk subjects'),
    kpiTime: 'Eval Time',
    kpiTimeSub: (strata, iters) => `${strata} strata · ${iters} iters`,
    whatifBanner: (action, elapsed, baseN, curN, delta, exCount, parentOk) =>
      `[fork() ${action}] ${elapsed} · Findings ${baseN}→${curN} (${delta}) · ${exCount} SA exempt · parent_unchanged=${parentOk}`,
    btnResetWhatif: 'Reset',
    tabBindings: 'High-Risk Bindings',
    tabSubjects: 'Subject Max Risk',
    searchPlaceholder: 'Filter subject / role / resource…',
    colSubject: 'Subject',
    colBindingRole: 'Binding → Role',
    colRisk: 'Risk',
    colResourceVerb: 'Resource / Verb',
    colKind: 'Kind',
    colNamespace: 'Namespace',
    colMaxRisk: 'Max Risk (Max<Int>)',
    emptyBindings: 'No active high-risk RBAC bindings under current policy.',
    emptySubjects: 'No active high-risk subjects.',
    emptyFiltered: 'No matching rows',
    whatifTitle: 'What-If Simulator (Isolated Engine::fork())',
    whatifCount: (saCount, exCount) => `${saCount} SAs · ${exCount} exempt`,
    whatifFilterPlaceholder: 'Filter ServiceAccounts…',
    whatifEmpty: 'No ServiceAccount subjects available for What-If exemption.',
    btnExempt: 'Exempt (fork)',
    btnRestore: 'Restore',
    groupNotExemptable: 'Group (not SA)',
    badgeExempt: 'Exempt',
    badgeBaseSev: (sev) => `max ${sev}`,
    editorYamlTitle: 'Kubernetes YAML Input (multi-document --- supported)',
    editorRunBtn: 'Run Audit ⌘↵',
    editorRulesTitle: 'Underlying Lattice Datalog Policy (K8S_RBAC_RULES)',
    editorCopyRules: 'Copy Rules',
    editorCopied: 'Copied',
    editorOpenPlayground: 'Open Playground',
    statEval: (v) => `eval ${v}`,
    statFacts: (v) => `facts ${v}`,
    statIters: (v) => `iters ${v}`,
    statStrata: (v) => `strata ${v}`,
    statProofs: (v) => `proofs ${v}`,
    backendSwitchTitle: 'Switch Wasm-GC / minified JS ESM backend',
    backendSwitchFailed: (name) => `${name} (err)`,
    mobileTabResults: 'Findings',
    mobileTabDag: 'Proof DAG',
    mobileTabWhatif: 'What-If',
    mobileTabYaml: 'YAML Input',
    mobileTabRules: 'Datalog Rules',
    dagHeading: 'Proof DAG',
    dagMetaIdle: 'idle',
    dagMetaError: (code) => `error ${code}`,
    dagMetaNotFound: 'none',
    dagMetaNodes: (n, elapsed) => `${n} nodes · ${elapsed}`,
    dagTargetDefault: 'Select any row to trace its proof',
    dagEmptyDefault: 'Select any high-risk binding or subject on the left to inspect its Proof DAG.',
    dagEmptyNoRows: 'No active findings in the current view (all may be exempted by What-If).',
    dagEmptyNoNodes: 'No proof nodes available.',
    btnFocusRoot: 'Focus',
    btnFocusRootTitle: 'Focus on ROOT conclusion and immediate premises',
    btnZoomOutTitle: 'Zoom out',
    btnFit: 'Fit all',
    btnFitTitle: 'Zoom to fit full graph',
    btnZoomInTitle: 'Zoom in',
    btnExportSvg: 'SVG',
    btnExportSvgTitle: 'Download standalone SVG Proof DAG with inline styles',
    btnRawJson: 'JSON',
    btnSvgGraph: 'Graph',
    minimapTitle: 'Click or drag minimap to pan',
    inspectorNone: 'No node selected',
    inspectorNotFound: (id) => `Node #${id} not found`,
    rootTag: 'ROOT',
    svgRootSuffix: 'ROOT',
    insRelation: 'Relation',
    insKey: 'Key',
    insValue: 'Value',
    insEpoch: 'Epoch',
    insDerived: 'Derived',
    insRule: (id) => `Rule #${id}`,
    insPremises: 'Premises',
    insNegations: 'Negations',
    insAggregates: 'Aggregates',
    insJoinedVal: 'Joined',
    insInputs: 'Inputs',
    insPrevious: 'Previous',
    insTrigger: 'Trigger',
    insJoinedToWidened: 'Transition',
    insUpgradesDelay: 'Upgrades / k',
    insPriorWidened: 'Prior',
    insRhsBound: 'RHS Bound',
    insPriorToNarrowed: 'Transition',
    insNarrowStep: 'Step',
    insNegAtom: 'Negated',
    insReason: 'Reason',
    insStratumEpoch: 'Stratum / Epoch',
    insExpectedActual: 'Expected vs Actual',
    insStepText: (step) => `step #${step}`,
    insStratumEpochText: (s, e) => `L${s} · E${e}`,
    insAggDetail: (op, rel, grp, res, cnt) => `${op} over ${rel}[${grp}] → ${res} (${cnt} rows)`,
    summarizeNode: {
      EdbFact: (rel, key, val, epoch) =>
        val !== undefined
          ? `Ground fact ${rel}(${key}) = ${val} shredded from YAML at epoch ${epoch}.`
          : `Ground fact ${rel}(${key}) shredded from YAML at epoch ${epoch}.`,
      RuleDerivation: (rel, key, ruleId, pCnt, nCnt, aggCnt) => {
        const parts = [`Rule #${ruleId} derived ${rel}(${key}) from ${pCnt} premise(s)`];
        if (nCnt > 0) parts.push(`${nCnt} negation(s)`);
        if (aggCnt > 0) parts.push(`${aggCnt} aggregate(s)`);
        return `${parts.join(', ')}.`;
      },
      LatticeJoin: (rel, key, count, val) =>
        `Merged ${count} competing RBAC risk paths for ${rel}(${key}) via Max<Int> into ${val}.`,
      Widened: (rel, key, upgrades, k, joined, widened) =>
        `Widened after ${upgrades} updates (k=${k}): ${joined} → ${widened}.`,
      Narrowed: (rel, key, step, prior, narrowed) =>
        `Narrowing step #${step} tightened ${rel}(${key}): ${prior} → ${narrowed}.`,
      NegatedAbsence: (rel, pat, stratum, reason) =>
        `Confirmed not ${rel}(${pat}) at stratum ${stratum} (${reason || 'absent'}).`,
    },
  },
};
