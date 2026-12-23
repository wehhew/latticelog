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
      return localStorage.getItem(GUIDE_STORAGE_KEY) === '1';
    }
  } catch {
    // Ignore storage access errors
  }
  return false;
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

export const NODE_TYPE_META = {
  zh: {
    EdbFact: {
      short: '原始事实',
      legend: '原始事实 (EdbFact)',
      tip: '直接输入引擎的基础事实（不经规则推导）',
    },
    RuleDerivation: {
      short: '规则推导',
      legend: '规则推导 (RuleDerivation)',
      tip: '由一条 Datalog 规则根据前置事实推导得出',
    },
    LatticeJoin: {
      short: '多路合并',
      legend: '多路合并 (LatticeJoin)',
      tip: '同一键收到多条路径的值，按格规则自动合并（如取最小值或并集）',
    },
    Widened: {
      short: '区间放宽',
      legend: '区间放宽 (Widened)',
      tip: '循环迭代超过阈值延迟，先放宽到安全上界以保证有限步收敛',
    },
    Narrowed: {
      short: '区间收紧',
      legend: '区间收紧 (Narrowed)',
      tip: '收敛后执行有界窄化，把放宽区间重新收紧到更精确边界',
    },
    NegatedAbsence: {
      short: '未命中排除',
      legend: '未命中排除 (NegatedAbsence)',
      tip: '分层否定 not 成立：上一层算完确认该事实不存在',
    },
  },
  en: {
    EdbFact: {
      short: 'Base Fact',
      legend: 'Base Fact (EdbFact)',
      tip: 'Ground input fact loaded directly into the engine without firing a rule',
    },
    RuleDerivation: {
      short: 'Rule Step',
      legend: 'Rule Step (RuleDerivation)',
      tip: 'Derived by firing a Datalog rule from its premise facts',
    },
    LatticeJoin: {
      short: 'Lattice Merge',
      legend: 'Lattice Merge (LatticeJoin)',
      tip: 'Multiple competing values for the same key merged automatically by lattice join',
    },
    Widened: {
      short: 'Widened',
      legend: 'Widened',
      tip: 'Loop widening jumped to a safe threshold bound to guarantee termination',
    },
    Narrowed: {
      short: 'Narrowed',
      legend: 'Narrowed',
      tip: 'Bounded narrowing tightened a widened interval back to a sharper bound',
    },
    NegatedAbsence: {
      short: 'Absent (not)',
      legend: 'Absent (not)',
      tip: 'Stratified negation satisfied because the matching fact was absent in an earlier stratum',
    },
  },
};

