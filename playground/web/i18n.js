// Zero-dependency bilingual (ZH / EN) dictionary, language detection,
// plain-language scenario guide cards, and 10-second DSL cheatsheet.

export const LANG_STORAGE_KEY = 'latticelog_playground_lang';
export const GUIDE_STORAGE_KEY = 'latticelog_playground_guide_hidden';

export const DOCS_URL = {
  zh: 'https://wehhew.github.io/latticelog/zh/',
  en: 'https://wehhew.github.io/latticelog/',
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
    // Ignore storage access errors (private browsing / strict CSP)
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
      // Default collapsed on first visit (Linear/Zed style); click `?` anytime to show.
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

// Concise single-language labels for the legend and node badges; full technical
// identifier and explanation live in the hover title tooltip & node inspector.
export const NODE_TYPE_META = {
  zh: {
    EdbFact: {
      short: '事实',
      legend: '事实',
      full: '原始事实',
      tip: 'EdbFact — 直接输入引擎的基础事实，不经规则推导',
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
      tip: 'LatticeJoin — 同一键收到多条路径候选值，按格规则自动合并',
    },
    Widened: {
      short: '放宽',
      legend: '放宽',
      full: '区间放宽',
      tip: 'Widened — 循环超过延迟阈值，放宽到安全上界以保证收敛',
    },
    Narrowed: {
      short: '收紧',
      legend: '收紧',
      full: '区间收紧',
      tip: 'Narrowed — 收敛后执行有界窄化，收紧至更精确边界',
    },
    NegatedAbsence: {
      short: '排除',
      legend: '排除',
      full: '未命中排除',
      tip: 'NegatedAbsence — 分层否定 not 成立，上一层确认该事实不存在',
    },
  },
  en: {
    EdbFact: {
      short: 'Fact',
      legend: 'Fact',
      full: 'Base Fact',
      tip: 'EdbFact — ground input fact loaded directly without firing a rule',
    },
    RuleDerivation: {
      short: 'Rule',
      legend: 'Rule',
      full: 'Rule Step',
      tip: 'RuleDerivation — derived by firing a Datalog rule from premises',
    },
    LatticeJoin: {
      short: 'Join',
      legend: 'Join',
      full: 'Lattice Merge',
      tip: 'LatticeJoin — multiple competing values merged by lattice join',
    },
    Widened: {
      short: 'Widen',
      legend: 'Widen',
      full: 'Widened Interval',
      tip: 'Widened — loop jumped to a safe threshold bound to terminate',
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
      full: 'Negated Absence',
      tip: 'NegatedAbsence — stratified negation satisfied by absence in prior stratum',
    },
  },
};

export const SCENARIO_CARDS = {
  zh: {
    'audit-npm': {
      badge: 'npm Lockfile',
      title: '生产依赖 CVE 与强传染协议审计',
      what: '过滤 devDependencies，在含环图中计算最短跳数（Min<Int>）与传递协议集合（SetUnion）。',
      tryNext: '点任意行追踪右侧因果图；在下方 What-If 断边或勾 VEX 豁免看即时重算。',
    },
    'audit-cdx': {
      badge: 'CycloneDX 1.5',
      title: 'SBOM 漏洞与 AGPL 传递传染分析',
      what: '浏览器内直拆 CycloneDX 1.5 JSON，跨循环依赖识别 Critical/High CVE 与 AGPL-3.0-only。',
      tryNext: '切换「协议风险」对比许可并集，或在 What-If 中注入自定义 CVE。',
    },
    'audit-520': {
      badge: '524 包压力样本',
      title: '真实规模多跳图毫秒级全图求解',
      what: '在 524 个依赖包上纯本地完成可达性、最短跳数、许可并集与漏洞传播。',
      tryNext: '筛选高危包点开 Proof DAG，或筛选依赖边体验增量 retract。',
    },
    'audit-custom': {
      badge: '本地文件',
      title: '离线分析你导入的 JSON 清单',
      what: '全程内存解析、零上传；自动过滤开发依赖并追踪可达 CVE 与强传染协议。',
      tryNext: '点任意结果行查看因果链，或通过断边/注入 CVE 模拟修复方案。',
    },
    sbom: {
      badge: 'SBOM 规则',
      title: '30 行声明式规则实现带环供应链审计',
      what: '结合 Min<Int>、SetUnion 与分层 not VexExempt，在 auth <-> session 环上自动收敛。',
      tryNext: '点 VulnImpact 第 1 行看粉色排除节点，或注释掉 VexExempt 重跑。',
    },
    guard: {
      badge: 'Agent 护栏',
      title: '拦截 2 跳软链逃逸与发布包爆破半径',
      what: '覆盖静态前缀拦不住的 2 跳软链读密钥（LinkHops）与反向依赖波及 public-cli（PkgHops）。',
      tryNext: '点 DenyReason 第 1/2 行追踪多跳证据链，或切到 LinkHops / PkgHops。',
    },
    rbac: {
      badge: '企业 RBAC',
      title: '角色继承 + 显式拒绝优先 + 聚合统计',
      what: '传递继承权限并用分层 not 保证 ExplicitDeny 优先，配合 agg count() 汇总。',
      tryNext: '点 Allowed 看否定依据，或切 BlockedByDeny 看 bob 为何被拒。',
    },
    mesh: {
      badge: '微服务网格',
      title: '带环调用链最短延迟与 SLA 告警',
      what: '在含环服务拓扑上用 Min<Int> 选取最快路由，标记超过 80 ms 的 SlaBreach。',
      tryNext: '点 MinLatency 或 SlaBreach 观察紫色多路合并节点。',
    },
    ssa: {
      badge: 'SSA 与区间',
      title: 'Flat<Int> 常量传播与循环区间加宽收紧',
      what: 'flat_mul(Top, 0) 吸收回 0；循环计数器先放宽至 [0, 128] 再窄化回 [0, 100]。',
      tryNext: '把 Narrowing 从 4 改为 0 重跑，对比右侧绿色收紧节点变化。',
    },
    e006: {
      badge: 'E006 静态拦截',
      title: '编译期拒绝非单调同层格读取',
      what: '在 Min<Int> 同层递归里写 d == 1 会破坏合流性，被静态检查直接拦截。',
      tryNext: '点下方诊断卡片跳转至高亮错误行；将其移至下游分层即可通过。',
    },
    'audit-rules': {
      badge: '审计源码',
      title: 'Lockfile / SBOM 审计器底层 Datalog',
      what: '此处为审计模式真实执行的完整策略规则。',
      tryNext: '在末尾追加事实后按 ⌘↵ 测试自定义策略。',
    },
    shared: {
      badge: '分享片段',
      title: '通过 #code= 链接加载的自定义 Datalog',
      what: '链接参数已在浏览器本地离线解压并还原，全程零服务端上报。',
      tryNext: '直接修改规则重跑，或点击「复制 TS」一键迁入 @latticelog/core。',
    },
  },
  en: {
    'audit-npm': {
      badge: 'npm Lockfile',
      title: 'Production CVE & copyleft contagion audit',
      what: 'Filters devDependencies, computes shortest hops (Min<Int>) across cycles and license unions (SetUnion).',
      tryNext: 'Click any row to trace its Proof DAG, or break edges / toggle VEX below.',
    },
    'audit-cdx': {
      badge: 'CycloneDX 1.5',
      title: 'SBOM CVE & AGPL contagion analysis',
      what: 'Shreds CycloneDX 1.5 JSON in-browser across cyclic graphs for CVEs and AGPL-3.0-only.',
      tryNext: 'Switch to License Risks or inject a custom CVE under What-If.',
    },
    'audit-520': {
      badge: '524-Pkg Stress',
      title: 'Full-graph multi-hop audit across 524 packages',
      what: 'Computes reachability, hops, license unions, and CVE propagation offline in milliseconds.',
      tryNext: 'Filter a package to trace its DAG, or retract an edge for incremental diffing.',
    },
    'audit-custom': {
      badge: 'Local File',
      title: 'Offline audit of your local JSON manifest',
      what: 'Parsed purely in memory with zero uploads; separates dev vs prod dependencies.',
      tryNext: 'Click any row to inspect proof nodes or simulate repairs below.',
    },
    sbom: {
      badge: 'SBOM Rules',
      title: 'Cyclic supply-chain audit in ~30 lines',
      what: 'Combines Min<Int>, SetUnion, and stratified not VexExempt across an auth <-> session cycle.',
      tryNext: 'Select row 1 of VulnImpact or comment out VexExempt and re-run.',
    },
    guard: {
      badge: 'Agent Guard',
      title: '2-hop symlink escape & release blast radius',
      what: 'Catches indirect secret access (LinkHops) and reverse dependency impact on public-cli (PkgHops).',
      tryNext: 'Click DenyReason rows to trace multi-hop chains, or open LinkHops / PkgHops.',
    },
    rbac: {
      badge: 'Enterprise RBAC',
      title: 'Role inheritance + explicit deny + counts',
      what: 'Transitive hierarchy with stratified not ExplicitDeny and agg count().',
      tryNext: 'Inspect Allowed for absence witnesses or BlockedByDeny for Bob.',
    },
    mesh: {
      badge: 'Service Mesh',
      title: 'Cyclic shortest latency & SLA breaches',
      what: 'Min<Int> picks fastest routes across cycles and flags >80 ms SlaBreach tuples.',
      tryNext: 'Inspect MinLatency or SlaBreach to see purple Join nodes.',
    },
    ssa: {
      badge: 'SSA + Intervals',
      title: 'Flat<Int> constants & threshold widening/narrowing',
      what: 'flat_mul(Top, 0) absorbs to 0; loop counter widens to [0, 128] then narrows to [0, 100].',
      tryNext: 'Set Narrowing from 4 to 0 and re-run to watch the green Narrow node toggle.',
    },
    e006: {
      badge: 'E006 Check',
      title: 'Static rejection of non-monotone cycle reads',
      what: 'Checking d == 1 inside a Min<Int> recursive stratum breaks confluence and is caught statically.',
      tryNext: 'Click the diagnostic to jump to the highlighted line; move the filter to a higher stratum.',
    },
    'audit-rules': {
      badge: 'Live Rules',
      title: 'Datalog policy powering SBOM Audit mode',
      what: 'The exact rules evaluated behind the Auditor tab.',
      tryNext: 'Append facts at the bottom and press ⌘↵ to test live.',
    },
    shared: {
      badge: 'Shared Link',
      title: 'Custom Datalog hydrated from #code= URL hash',
      what: 'Decompressed locally in your browser with zero server round-trips.',
      tryNext: 'Edit and re-run, or click Copy TS to drop directly into @latticelog/core.',
    },
  },
};

export const DSL_CHEATSHEET = {
  zh: {
    summary: '语法速查（4 条核心结构）',
    items: [
      { code: 'rel Edge(a: Str, b: Str).', desc: '普通表：存离散关系元组，自动去重。' },
      { code: 'lat Dist(n: Str; d: Min<Int>).', desc: '格表：分号后为格值列，遇多路径或环路自动合并。' },
      { code: 'Head(...) :- Body1(...), Body2(...).', desc: '规则：右侧条件全部成立时自动推出左侧。' },
      { code: 'not VexExempt(p, c)', desc: '分层排除：确认上一层该事实不存在时成立。' },
    ],
  },
  en: {
    summary: 'Syntax cheatsheet (4 constructs)',
    items: [
      { code: 'rel Edge(a: Str, b: Str).', desc: 'Plain relation storing deduplicated tuples.' },
      { code: 'lat Dist(n: Str; d: Min<Int>).', desc: 'Lattice table merging values after ; across cycles.' },
      { code: 'Head(...) :- Body1(...), Body2(...).', desc: 'Rule deriving left head when all right premises hold.' },
      { code: 'not VexExempt(p, c)', desc: 'Stratified negation satisfied when absent in prior stratum.' },
    ],
  },
};

export const I18N = {
  zh: {
    pageTitle: 'latticelog — 离线 SBOM 审计与 Lattice Datalog 工作台',
    offlinePill: '离线',
    offlineTitle: '100% 浏览器本地离线运行 · 零上传',
    backendLabel: (name) => name,
    backendSwitchTitle: '切换 Wasm-GC / 压缩 JS ESM 后端',
    backendSwitchFailed: (name) => `${name} (失败)`,
    loading: '加载中…',
    bootErrorTitle: '运行时启动失败',
    bootErrorBadge: '启动错误',
    navDocs: '文档',
    navNpm: 'npm',
    navNpmTitle: 'npm 零依赖 JS/TS SDK (@latticelog/core)',
    navGithub: 'GitHub',
    navMcp: 'MCP',
    guideRestoreBtn: '?',
    guideRestoreTitle: '展开或收起上手引导',
    onboardingText: '1 选场景或拖入 JSON（零上传）  ·  2 点结果行查看证明图  ·  3 断边 / VEX / 改规则即时重算',
    hideGuideBtn: '收起',
    modeAudit: 'SBOM 审计',
    modePlayground: '演练场',
    statEval: (v) => `求解 ${v}`,
    statFacts: (v) => `事实 ${v}`,
    statIters: (v) => `迭代 ${v}`,
    statStrata: (v) => `分层 ${v}`,
    statProofs: (v) => `证明 ${v}`,
    dropzoneTitlePrefix: '拖入 ',
    dropzoneTitleMid: ' 或 CycloneDX JSON',
    dropzoneDefaultHint: '纯浏览器本地解析 · 零网络上传',
    dropOverlayTitle: '松开以在本地离线审计此 JSON 文件',
    chooseFile: '导入 JSON',
    btnSampleNpm: 'npm 样本',
    btnSampleCdx: 'CycloneDX',
    btnSample520: '524 包',
    btnInspectRules: '查看规则',
    btnInspectRulesTitle: '在演练场中查看并编辑审计规则',
    auditErrorTitle: '审计错误',
    auditUnknownError: '未知审计错误',
    auditNeedDoc: '请先加载有效的 package-lock.json 或 CycloneDX SBOM 后再注入 CVE。',
    auditNeedDocSarif: '请先加载有效的 package-lock.json 或 CycloneDX SBOM 后再导出 SARIF 报告。',
    loadedSource: (name, fmt, root) => ({
      prefix: '',
      name,
      mid1: ' · ',
      fmt,
      mid2: root && !String(name).includes(String(root).split('@')[0]) ? ' · ' : '',
      root: root && !String(name).includes(String(root).split('@')[0]) ? root : '',
    }),
    sampleNpmName: 'fintech-checkout',
    sampleCdxName: 'payment-api (CDX 1.5)',
    sample520Name: 'npm-lock-520pkgs (524)',
    sample520Failed: (msg) => `加载 524 包样本失败: ${msg}`,
    kpiProd: '可达包',
    kpiProdSub: (total, dev) => `/ ${total} 总计 · ${dev} dev`,
    kpiProdSubInit: 'dev 已过滤',
    kpiVuln: '漏洞影响',
    kpiVulnSub: (n) => `${n} 个生效 CVE`,
    kpiVulnSubInit: '传递生产路径',
    kpiLic: '协议冲突',
    kpiLicSub: (n) => `${n} 个强传染包`,
    kpiLicSubInit: 'Copyleft 风险',
    kpiTime: '求解耗时',
    kpiTimeSub: (strata, iters) => `${strata} 层 · ${iters} 轮`,
    kpiTimeSubInit: '—',
    btnResetWhatif: '重置',
    whatifBanner: (action, elapsed, strata, bV, v, dV, bL, l, dL, bP, p, dP) =>
      `[${action}] ${elapsed} · CVE ${bV}→${v} (${dV}) · 协议 ${bL}→${l} (${dL}) · 可达包 ${bP}→${p} (${dP})`,
    tabVuln: 'CVE 影响',
    tabLic: '协议风险',
    tabHops: '生产跳数',
    tabTranslic: '传递协议',
    auditSearchPlaceholder: '筛选…',
    auditClickHintPrefix: '点击任意行调用 ',
    auditClickHintSuffix: ' 追踪因果链',
    colImpactedPkg: '受影响包',
    colVulnOrigin: '漏洞来源',
    colCve: 'CVE',
    colSeverity: '等级',
    colKind: '类型',
    colPackage: '包名',
    colDetail: '说明',
    colCopyleftLic: '传染协议',
    colProdPkg: '生产包',
    colShortestHops: '最短跳数',
    colTransLicSet: '传递许可证集合',
    badgeRoot: 'ROOT',
    emptyVuln: '当前生产依赖图中无生效 CVE 影响。',
    emptyLic: '当前生产依赖图中无强传染许可证风险。',
    emptyRows: '无匹配结果',
    detailPermissiveRoot: (lic) => `宽松根协议 (${lic})`,
    detailTransitiveCopyleft: '传递强传染',
    hopsUnit: (n) => `${n} 跳`,
    whatifTitlePrefix: 'What-If 修复推演',
    whatifTitleMid: '',
    whatifTitleSuffix: '',
    whatifTabEdges: '依赖边',
    whatifTabVex: 'VEX 与自定义 CVE',
    edgeFilterPlaceholder: '筛选依赖边…',
    edgeCount: (n, capped) => `${n} 条边${capped ? ' · 前 80' : ''}`,
    edgeImpactCve: (n) => `${n} CVE`,
    edgeImpactLic: 'GPL',
    btnBreakEdge: '断开',
    btnRestoreEdge: '恢复',
    noCvesYet: '暂无 CVE，可在下方添加。',
    vexOnPkg: '位于',
    badgeVexExempt: '已豁免',
    badgeActive: '生效',
    cvePkgPlaceholder: 'pkg@ver (如 jwt-lite@1.2.0)',
    cveIdPlaceholder: 'CVE-2026-9999',
    cveSumPlaceholder: '说明',
    cveSumDefault: '自定义漏洞公告',
    btnAddCve: '添加 CVE',
    presetsTitle: '预设',
    presetLabels: {
      sbom: 'SBOM 审计',
      guard: 'Agent 护栏',
      rbac: '企业 RBAC',
      mesh: '微服务网格',
      ssa: 'SSA 区间',
    },
    btnInjectE006: 'E006 示例',
    pgProvLabel: '溯源',
    pgNarrowLabel: '窄化',
    pgThreshLabel: '阈值',
    pgTimeoutLabel: '超时',
    pgTimeoutOff: '不限',
    btnShareLink: '复制分享链接',
    btnShareLinkTitle: '压缩当前程序为 #code= 离线分享链接并复制',
    btnShareCopied: '已复制链接',
    btnShareFailed: '复制失败',
    btnCopyTs: '复制 TS',
    btnCopyTsTitle: '复制可运行的 @latticelog/core TypeScript 代码',
    btnCopyTsCopied: '已复制 TS',
    btnCancelRun: '取消',
    btnCancelRunTitle: '终止当前 Worker 求解并重建干净实例',
    btnExportSarif: '导出 SARIF',
    btnExportSarifTitle: '导出标准 SARIF 2.1.0 审计报告 JSON',
    btnExportSvg: 'SVG',
    btnExportSvgTitle: '下载独立内联样式 SVG 因果证明图',
    statusRunning: 'Worker 求解中…',
    btnPgRun: '运行',
    pgDiagTitle: (code) => `诊断 ${code}`,
    pgDiagDefault: '诊断',
    btnJumpLine: (line) => `定位第 ${line} 行`,
    pgQueryTitlePrefix: '按关系名查询',
    pgQueryTitleMid: '',
    pgQueryTitleSuffix: '',
    pgRelPlaceholder: '例如 DenyReason（可试拼错 Allowd）',
    btnPgQueryRel: '查询',
    pgQueryOk: (rel, n) => `${rel} · ${n} 行：`,
    pgQueryNeedRun: '请先成功运行一段无报错的 Datalog 程序后再查询关系。',
    pgDerivedTitle: '结果表',
    relGroupOutput: '结论',
    relGroupDerived: '推导',
    relGroupInput: '输入',
    colLatticeSuffix: ' · 格值',
    zeroRows: '0 行',
    dagHeading: '因果证明图',
    dagMetaIdle: '空闲',
    dagMetaError: (code) => `错误 ${code}`,
    dagMetaDiagError: (code) => `校验失败 ${code}`,
    dagMetaNotFound: '无证明',
    dagMetaNodes: (n, elapsed) => `${n} 节点 · ${elapsed}`,
    dagTargetDefault: '选择任意结果行查看因果链',
    dagTargetDiagError: (code) => `规则未通过校验（${code}），已清空旧证明图。`,
    dagTargetAbsent: (rel, keyStr) => `${rel}(${keyStr}) — 元组不存在或未开启溯源`,
    dagEmptyDefault: '点击任意结果行查看因果证明图。',
    dagEmptyNoRows: '当前视图无匹配结果行。',
    dagEmptyDiagError: (code) =>
      code === 'E006'
        ? '规则校验未通过（E006）\n同层递归内禁止对格值做非单调过滤（如 ==），修复诊断后重新运行。'
        : `规则校验未通过（${code}）\n修复左侧诊断报错后重新运行。`,
    dagEmptyAbsent: '未找到该元组，或本次运行未开启溯源证明。',
    dagEmptyNoNodes: '无可用证明节点。',
    btnFocusRoot: '聚焦',
    btnFocusRootTitle: '聚焦最终结论与邻近前提',
    btnZoomOutTitle: '缩小',
    btnFit: '全图',
    btnFitTitle: '缩放至完整拓扑',
    btnZoomInTitle: '放大',
    btnRawJson: 'JSON',
    btnSvgGraph: '图',
    minimapTitle: '点击或拖拽缩略图平移画布',
    inspectorDefault: '点击图中节点查看推导详情。',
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
    mobileTabResults: '结果',
    mobileTabEditor: '代码',
    mobileTabDag: '证明图',
    mobileTabWhatif: 'What-If',
    summarizeNode: {
      EdbFact: (rel, key, val, epoch) =>
        val !== undefined
          ? `直接输入 ${rel}(${key}) = ${val}（第 ${epoch} 轮），无规则推导。`
          : `直接输入基础事实 ${rel}(${key})（第 ${epoch} 轮）。`,
      RuleDerivation: (rel, key, ruleId, pCnt, nCnt, aggCnt) => {
        const parts = [`规则 #${ruleId} 推导出 ${rel}(${key})，依赖 ${pCnt} 条前提`];
        if (nCnt > 0) parts.push(`${nCnt} 条否定排除`);
        if (aggCnt > 0) parts.push(`${aggCnt} 项聚合`);
        return `${parts.join('、')}。`;
      },
      LatticeJoin: (rel, key, count, val) =>
        `${rel}(${key}) 收到 ${count} 条候选值，按格合并为 ${val}。`,
      Widened: (rel, key, upgrades, k, joined, widened) =>
        `循环更新 ${upgrades} 次（k=${k}），从 ${joined} 放宽至 ${widened}。`,
      Narrowed: (rel, key, step, prior, narrowed) =>
        `第 ${step} 步有界窄化将 ${rel}(${key}) 从 ${prior} 收紧至 ${narrowed}。`,
      NegatedAbsence: (rel, pat, stratum, reason) =>
        `第 ${stratum} 层确认 not ${rel}(${pat}) 成立（${reason || 'absent'}）。`,
    },
  },
  en: {
    pageTitle: 'latticelog — Offline SBOM Auditor & Lattice Datalog Workbench',
    offlinePill: 'Offline',
    offlineTitle: '100% browser-local execution · Zero upload',
    backendLabel: (name) => name,
    backendSwitchTitle: 'Switch Wasm-GC / minified JS ESM backend',
    backendSwitchFailed: (name) => `${name} (err)`,
    loading: 'loading…',
    bootErrorTitle: 'Runtime Boot Error',
    bootErrorBadge: 'boot error',
    navDocs: 'Docs',
    navNpm: 'npm',
    navNpmTitle: 'Zero-dep JS/TS SDK (@latticelog/core) on npm',
    navGithub: 'GitHub',
    navMcp: 'MCP',
    guideRestoreBtn: '?',
    guideRestoreTitle: 'Toggle quickstart guide',
    onboardingText: '1 Pick scenario or drop JSON (zero upload)  ·  2 Select any row to inspect Proof DAG  ·  3 Break edges, toggle VEX, or edit rules',
    hideGuideBtn: 'Hide',
    modeAudit: 'SBOM Audit',
    modePlayground: 'Playground',
    statEval: (v) => `eval ${v}`,
    statFacts: (v) => `facts ${v}`,
    statIters: (v) => `iters ${v}`,
    statStrata: (v) => `strata ${v}`,
    statProofs: (v) => `proofs ${v}`,
    dropzoneTitlePrefix: 'Drop ',
    dropzoneTitleMid: ' or CycloneDX JSON',
    dropzoneDefaultHint: 'In-browser evaluation · zero uploads',
    dropOverlayTitle: 'Drop JSON file to audit locally offline',
    chooseFile: 'Import JSON',
    btnSampleNpm: 'npm sample',
    btnSampleCdx: 'CycloneDX',
    btnSample520: '524-pkg',
    btnInspectRules: 'Rules',
    btnInspectRulesTitle: 'Inspect and edit underlying Datalog rules',
    auditErrorTitle: 'Audit Error',
    auditUnknownError: 'Unknown audit error',
    auditNeedDoc: 'Load a valid package-lock.json or CycloneDX SBOM before adding a custom CVE.',
    auditNeedDocSarif: 'Load a valid package-lock.json or CycloneDX SBOM before exporting SARIF.',
    loadedSource: (name, fmt, root) => ({
      prefix: '',
      name,
      mid1: ' · ',
      fmt,
      mid2: root && !String(name).includes(String(root).split('@')[0]) ? ' · ' : '',
      root: root && !String(name).includes(String(root).split('@')[0]) ? root : '',
    }),
    sampleNpmName: 'fintech-checkout',
    sampleCdxName: 'payment-api (CDX 1.5)',
    sample520Name: 'npm-lock-520pkgs (524)',
    sample520Failed: (msg) => `Failed to load 524-pkg sample: ${msg}`,
    kpiProd: 'Reachable',
    kpiProdSub: (total, dev) => `/ ${total} total · ${dev} dev`,
    kpiProdSubInit: 'dev filtered',
    kpiVuln: 'CVE Impacts',
    kpiVulnSub: (n) => `${n} active ${n === 1 ? 'CVE' : 'CVEs'}`,
    kpiVulnSubInit: 'prod paths',
    kpiLic: 'Lic Conflicts',
    kpiLicSub: (n) => `${n} copyleft ${n === 1 ? 'hit' : 'hits'}`,
    kpiLicSubInit: 'copyleft risk',
    kpiTime: 'Eval Time',
    kpiTimeSub: (strata, iters) => `${strata} strata · ${iters} iters`,
    kpiTimeSubInit: '—',
    btnResetWhatif: 'Reset',
    whatifBanner: (action, elapsed, strata, bV, v, dV, bL, l, dL, bP, p, dP) =>
      `[${action}] ${elapsed} · CVE ${bV}→${v} (${dV}) · Lic ${bL}→${l} (${dL}) · Pkgs ${bP}→${p} (${dP})`,
    tabVuln: 'CVE Impacts',
    tabLic: 'License Risks',
    tabHops: 'Prod Hops',
    tabTranslic: 'Transitive Lic',
    auditSearchPlaceholder: 'Filter…',
    auditClickHintPrefix: 'Select a row to run ',
    auditClickHintSuffix: '',
    colImpactedPkg: 'Package',
    colVulnOrigin: 'Origin',
    colCve: 'CVE',
    colSeverity: 'Severity',
    colKind: 'Kind',
    colPackage: 'Package',
    colDetail: 'Detail',
    colCopyleftLic: 'License',
    colProdPkg: 'Package',
    colShortestHops: 'Min Hops',
    colTransLicSet: 'Transitive Licenses',
    badgeRoot: 'ROOT',
    emptyVuln: 'No active production CVE impacts.',
    emptyLic: 'No strong copyleft license risks in production graph.',
    emptyRows: 'No matching rows',
    detailPermissiveRoot: (lic) => `Permissive root (${lic})`,
    detailTransitiveCopyleft: 'Transitive copyleft',
    hopsUnit: (n) => `${n} hop${Number(n) === 1 ? '' : 's'}`,
    whatifTitlePrefix: 'What-If Simulator',
    whatifTitleMid: '',
    whatifTitleSuffix: '',
    whatifTabEdges: 'Edges',
    whatifTabVex: 'VEX & Custom CVE',
    edgeFilterPlaceholder: 'Filter edges…',
    edgeCount: (n, capped) => `${n} ${n === 1 ? 'edge' : 'edges'}${capped ? ' · top 80' : ''}`,
    edgeImpactCve: (n) => `${n} CVE`,
    edgeImpactLic: 'GPL',
    btnBreakEdge: 'Break',
    btnRestoreEdge: 'Restore',
    noCvesYet: 'No CVEs registered yet. Add one below.',
    vexOnPkg: 'on',
    badgeVexExempt: 'Exempt',
    badgeActive: 'Active',
    cvePkgPlaceholder: 'pkg@ver (e.g. jwt-lite@1.2.0)',
    cveIdPlaceholder: 'CVE-2026-9999',
    cveSumPlaceholder: 'Summary',
    cveSumDefault: 'Custom advisory',
    btnAddCve: 'Add CVE',
    presetsTitle: 'Presets',
    presetLabels: {
      sbom: 'SBOM Audit',
      guard: 'Agent Guard',
      rbac: 'RBAC',
      mesh: 'Service Mesh',
      ssa: 'SSA Intervals',
    },
    btnInjectE006: 'E006 Demo',
    pgProvLabel: 'Proofs',
    pgNarrowLabel: 'Narrow',
    pgThreshLabel: 'Thresholds',
    pgTimeoutLabel: 'Timeout',
    pgTimeoutOff: 'Off',
    btnShareLink: 'Share Link',
    btnShareLinkTitle: 'Copy compressed #code= offline share link',
    btnShareCopied: 'Link Copied',
    btnShareFailed: 'Copy Failed',
    btnCopyTs: 'Copy TS',
    btnCopyTsTitle: 'Copy runnable @latticelog/core TypeScript snippet',
    btnCopyTsCopied: 'TS Copied',
    btnCancelRun: 'Cancel',
    btnCancelRunTitle: 'Terminate running Worker and respawn cleanly',
    btnExportSarif: 'Export SARIF',
    btnExportSarifTitle: 'Export findings as SARIF 2.1.0 JSON report',
    btnExportSvg: 'SVG',
    btnExportSvgTitle: 'Download standalone SVG Proof DAG with inline styles',
    statusRunning: 'Worker evaluating…',
    btnPgRun: 'Run',
    pgDiagTitle: (code) => `Diagnostic ${code}`,
    pgDiagDefault: 'Diagnostic',
    btnJumpLine: (line) => `Jump to line ${line}`,
    pgQueryTitlePrefix: 'Query relation',
    pgQueryTitleMid: '',
    pgQueryTitleSuffix: '',
    pgRelPlaceholder: 'e.g. DenyReason (try typo Allowd)',
    btnPgQueryRel: 'Query',
    pgQueryOk: (rel, n) => `${rel} · ${n} ${n === 1 ? 'row' : 'rows'}:`,
    pgQueryNeedRun: 'Run a valid Datalog program before querying relations.',
    pgDerivedTitle: 'Relations',
    relGroupOutput: 'Conclusions',
    relGroupDerived: 'Derived',
    relGroupInput: 'Inputs',
    colLatticeSuffix: ' · lat',
    zeroRows: '0 rows',
    dagHeading: 'Proof DAG',
    dagMetaIdle: 'idle',
    dagMetaError: (code) => `error ${code}`,
    dagMetaDiagError: (code) => `check ${code}`,
    dagMetaNotFound: 'none',
    dagMetaNodes: (n, elapsed) => `${n} nodes · ${elapsed}`,
    dagTargetDefault: 'Select any row to trace its proof',
    dagTargetDiagError: (code) => `Check halted (${code}) — stale DAG cleared.`,
    dagTargetAbsent: (rel, keyStr) => `${rel}(${keyStr}) — absent or proofs disabled`,
    dagEmptyDefault: 'Select a row to inspect its Proof DAG.',
    dagEmptyNoRows: 'No rows in the current view.',
    dagEmptyDiagError: (code) =>
      code === 'E006'
        ? 'Check failed (E006)\nNon-monotone lattice filter (e.g. ==) is forbidden inside a recursive stratum.'
        : `Check failed (${code})\nFix the diagnostic on the left and re-run.`,
    dagEmptyAbsent: 'Tuple not found or provenance was disabled for this run.',
    dagEmptyNoNodes: 'No proof nodes available.',
    btnFocusRoot: 'Focus',
    btnFocusRootTitle: 'Focus on ROOT conclusion and immediate premises',
    btnZoomOutTitle: 'Zoom out',
    btnFit: 'Fit all',
    btnFitTitle: 'Zoom to fit full graph',
    btnZoomInTitle: 'Zoom in',
    btnRawJson: 'JSON',
    btnSvgGraph: 'Graph',
    minimapTitle: 'Click or drag minimap to pan',
    inspectorDefault: 'Select a node to inspect derivation details.',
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
    mobileTabResults: 'Results',
    mobileTabEditor: 'Code',
    mobileTabDag: 'Proof DAG',
    mobileTabWhatif: 'What-If',
    summarizeNode: {
      EdbFact: (rel, key, val, epoch) =>
        val !== undefined
          ? `Ground fact ${rel}(${key}) = ${val} loaded at epoch ${epoch}.`
          : `Ground fact ${rel}(${key}) loaded at epoch ${epoch}.`,
      RuleDerivation: (rel, key, ruleId, pCnt, nCnt, aggCnt) => {
        const parts = [`Rule #${ruleId} derived ${rel}(${key}) from ${pCnt} premise(s)`];
        if (nCnt > 0) parts.push(`${nCnt} negation(s)`);
        if (aggCnt > 0) parts.push(`${aggCnt} aggregate(s)`);
        return `${parts.join(', ')}.`;
      },
      LatticeJoin: (rel, key, count, val) =>
        `Merged ${count} candidate values for ${rel}(${key}) into ${val}.`,
      Widened: (rel, key, upgrades, k, joined, widened) =>
        `Widened after ${upgrades} updates (k=${k}): ${joined} → ${widened}.`,
      Narrowed: (rel, key, step, prior, narrowed) =>
        `Narrowing step #${step} tightened ${rel}(${key}): ${prior} → ${narrowed}.`,
      NegatedAbsence: (rel, pat, stratum, reason) =>
        `Confirmed not ${rel}(${pat}) at stratum ${stratum} (${reason || 'absent'}).`,
    },
  },
};
