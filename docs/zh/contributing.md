# 参与贡献 `latticelog`

感谢你对 **latticelog** 的关注与贡献！本文档说明仓库的分支规范、核心工程红线，以及提交 PR 前必须通过的本地验证门禁。

## 1. 分支规范与本地 Git Hook 工作流

- `main`：可随时发布的稳定基线分支。
- `dev`：日常集成开发分支。
- 开发新特性或修复问题时，统一从 `dev` 切出工作分支：
  ```bash
  git checkout -b feat/<topic> dev
  ```
- 启用仓库自带的本地分支保护钩子（防止误操作直接向 `main` 或 `dev` 推送提交）：
  ```bash
  git config core.hooksPath .githooks
  ```

## 2. 工程红线与 MoonBit 1.0 不变量

所有改动都必须严格守住以下 6 条底线：

1. **零外部依赖与纯内存无 I/O（Sans-IO）**：`datalog` 和 `datalog/lattice` 只能依赖标准库 `moonbitlang/core`，不得引入第三方包，也不直接读写文件或发起网络请求，确保在 `wasm-gc`、`wasm`、`js` 和 `native` 四端都是纯粹的计算引擎。
2. **Perceus 安全的平坦内存池（杜绝引用环）**：MoonBit 在原生等目标端使用 Perceus 引用计数（RC）回收内存，对象间一旦互相引用成环就会导致泄漏。不要构造带环的指针引用图，而应把节点存放在平坦数组（Arena）中，统一通过整数句柄（`ValId`、行下标、溯源节点 ID）互相指向。
3. **四端结果严格确定**：不得依赖带随机种子的 `Hash::hash`，不得依赖“先比长度再比编码”的短词典序（shortlex）`String::compare`，也不得执行未经边界检查、可能触发硬件崩溃（trap）的算术运算（如 `/ 0`、`% 0`、`MIN_VALUE / -1` 或生成 `NaN`）。
4. **测试与生产代码清晰隔离**：不要把行内 `test { ... }` 代码块混写进生产 `.mbt` 文件中。所有黑盒测试、回归测试、真值校准测试和性能基准套件统一放到独立工作区模块 [`test/`](https://github.com/wehhew/latticelog/tree/main/test)；`datalog/` 下的 `*_wbtest.mbt` 仅用于必须访问包内私有（`priv`）实现的白盒测试（例如 `ValTable` 内部状态与白盒对照预言机 `RefOracle`）。
5. **公开接口签名（`.mbti`）纪律**：改动公开 API 后必须执行 `moon -C datalog info && moon fmt`，并逐项审查 `pkg.generated.mbti` 的差异。需要以点号方法形式暴露给用户的 Trait 方法，应在 `extends.mbt` 中显式提升（`+implicit_impl_as_method`）。
6. **文件编码与仓库卫生**：除 `.ps1` 脚本外，所有文件一律采用无 BOM 的 UTF-8 编码和 Unix 换行符 LF（`\n`）；严禁提交 `_build/`、`*.wasm`、`.env`、任何密钥或本机绝对路径。

## 3. 本地验证门禁

安装工作流 / 文档契约测试用到的可选 Python 依赖（PyYAML）：

```bash
python3 -m pip install -r requirements-dev.txt
```

向 `dev` 提交 PR 之前，请在本地跑通以下全部命令（覆盖格式化、公开接口快照、零警告静态检查、四端全量测试、仓库卫生检查以及 Python 真值与测试脚手架验证）：

```bash
moon fmt
moon -C datalog info
moon check --package-path datalog/lattice --deny-warn
moon -C datalog check --deny-warn
moon test --target wasm-gc
moon test --target wasm
moon test --target js
moon test --target native
python3 scripts/check_repo_hygiene.py
python3 scripts/check_version_sync.py
moon -C tools/ci_audit build --target js
python3 scripts/ci_self_audit.py
python3 scripts/prepare_docs_site.py
python3 -m unittest discover -s tests -p "test_*.py" -v
```

## 4. 开源协议

参与贡献即表示你同意所提交的内容按照 **Apache License 2.0** 协议授权开源（详见 [`LICENSE`](https://github.com/wehhew/latticelog/blob/main/LICENSE)）。