export const SCENARIO_CARDS = {
  zh: {
    'audit-npm': {
      badge: '场景引导 · npm Lockfile 审计',
      title: '排查生产依赖漏洞、传递强传染协议与循环依赖',
      what: '真实风险：过滤掉仅开发期使用的 devDependencies，在含环依赖图中自动算最短生产跳数（Min<Int>）、合并传递许可证集合（SetUnion），精准标出影响根项目的 CVE 与 GPL-3.0-only 传染链。',
      tryNext: '建议点击：点击左侧「CVE 影响」或「协议风险」任意行查看右侧因果证明图；也可在下方 What-If 面板断开某条依赖边或勾选 VEX 豁免，毫秒级观察风险变化。',
    },
    'audit-cdx': {
      badge: '场景引导 · CycloneDX 1.5 SBOM',
      title: '解析标准 CycloneDX SBOM 漏洞与 AGPL 传染风险',
      what: '真实风险：直接对 CycloneDX 1.5 JSON 拆表建图，识别跨循环依赖到达应用根组件的 Critical/High CVE 以及 AGPL-3.0-only 强传染许可。',
      tryNext: '建议点击：切换「协议风险」或「传递协议集合」标签页对比每个组件的完整许可并集，再试着在 What-If 中新增一条自定义 CVE。',
    },
    'audit-520': {
      badge: '场景引导 · 524 包压力样本',
      title: '中等规模真实 Lockfile 毫秒级全图求解与增量修复',
      what: '真实风险：在 524 个依赖包组成的真实多跳图中一次性完成生产可达性、最短跳数、许可并集与漏洞传递传播，全程 100% 浏览器本地零上传。',
      tryNext: '建议点击：用表格筛选框定位高危包并点开右侧 Proof DAG，再到下方输入包名筛选依赖边，点击「断边 (retract)」体验增量重算速度。',
    },
    'audit-custom': {
      badge: '场景引导 · 本地文件离线审计',
      title: '正在本地浏览器离线分析你拖入的 JSON 清单',
      what: '真实风险：文件全程仅在本地内存解析，零网络上传；引擎自动区分开发依赖与生产依赖，并追踪可达 CVE 与强传染协议。',
      tryNext: '建议点击：点击左侧任意告警行展开右侧因果证明图，或在下方 What-If 区域手工注入自定义 CVE / 尝试断边模拟升级修复。',
    },
    sbom: {
      badge: '预设引导 · SBOM 供应链规则',
      title: '用 30 行声明式规则写出带环 SBOM 漏洞与协议审计',
      what: '真实风险：同一份规则同时用 Min<Int> 算最短依赖跳数、SetUnion 汇总传递许可证、分层 not 排除 VEX 豁免项，面对 auth <-> session 循环也能自动收敛。',
      tryNext: '建议点击：点击 VulnImpact 第 1 行观察右侧粉色「未命中排除 (NegatedAbsence)」节点；试着注释掉末尾的 VexExempt(...) 再点运行，看被豁免的 CVE 立刻重新报警。',
    },
    guard: {
      badge: '预设引导 · Agent Workspace Guard',
      title: 'AI 编程 Agent 写入前拦住 2 跳软链逃逸与发布包爆破半径',
      what: '真实风险：同时防范两类单靠路径前缀规则查不出的多跳隐患——2 跳软链接逃逸到 secrets/.env.prod（LinkReach/LinkHops），以及改动底层模块沿 2 跳反向依赖波及公开发布包 public-cli（PkgReach/PkgHops）。',
      tryNext: '建议点击：点击下方 DenyReason 第 1 行或第 2 行，直接在右侧追踪 2 跳软链逃逸 / 发布包爆破半径因果链；也可切到 LinkHops / PkgHops 查看带环 Min<Int> 最短跳数。',
    },
    rbac: {
      badge: '预设引导 · 企业 RBAC 权限',
      title: '多层角色继承 + 显式拒绝优先 + 聚合权限统计',
      what: '真实风险：员工通过多层角色继承获得权限（sre-lead → prod-ops → viewer），再用分层 not 保障 ExplicitDeny 绝对优先，同时用 agg count() 汇总每人有效权限数。',
      tryNext: '建议点击：点击 Allowed 表任意行看右侧 not ExplicitDeny 排除证据，或切到 BlockedByDeny 表查看为什么 bob 虽然继承了 prod-ops 仍被拦住写 deploy-db。',
    },
    mesh: {
      badge: '预设引导 · 微服务网格延迟',
      title: '带环调用链最短延迟与 SLA 超时告警',
      what: '真实风险：服务间存在双向调用环路（cart <-> pricing、ledger -> auth），用 Min<Int> 自动取最快路径并对比慢速直连兜底路由（110 ms），自动标出超过 80 ms 的 SlaBreach。',
      tryNext: '建议点击：点击 MinLatency 或 SlaBreach 任意行，观察紫色「多路合并 (LatticeJoin)」如何把多条候选路径自动合并成最短耗时。',
    },
    ssa: {
      badge: '预设引导 · 编译器 SSA 与区间收敛',
      title: 'Flat<Int> 常量传播 + 循环区间阈值放宽与有界收紧',
      what: '真实风险：展示编译器数据流分析的两大难题——冲突值变 Top 后乘 0 仍吸收回常量 0，以及带守卫循环计数器通过阈值加宽到 [0, 128] 再经窄化精确收紧到 [0, 100]。',
      tryNext: '建议点击：把编辑器下方的 Narrowing（窄化轮数）从 4 改成 0 再点运行，对比 [0, 128] → [0, 100] 的变化，同时看右侧 Proof DAG 中绿色「区间收紧 (Narrowed)」节点出现与消失！',
    },
    e006: {
      badge: '静态检查演示 · E006 非单调循环拦截',
      title: '编译期提前拦截“算错结果”的非单调递归规则',
      what: '真实风险：在递归求最短路 Min<Int> 的同一层里写 d == 1 是非单调的——当前以为最短距离是 1，后面来条更短路径就会推翻先前结论，导致结果依赖求值顺序。',
      tryNext: '建议点击：查看下方红色 ^~~~ 源码诊断；真实工程中只需把 d == 1 移到下游另一张新表（下一分层），或改用单调边界判断即可通过静态检查。',
    },
    'audit-rules': {
      badge: '规则透视 · 审计模式底层 Datalog',
      title: '查看并自由修改 Lockfile / SBOM 审计器的完整核心规则',
      what: '真实风险：这里展示的是左侧审计模式实际运行的一字不差的 Datalog 策略代码（ProdDist、TransLic、CopyleftRisk、ActiveCve、VulnImpact）。',
      tryNext: '建议点击：直接在文件末尾追加 Dep(...)、PkgLic(...) 或 Cve(...) 事实后点击「运行程序」，即时测试你自定义的供应链策略。',
    },
  },
  en: {
    'audit-npm': {
      badge: 'Scenario Guide · npm Lockfile Audit',
      title: 'Trace production CVEs, transitive copyleft contagion, and cycles',
      what: 'What this checks: filters out dev-only packages, computes shortest production hops (Min<Int>) across cycles, unions transitive licenses (SetUnion), and flags reachable CVEs and GPL-3.0-only contagion on the root app.',
      tryNext: 'Try this: click any row in CVE Impacts or License Risks to inspect its Proof DAG on the right, then break a dependency edge or toggle a VEX exemption in the What-If panel below for instant recomputation.',
    },
    'audit-cdx': {
      badge: 'Scenario Guide · CycloneDX 1.5 SBOM',
      title: 'Audit CycloneDX 1.5 components for CVEs and AGPL contagion',
      what: 'What this checks: shreds a CycloneDX 1.5 SBOM directly in-browser, tracing Critical/High CVEs and AGPL-3.0-only copyleft contagion through cyclic component graphs.',
      tryNext: 'Try this: switch to License Risks or Transitive Licenses to inspect each component’s full license union, or inject a custom CVE in the What-If VEX tab below.',
    },
    'audit-520': {
      badge: 'Scenario Guide · 524-Package Stress Sample',
      title: 'Millisecond full-graph audit & incremental What-If on 524 packages',
      what: 'What this checks: evaluates production reachability, shortest hops, license unions, and CVE propagation across 524 packages completely offline in your browser with zero uploads.',
      tryNext: 'Try this: filter the table for a risky package to inspect its multi-hop Proof DAG, then filter edges below and click Break (retract) to measure incremental recomputation speed.',
    },
    'audit-custom': {
      badge: 'Scenario Guide · Local File Audit',
      title: 'Auditing your local JSON manifest 100% offline in memory',
      what: 'What this checks: your file never leaves your browser; the engine separates dev vs production dependencies and traces reachable CVEs and strong copyleft licenses.',
      tryNext: 'Try this: click any derived row to trace its causal Proof DAG on the right, or test remediation hypotheses by breaking edges or adding custom CVEs below.',
    },
    sbom: {
      badge: 'Preset Guide · SBOM Audit Rules',
      title: 'Cyclic supply-chain CVE & license audit in ~30 lines of Datalog',
      what: 'What this checks: combines Min<Int> shortest hops, SetUnion transitive licenses, and stratified not VexExempt over a cyclic auth <-> session graph.',
      tryNext: 'Try this: click row 1 of VulnImpact to spot the pink Absent (not) proof node for VexExempt, or comment out VexExempt(...) at the bottom and click Run to watch CVE-2025-0001 reappear.',
    },
    guard: {
      badge: 'Preset Guide · Agent Workspace Guard',
      title: 'Block 2-hop symlink secret escapes & release blast radius before writes',
      what: 'What this checks: catches two multi-hop coding-agent hazards that static path prefixes miss — 2-hop symlink escapes into secrets/.env.prod (LinkReach/LinkHops) and 2-hop reverse dependency blast radius into public-cli (PkgReach/PkgHops).',
      tryNext: 'Try this: click row 1 or row 2 of DenyReason below to trace the 2-hop symlink escape or release blast-radius Proof DAG, or switch to LinkHops / PkgHops to inspect cycle-safe Min<Int> hop counts.',
    },
    rbac: {
      badge: 'Preset Guide · Enterprise RBAC',
      title: 'Transitive role inheritance + explicit deny override + permission counts',
      what: 'What this checks: inherits permissions transitively (sre-lead → prod-ops → viewer), enforces ExplicitDeny via stratified not, and counts effective permissions per user with agg count().',
      tryNext: 'Try this: click a row in Allowed to inspect its Absent (not) ExplicitDeny witness, or switch to BlockedByDeny to see why Bob is blocked from writing deploy-db.',
    },
    mesh: {
      badge: 'Preset Guide · Microservice Mesh Latency',
      title: 'Shortest end-to-end latency & SLA breach detection on cyclic calls',
      what: 'What this checks: computes shortest latency (Min<Int>) across cyclic service calls (cart <-> pricing, ledger -> auth) and flags routes above the 80 ms SLA in SlaBreach.',
      tryNext: 'Try this: click rows in MinLatency or SlaBreach to see purple Lattice Merge nodes choose faster multi-hop paths over slow 110 ms direct fallbacks.',
    },
    ssa: {
      badge: 'Preset Guide · SSA + Interval Widening & Narrowing',
      title: 'Flat<Int> constant propagation + loop threshold widening & narrowing',
      what: 'What this checks: demonstrates compiler dataflow analysis — flat_mul(Top, 0) absorbs to 0, while a guarded loop interval widens with thresholds to [0, 128] and narrows back to exact [0, 100].',
      tryNext: 'Try this: change Narrowing from 4 to 0 below the editor and click Run to compare [0, 128] vs [0, 100] and watch the green Narrowed proof node disappear and reappear!',
    },
    e006: {
      badge: 'Static Safety Demo · E006 Non-Monotone Cycle',
      title: 'Compile-time rejection of order-dependent recursive lattice reads',
      what: 'What this checks: checking d == 1 on a Min<Int> variable inside the same recursive stratum is non-monotone — a shorter path discovered later invalidates d == 1 and breaks confluence.',
      tryNext: 'Try this: inspect the red ^~~~ diagnostic below the editor. To fix it in real policies, move the equality check into a separate downstream relation (next stratum) or use a monotone bound.',
    },
    'audit-rules': {
      badge: 'Rule Inspector · Live Auditor Datalog',
      title: 'Inspect and customize the exact Datalog powering Lockfile / SBOM mode',
      what: 'What this checks: this is the verbatim policy running behind the Auditor tab (ProdDist, TransLic, CopyleftRisk, ActiveCve, VulnImpact).',
      tryNext: 'Try this: append Dep(...), PkgLic(...), or Cve(...) facts at the bottom and press Run to test custom supply-chain rules immediately.',
    },
  },
};

export const DSL_CHEATSHEET = {
  zh: {
    summary: '10 秒语法速查（点击展开 4 条核心规则）',
    items: [
      { code: 'rel Edge(a: Str, b: Str).', desc: '普通表：存离散关系事实（类似数据库表，自动去重）。' },
      { code: 'lat Dist(n: Str; d: Min<Int>).', desc: '自动合并格表：分号后是格值列，遇循环或多路径时按规则自动合并（如取最小值 / 集合并 / 区间）。' },
      { code: 'Head(...) :- Body1(...), Body2(...).', desc: '推导规则：“只要右边所有条件都成立，就自动推出左边结论”。' },
      { code: 'not VexExempt(p, c)', desc: '分层排除：“等上一层完全算完，确认该事实不存在时才成立”（会在右图生成粉色排除节点）。' },
    ],
  },
  en: {
    summary: '10-Second Syntax Cheatsheet (click to expand 4 core constructs)',
    items: [
      { code: 'rel Edge(a: Str, b: Str).', desc: 'Plain table: stores deduplicated ground or derived tuples.' },
      { code: 'lat Dist(n: Str; d: Min<Int>).', desc: 'Auto-merging lattice table: value column after `;` merges automatically across cycles (Min, SetUnion, Interval, etc.).' },
      { code: 'Head(...) :- Body1(...), Body2(...).', desc: 'Inference rule: "whenever everything on the right holds, derive the left."' },
      { code: 'not VexExempt(p, c)', desc: 'Stratified exclusion: holds only when the fact is absent after the earlier stratum finishes (shown as pink Absent nodes).' },
    ],
  },
};

export const I18N = {
  zh: {
    pageTitle: 'latticelog — 离线 SBOM 审计与 Lattice Datalog 演练场',
    offlinePill: '100% 离线 · 零上传',
    backendLabel: (name) => `后端: ${name}`,
    backendSwitchTitle: '在 Wasm-GC 与压缩 JS ESM 后端之间实时切换',
    backendSwitchFailed: (name) => `后端: ${name}（切换失败）`,
    loading: '加载中…',
    bootErrorTitle: '运行时启动失败',
    bootErrorBadge: '启动错误',
    navDocs: '中文文档',
    navGithub: 'GitHub',
    navMcp: 'MCP 护栏',
    guideRestoreBtn: '? 引导',
    guideRestoreTitle: '展开或收起 3 步上手引导条',
    onboardingText:
      '① 选场景（或拖入本地 package-lock.json / SBOM，绝不上传） → ② 点左侧表格任意结果，看右侧因果证明图（Proof DAG） → ③ 尝试断边 / 勾豁免 / 改规则，秒看实时变化',
    hideGuideBtn: '收起引导',
    modeAudit: 'Lockfile / SBOM 审计器',
    modePlayground: 'Datalog 演练场',
    statEval: (v) => `求解: ${v}`,
    statFacts: (v) => `事实: ${v}`,
    statIters: (v) => `迭代: ${v}`,
    statStrata: (v) => `分层: ${v}`,
    statProofs: (v) => `证明节点: ${v}`,
    dropzoneTitlePrefix: '拖入本地 ',
    dropzoneTitleMid: '（npm v2/v3）或 CycloneDX SBOM JSON',
    dropzoneDefaultHint: '全程在你的浏览器内通过 wehhew/latticelog 本地求解——零网络上传。',
    chooseFile: '选择 JSON 文件…',
    btnSampleNpm: '样本：npm package-lock.json',
    btnSampleCdx: '样本：CycloneDX SBOM',
    btnSample520: '压力样本：524 包 Lockfile',
    btnInspectRules: '查看底层规则 →',
    btnInspectRulesTitle: '在 Datalog 演练场中查看并编辑审计规则',
    auditErrorTitle: '审计引擎错误',
    auditUnknownError: '未知审计引擎错误',
    auditNeedDoc: '请先加载有效的 package-lock.json 或 CycloneDX SBOM 后再注入自定义 CVE。',
    loadedSource: (name, fmt, root) => ({ prefix: '已加载 ', name, mid1: ' · 格式 ', fmt, mid2: ' · 根包 ', root }),
    sampleNpmName: 'fintech-checkout package-lock.json（内置样本）',
    sampleCdxName: 'payment-api CycloneDX 1.5 SBOM（内置样本）',
    sample520Name: 'npm-lock-520pkgs.json（524 个包）',
    sample520Failed: (msg) => `加载 524 包样本失败: ${msg}`,
    kpiProd: '生产可达包',
    kpiProdSub: (total, dev) => `共 ${total} 包（已过滤 ${dev} 个开发/未达包）`,
    kpiProdSubInit: '已过滤开发依赖',
    kpiVuln: '有效 CVE 影响',
    kpiVulnSub: (n) => `${n} 个生效 CVE 沿生产路径可达`,
    kpiVulnSubInit: '传递生产路径',
    kpiLic: '协议冲突',
    kpiLicSub: (n) => `命中 ${n} 条强传染协议包`,
    kpiLicSubInit: '宽松根项目遇强传染协议',
    kpiTime: '最近求解耗时',
    kpiTimeSub: (strata, iters) => `${strata} 分层 · ${iters} 轮迭代`,
    kpiTimeSubInit: '已评估分层',
    btnResetWhatif: '重置 What-If',
    whatifBanner: (action, elapsed, strata, bV, v, dV, bL, l, dL, bP, p, dP) =>
      `What-If [${action}] 重算耗时 ${elapsed}（${strata} 分层）· CVE 影响: ${bV} → ${v} (${dV}) · 协议冲突: ${bL} → ${l} (${dL}) · 生产包: ${bP} → ${p} (${dP})`,
    tabVuln: 'CVE 影响',
    tabLic: '协议风险',
    tabHops: '生产跳数',
    tabTranslic: '传递协议集合',
    auditSearchPlaceholder: '筛选表格行…',
    auditClickHintPrefix: '点击下方任意行即可调用 ',
    auditClickHintSuffix: ' 并在右侧展开因果证明图 →',
    colImpactedPkg: '受影响包',
    colVulnOrigin: '漏洞来源包',
    colCve: 'CVE 编号',
    colSeverity: '严重度',
    colKind: '风险类型',
    colPackage: '包名',
    colDetail: '说明',
    colCopyleftLic: '强传染协议',
    colProdPkg: '生产包',
    colShortestHops: '最短跳数 (Min<Int>)',
    colTransLicSet: '传递许可证集合 (SetUnion)',
    badgeRoot: '根包',
    emptyVuln: '当前生产依赖图中无生效 CVE 影响！',
    emptyLic: '当前生产依赖图中无强传染许可证风险！',
    emptyRows: '暂无匹配行',
    detailPermissiveRoot: (lic) => `宽松根协议 (${lic})`,
    detailTransitiveCopyleft: '传递强传染协议波及',
    hopsUnit: (n) => `${n} 跳`,
    whatifTitlePrefix: '交互式 What-If 修复推演（增量 ',
    whatifTitleMid: ' / ',
    whatifTitleSuffix: '）',
    whatifTabEdges: '依赖边开关',
    whatifTabVex: 'VEX 豁免与自定义 CVE',
    edgeFilterPlaceholder: '筛选依赖边（如 crypto-utils、font-shaper）…',
    edgeCount: (n, capped) => `${n} 条边${capped ? '（显示前 80 条）' : ''}`,
    btnBreakEdge: '断边 (retract)',
    btnRestoreEdge: '恢复 (add_fact)',
    noCvesYet: '暂无已登记 CVE，可在下方注入一条自定义漏洞公告。',
    vexOnPkg: '位于',
    badgeVexExempt: '已 VEX 豁免',
    badgeActive: '生效中',
    cvePkgPlaceholder: '包名@版本（如 jwt-lite@1.2.0）',
    cveIdPlaceholder: 'CVE-2026-9999',
    cveSumPlaceholder: '漏洞说明',
    cveSumDefault: '自定义注入漏洞公告',
    btnAddCve: '+ 注入 CVE',
    presetsTitle: '内置预设',
    presetLabels: {
      sbom: 'SBOM 审计',
      guard: 'Agent 工作区护栏',
      rbac: '企业 RBAC',
      mesh: '微服务网格',
      ssa: 'SSA 常量与区间',
    },
    btnInjectE006: '注入 E006 报错',
    pgProvLabel: '溯源证明 (Why-Provenance)',
    pgNarrowLabel: '窄化轮数:',
    pgThreshLabel: '加宽阈值:',
    btnPgRun: '▶ 运行程序 (Ctrl+Enter)',
    pgDiagTitle: (code) => `引擎诊断 [${code}]`,
    pgDiagDefault: '诊断输出',
    pgQueryTitlePrefix: '直接按表名查询（',
    pgQueryTitleMid: ' — 可故意输错如 ',
    pgQueryTitleSuffix: ' 看拼写建议）',
    pgRelPlaceholder: '输入关系名（如 DenyReason、Allowed 或 Allowd）',
    btnPgQueryRel: '查询关系',
    pgQueryOk: (rel, n) => `查询成功：${rel} 返回 ${n} 行：`,
    pgQueryNeedRun: '请先成功运行一段无报错的 Datalog 程序后再查询关系。',
    pgDerivedTitle: '推导结果表（点击任意行在右侧展开因果证明图 →）',
    colLatticeSuffix: '（格值）',
    zeroRows: '0 行',
    dagHeading: '因果证明图 (Why-Provenance Proof DAG)',
    dagMetaIdle: '等待选择',
    dagMetaError: (code) => `错误 ${code}`,
    dagMetaDiagError: (code) => `诊断 ${code}`,
    dagMetaNotFound: '未找到证明',
    dagMetaNodes: (n, elapsed) => `${n} 个节点 · ${elapsed}`,
    dagTargetDefault: '点击左侧任意推导行，立即查看它的因果证明图。',
    dagTargetDiagError: (code) => `程序运行中止（${code}），已清空旧证明图，请查看左侧诊断输出。`,
    dagTargetAbsent: (rel, keyStr) => `${rel}(${keyStr}) — 元组不存在或未开启溯源`,
    dagEmptyDefault: '点击左侧表格任意行以查看因果证明图。',
    dagEmptyNoRows: '当前列表无匹配推导行，无可展示的因果证明图。',
    dagEmptyDiagError: (code) => `当前规则未通过检查（${code}），已清空上一轮证明图，请先修复左侧红色诊断报错。`,
    dagEmptyAbsent: '未找到该元组，或本次运行未开启 Why-Provenance 溯源。',
    dagEmptyNoNodes: '无可用证明节点（请确认已勾选溯源证明）。',
    btnZoomOutTitle: '缩小视图',
    btnFit: '适配画布',
    btnFitTitle: '缩放到适配画布',
    btnZoomInTitle: '放大视图',
    btnRawJson: 'Raw JSON',
    btnSvgGraph: 'SVG 图形',
    inspectorDefault: '点击右侧证明图中的任意节点，查看它的自然语言来历、规则源码、否定依据或区间边界。',
    inspectorNone: '尚未选中节点。',
    inspectorNotFound: (id) => `未找到节点 #${id}。`,
    rootTag: '最终结论 (ROOT)',
    svgRootSuffix: '结论',
    insRelation: '关系',
    insKey: '主键',
    insValue: '值',
    insEpoch: '输入轮次',
    insDerived: '推导结论',
    insRule: (id) => `规则 #${id}`,
    insPremises: '前置证据',
    insNegations: '否定依据',
    insAggregates: '聚合计算',
    insJoinedVal: '合并结果',
    insInputs: '参与合并节点',
    insPrevious: '放宽前节点',
    insTrigger: '触发节点',
    insJoinedToWidened: '合并 → 放宽',
    insUpgradesDelay: '更新次数 / 延迟 k',
    insPriorWidened: '放宽前值',
    insRhsBound: '右部守卫上界',
    insPriorToNarrowed: '放宽 → 收紧',
    insNarrowStep: '窄化步次',
    insNegAtom: '否定原子',
    insReason: '成立原因',
    insStratumEpoch: '分层 / 轮次',
    insExpectedActual: '期望 vs 实际',
    insStepText: (step) => `第 ${step} 步`,
    insStratumEpochText: (s, e) => `第 ${s} 层 · 第 ${e} 轮`,
    insAggDetail: (op, rel, grp, res, cnt) => `${op} over ${rel}[分组=${grp}] → ${res}（匹配 ${cnt} 行）`,
    summarizeNode: {
      EdbFact: (rel, key, val, epoch) =>
        val !== undefined
          ? `基础事实：外部直接向 ${rel}(${key}) 写入初始值 ${val}（第 ${epoch} 轮输入），无需经由规则推导。`
          : `基础事实：外部直接输入 ${rel}(${key})（第 ${epoch} 轮），作为后续规则推理的起点证据。`,
      RuleDerivation: (rel, key, ruleId, pCnt, nCnt, aggCnt) => {
        const parts = [`规则推导：由规则 #${ruleId} 推导出 ${rel}(${key})，依赖 ${pCnt} 条前置证据`];
        if (nCnt > 0) parts.push(`以及 ${nCnt} 条分层否定排除`);
        if (aggCnt > 0) parts.push(`并汇总了 ${aggCnt} 项聚合计算`);
        return `${parts.join('，')}。`;
      },
      LatticeJoin: (rel, key, count, val) =>
        `多路合并：关系 ${rel}(${key}) 收到 ${count} 条不同路径的候选值，引擎按格运算自动合并为 ${val}。`,
      Widened: (rel, key, upgrades, k, joined, widened) =>
        `区间放宽：${rel}(${key}) 在循环中更新 ${upgrades} 次（达到延迟阈值 k=${k}），从 ${joined} 自动放宽至 ${widened} 以确保有限步收敛。`,
      Narrowed: (rel, key, step, prior, narrowed) =>
        `区间收紧：第 ${step} 步有界窄化将 ${rel}(${key}) 从放宽后的 ${prior} 重新收紧到更精确的 ${narrowed}。`,
      NegatedAbsence: (rel, pat, stratum, reason) =>
        `未命中排除：在第 ${stratum} 层算完后确认 not ${rel}(${pat}) 成立（依据：${reason || 'absent'}）。`,
    },
  },
  en: {
    pageTitle: 'latticelog — Offline Supply-Chain Auditor & Lattice Datalog Workbench',
    offlinePill: '100% Offline · Zero Upload',
    backendLabel: (name) => `Backend: ${name}`,
    backendSwitchTitle: 'Switch live between Wasm-GC and minified JS ESM backend',
    backendSwitchFailed: (name) => `Backend: ${name} (switch failed)`,
    loading: 'loading…',
    bootErrorTitle: 'Runtime Boot Error',
    bootErrorBadge: 'boot error',
    navDocs: 'Docs',
    navGithub: 'GitHub',
    navMcp: 'MCP Guardrail',
    guideRestoreBtn: '? Guide',
    guideRestoreTitle: 'Show or hide the 3-step quickstart bar',
    onboardingText:
      '1. Pick a scenario (or drop local package-lock.json / SBOM — zero upload) → 2. Click any result row to trace its Proof DAG → 3. Toggle edges, VEX exemptions, or rules for instant What-If',
    hideGuideBtn: 'Hide guide',
    modeAudit: 'Lockfile / SBOM Auditor',
    modePlayground: 'Datalog Playground',
    statEval: (v) => `eval: ${v}`,
    statFacts: (v) => `facts: ${v}`,
    statIters: (v) => `iters: ${v}`,
    statStrata: (v) => `strata: ${v}`,
    statProofs: (v) => `proofs: ${v}`,
    dropzoneTitlePrefix: 'Drop a local ',
    dropzoneTitleMid: ' (npm v2/v3) or CycloneDX SBOM JSON',
    dropzoneDefaultHint: 'Analyzed purely inside your browser via wehhew/latticelog — no network calls.',
    chooseFile: 'Choose JSON File…',
    btnSampleNpm: 'Sample: npm package-lock.json',
    btnSampleCdx: 'Sample: CycloneDX SBOM',
    btnSample520: 'Stress Sample: 524-Pkg Lockfile',
    btnInspectRules: 'Inspect Rules →',
    btnInspectRulesTitle: 'Inspect and customize the underlying Datalog rules in Playground',
    auditErrorTitle: 'Audit Engine Error',
    auditUnknownError: 'Unknown audit engine error',
    auditNeedDoc: 'Load a valid package-lock.json or CycloneDX SBOM before adding a custom CVE.',
    loadedSource: (name, fmt, root) => ({ prefix: 'Loaded ', name, mid1: ' · format ', fmt, mid2: ' · root ', root }),
    sampleNpmName: 'fintech-checkout package-lock.json (built-in)',
    sampleCdxName: 'payment-api CycloneDX 1.5 SBOM (built-in)',
    sample520Name: 'npm-lock-520pkgs.json (524 packages)',
    sample520Failed: (msg) => `Failed to load 524-pkg sample: ${msg}`,
    kpiProd: 'Prod Reachable',
    kpiProdSub: (total, dev) => `${total} total (${dev} dev/unreached filtered)`,
    kpiProdSubInit: 'dev deps filtered',
    kpiVuln: 'Active CVE Impacts',
    kpiVulnSub: (n) => `${n} active CVE(s) across prod paths`,
    kpiVulnSubInit: 'transitive prod paths',
    kpiLic: 'License Conflicts',
    kpiLicSub: (n) => `${n} copyleft package hit(s)`,
    kpiLicSubInit: 'copyleft in permissive root',
    kpiTime: 'Last Engine Eval',
    kpiTimeSub: (strata, iters) => `${strata} strata · ${iters} iters`,
    kpiTimeSubInit: 'strata evaluated',
    btnResetWhatif: 'Reset What-If',
    whatifBanner: (action, elapsed, strata, bV, v, dV, bL, l, dL, bP, p, dP) =>
      `What-If [${action}] recomputed in ${elapsed} (${strata} strata) · CVE Impacts: ${bV} → ${v} (${dV}) · Lic Conflicts: ${bL} → ${l} (${dL}) · Prod Pkgs: ${bP} → ${p} (${dP})`,
    tabVuln: 'CVE Impacts',
    tabLic: 'License Risks',
    tabHops: 'Prod Hops',
    tabTranslic: 'Transitive Licenses',
    auditSearchPlaceholder: 'Filter rows…',
    auditClickHintPrefix: 'Click any row below to call ',
    auditClickHintSuffix: ' and render its Proof DAG →',
    colImpactedPkg: 'Impacted Package',
    colVulnOrigin: 'Vulnerable Origin',
    colCve: 'CVE',
    colSeverity: 'Severity',
    colKind: 'Kind',
    colPackage: 'Package',
    colDetail: 'Detail',
    colCopyleftLic: 'Copyleft License',
    colProdPkg: 'Production Package',
    colShortestHops: 'Shortest Hops (Min<Int>)',
    colTransLicSet: 'Transitive License Set (SetUnion)',
    badgeRoot: 'ROOT',
    emptyVuln: 'No active production CVE impacts!',
    emptyLic: 'No strong copyleft license risks in production graph!',
    emptyRows: 'No matching rows',
    detailPermissiveRoot: (lic) => `Permissive root (${lic})`,
    detailTransitiveCopyleft: 'Transitive copyleft contagion',
    hopsUnit: (n) => `${n} hop${Number(n) === 1 ? '' : 's'}`,
    whatifTitlePrefix: 'Interactive What-If Repair Simulator (Incremental ',
    whatifTitleMid: ' / ',
    whatifTitleSuffix: ')',
    whatifTabEdges: 'Dependency Edges',
    whatifTabVex: 'VEX Exemptions & Custom CVE',
    edgeFilterPlaceholder: 'Filter edges (e.g. crypto-utils, font-shaper)…',
    edgeCount: (n, capped) => `${n} edges${capped ? ' (top 80 shown)' : ''}`,
    btnBreakEdge: 'Break (retract)',
    btnRestoreEdge: 'Restore (add_fact)',
    noCvesYet: 'No CVEs registered yet. Add a custom advisory below.',
    vexOnPkg: 'on',
    badgeVexExempt: 'VEX Exempt',
    badgeActive: 'Active',
    cvePkgPlaceholder: 'pkg@ver (e.g. jwt-lite@1.2.0)',
    cveIdPlaceholder: 'CVE-2026-9999',
    cveSumPlaceholder: 'Summary',
    cveSumDefault: 'Custom injected advisory',
    btnAddCve: '+ Add CVE',
    presetsTitle: 'Presets',
    presetLabels: {
      sbom: 'SBOM Audit',
      guard: 'Agent Workspace Guard',
      rbac: 'Enterprise RBAC',
      mesh: 'Microservice Mesh',
      ssa: 'SSA + Interval Widening',
    },
    btnInjectE006: 'Inject E006 Error',
    pgProvLabel: 'Why-Provenance',
    pgNarrowLabel: 'Narrowing:',
    pgThreshLabel: 'Thresholds:',
    btnPgRun: '▶ Run Program (Ctrl+Enter)',
    pgDiagTitle: (code) => `Engine Diagnostic [${code}]`,
    pgDiagDefault: 'Diagnostic',
    pgQueryTitlePrefix: 'Direct Relation Query (',
    pgQueryTitleMid: ' — try typo e.g. ',
    pgQueryTitleSuffix: ')',
    pgRelPlaceholder: 'Relation name (e.g. DenyReason, Allowed, or Allowd)',
    btnPgQueryRel: 'Query Relation',
    pgQueryOk: (rel, n) => `OK: ${rel} returned ${n} row(s):`,
    pgQueryNeedRun: 'Run a valid Datalog program before querying relations.',
    pgDerivedTitle: 'Derived Relations (click any row to explain →)',
    colLatticeSuffix: ' (lattice)',
    zeroRows: '0 rows',
    dagHeading: 'Why-Provenance Proof DAG',
    dagMetaIdle: 'idle',
    dagMetaError: (code) => `error ${code}`,
    dagMetaDiagError: (code) => `diagnostic ${code}`,
    dagMetaNotFound: 'not found',
    dagMetaNodes: (n, elapsed) => `${n} nodes · ${elapsed}`,
    dagTargetDefault: 'Select any derived row to inspect its causal proof.',
    dagTargetDiagError: (code) => `Program failed (${code}) — stale Proof DAG cleared; inspect diagnostic on the left.`,
    dagTargetAbsent: (rel, keyStr) => `${rel}(${keyStr}) — tuple absent or provenance disabled`,
    dagEmptyDefault: 'Click any table row to inspect its causal Proof DAG.',
    dagEmptyNoRows: 'No derived rows in the current view — Proof DAG cleared.',
    dagEmptyDiagError: (code) => `Program halted with ${code} — previous Proof DAG cleared. Fix the diagnostic on the left and re-run.`,
    dagEmptyAbsent: 'Tuple not found or provenance was disabled for this run.',
    dagEmptyNoNodes: 'No proof nodes available (was provenance enabled?).',
    btnZoomOutTitle: 'Zoom out',
    btnFit: 'Fit',
    btnFitTitle: 'Fit to view',
    btnZoomInTitle: 'Zoom in',
    btnRawJson: 'Raw JSON',
    btnSvgGraph: 'SVG Graph',
    inspectorDefault: 'Click a node in the Proof DAG to inspect its plain-language derivation, rule, negation witness, or interval bounds.',
    inspectorNone: 'No node selected.',
    inspectorNotFound: (id) => `Node #${id} not found.`,
    rootTag: 'ROOT CONCLUSION',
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
    insJoinedVal: 'Joined Value',
    insInputs: 'Inputs',
    insPrevious: 'Previous',
    insTrigger: 'Trigger',
    insJoinedToWidened: 'Joined → Widened',
    insUpgradesDelay: 'Upgrades / Delay k',
    insPriorWidened: 'Prior (Widened)',
    insRhsBound: 'RHS Bound',
    insPriorToNarrowed: 'Prior → Narrowed',
    insNarrowStep: 'Narrowing Step',
    insNegAtom: 'Negated Atom',
    insReason: 'Reason',
    insStratumEpoch: 'Stratum / Epoch',
    insExpectedActual: 'Expected vs Actual',
    insStepText: (step) => `step #${step}`,
    insStratumEpochText: (s, e) => `stratum ${s} · epoch ${e}`,
    insAggDetail: (op, rel, grp, res, cnt) => `${op} over ${rel}[group=${grp}] → ${res} (${cnt} rows)`,
    summarizeNode: {
      EdbFact: (rel, key, val, epoch) =>
        val !== undefined
          ? `Base fact loaded directly into ${rel}(${key}) with value ${val} at epoch ${epoch} (no rule fired).`
          : `Base fact loaded directly into ${rel}(${key}) at epoch ${epoch} as ground evidence.`,
      RuleDerivation: (rel, key, ruleId, pCnt, nCnt, aggCnt) => {
        const parts = [`Derived ${rel}(${key}) by firing rule #${ruleId} from ${pCnt} premise(s)`];
        if (nCnt > 0) parts.push(`and ${nCnt} negation check(s)`);
        if (aggCnt > 0) parts.push(`with ${aggCnt} aggregate(s)`);
        return `${parts.join(' ')}.`;
      },
      LatticeJoin: (rel, key, count, val) =>
        `Merged ${count} competing derivation(s) for ${rel}(${key}) automatically via lattice join into ${val}.`,
      Widened: (rel, key, upgrades, k, joined, widened) =>
        `After ${upgrades} updates (delay k=${k}), widening jumped ${rel}(${key}) from ${joined} to ${widened} to guarantee termination.`,
      Narrowed: (rel, key, step, prior, narrowed) =>
        `Narrowing step #${step} tightened widened ${rel}(${key}) from ${prior} down to sharper bound ${narrowed}.`,
      NegatedAbsence: (rel, pat, stratum, reason) =>
        `Stratified negation not ${rel}(${pat}) held after stratum ${stratum} completed (${reason || 'absent'}).`,
    },
  },
};
