# 修复记录（对应 [REVIEW.md](REVIEW.md)）

按批次修复，每批改完都跑回归。所有结论均可用脚本复现：

```bash
Rscript tests/test_specs.R          # 29/29
Rscript tests/test_codegen_exec.R   # 9/9（新增：展示代码必须可执行且数据一致）
Rscript tests/test_edits.R          # 全通过（新增因子列用例）
Rscript tests/test_patchwork.R      # 全通过
Rscript tests/test_api_guard.R      # 7/7（新增：来源校验）
Rscript tests/review_findings.R     # 走查证据脚本，逐条对照修复状态
```

---

## 批次 1 — 数据链路与代码生成（P0-1 / P0-2 / P1-2 / P1-3 / P1-4）

| 问题 | 改动 | 位置 |
|---|---|---|
| 上传数据预览/编辑 400 | 新增 `src_id_of()`，`id`/`name` 两种写法统一；`.keyof()` 只保留一份并兼容两者；`render.R` 改用 `.keyof()` | [R/dataio.R](R/dataio.R)、[R/api.R](R/api.R)、[R/render.R](R/render.R) |
| 行筛选代码不可执行 | 生成 `df <- subset(df, <expr>)`（`subset()` 按列名求值且自动剔除 NA 行），替换 `df[<expr>, ]` | [R/spec_to_code.R](R/spec_to_code.R) |
| 筛选+编辑行锚错位 | `.gg_rid` 赋值移到筛选/抽样**之前**；内联数据不再带 `.gg_rid` 列 | [R/spec_to_code.R](R/spec_to_code.R) |
| 空 rowIns 丢弃编辑语句 | `return()` → `next`；rowIns 自动补 `.gg_rid = max(...) + 1L` | [R/spec_to_code.R](R/spec_to_code.R) |
| 拼图运算符错位 | `used_ops` 只收集成功解析的槽位；运算符取值改为 `used_ops[j]`（与 PinPanel 的「存在后一个槽位」语义一致） | [R/spec_to_code.R](R/spec_to_code.R) |

新增回归：[tests/test_codegen_exec.R](tests/test_codegen_exec.R) —— 9 个场景把展示代码**真的执行一遍**，并与渲染路径的数据逐列比对（含 mpg/economics/iris、筛选、新增列、抽样、cell/rowDel 编辑、内联用户数据）。

## 批次 2 — 分页（P0-4）

- `start` 超过总行数时夹到最后一页；`length` 夹到 1..1000；`idx` 用 `seq.int` 且 `total == 0` 返回空。
- 修复前：`start=1000`（mpg 234 行）返回 **767 行全 NA**；修复后返回最后一页 50 行。
- 位置：[R/api.R](R/api.R) `/api/data/preview`。

## 批次 3 — 前端两处「功能没接上」（P0-3 / P1-5）

- **CodeMirror 从未初始化**：补 `onMounted(initEditor)`、`onBeforeUnmount(destroy)`，用 `initPromise` 防并发重复初始化；`loadFromSpec()` 改为 async 并确保编辑器就绪；`runRaw()` 对空代码给出提示。位置：[AdvancedPanel.vue](frontend/src/components/AdvancedPanel.vue)。
- **注释坐标被加引号**：新增 `numberOrExpr` 控件（输入 `5` → 数字 5；输入 `mean(df$x)` → R 表达式），注释的 x/y/xmin/xmax/ymin/ymax/xend/yend 全部改用它。位置：[ParamControl.vue](frontend/src/components/ParamControl.vue)、[AnnotatePanel.vue](frontend/src/components/AnnotatePanel.vue)。

## 批次 4 — 手工编辑与校验（P1-1）

- `.coerce_value()` 增加 factor 分支；cell 写入走 `.set_factor_cell()`，自动追加水平（不再静默变 NA）。
- rowIns 的因子列按 `union(levels)` 对齐后再 `rbind`，避免类型不匹配；空列模板改用 `.template_of()`。
- `/api/edits/add` 的预校验把 **warning 也视为失败**（`withCallingHandlers` + `stop`）。
- 位置：[R/dataio.R](R/dataio.R)、[R/api.R](R/api.R)；回归用例加到 [tests/test_edits.R](tests/test_edits.R)。

## 批次 5 — 请求来源校验（P1-7）

- 新增 `.request_guard()`：① Host 白名单（防 DNS 重绑定）② `Origin` 必须与 `Host` 同源 ③ `Sec-Fetch-Site: cross-site` 直接拒 ④ POST 必须 `Content-Type: application/json`（强制 CORS 预检）。
- `run.R` 注入 `allowed_hosts`；`--host 0.0.0.0` 时显式放宽 Host 校验。
- 位置：[R/api.R](R/api.R)、[run.R](run.R)；回归 [tests/test_api_guard.R](tests/test_api_guard.R)（10 项，含 `text/plain` 简单请求与 `Host: evil.example`）。
- **回归修补（同日）**：首版 `.host_name()` 忘了去掉 `Origin` 的 scheme，导致同源 POST 也被判成跨站（界面报「预览加载失败: 跨站请求被拒绝」）。已改为 `authority`（host:port）比较并保留「端口缺省时只比主机名」的回退；测试补了 3 条**正向**用例（同源 `127.0.0.1`、同源 `localhost`、同主机不同端口应拒），此前只有负向用例才漏掉了这个 bug。

## 批次 6 — 超时与阻塞（P1-6）

- `api.js` 分路由超时：普通 20s，渲染/导出/plotly 300s，上传不设限；超时给出可读错误（原来统一 20s，重图必失败）。
- 渲染串行化：`renderNow()` 在渲染中只置 `renderQueued`，结束后自动补一次，避免请求堆积把单线程后端压死。
- 位置：[frontend/src/api.js](frontend/src/api.js)、[frontend/src/stores/spec.js](frontend/src/stores/spec.js)；README 补充了单线程说明。

## 批次 7 — 健壮性与整洁度（P2/P3 节选）

| 项 | 改动 |
|---|---|
| `NA` 被序列化成 `"NA"` | `r_string()` 对 `NA` 返回 `NA`（[R/utils.R](R/utils.R)） |
| 筛选返回数值被当行号 | `data_prepare()` 校验 `is.logical(keep)`，报「必须返回 TRUE/FALSE」 |
| 请求体过大信息不可读 | `GG_BODY_LIMIT` 显式检测并报「上限 50MB」；前端上传前拦截 >35MB（[api.js](frontend/src/api.js)） |
| pins/edits 非原子写 | 新增 `write_file_atomic()`（临时文件 + rename，Windows 回退覆盖拷贝） |
| `run.R` 混用 `getwd()` | `root <- scriptdir`，从任意目录启动都成立 |
| 静态文件路径清洗 | `normalizePath` 后做根目录包含校验，越界返回 403 |
| 调试接口 `/api/ping` | 删除 |
| 数据集枚举无缓存 | `GGSPEC_DATASET_LIST` 缓存（每次 `/api/sources` 不再全量 `get()`） |
| `.scale_call` 重复查表 | 删除冗余分支 |
| plotly 首屏预加载 4.7MB | 去掉 `manualChunks` 手写分组，改为自然分包；`dist/index.html` 不再 `modulepreload` plotly |
| 死代码 | `meta.js` 的 `* 0` 排序项、`Canvas.resetCompose`、`DataPanel` 未用导入、`ThemePanel` 三个未用 helper |
| `ElMessageBox` 未导入 | 列改名会直接 ReferenceError，已补导入；改名/删列失败不再假报成功，取消 prompt 不再抛未捕获异常 |
| 编辑条数恒为 0 | `/api/edits?key=` 改用 `dataset:mpg` / `user:u1` 格式，并在弹窗顶栏显示「手工编辑 N 条」 |
| 切数据源留失效映射 | 新增 `spec.pruneMappings()`，`data.refresh()` 后清理指向旧列的 aes 与分面变量 |
| 项目载入不深合并 / 数据面板不同步 | `loadProject()` 逐层补默认值；载入后把 `spec.data.source` 同步到左侧数据面板 |
| 映射↔常量切换产生 `colour = "class"` | 切换时清空重选，并用本地 mode 记住选择（不再被推断回「映射」） |
| 拼图槽位只能上移 | 补「下移」按钮 |
| 标度面板「已有，将覆盖」不实 | 文案改为「（已有）」 |
| 仓库卫生 | 新增 [.gitignore](.gitignore)（pins.json / edits.json / Rplots.pdf / tests/out / node_modules / _dist_check） |

---

## 验证记录

| 检查 | 结果 |
|---|---|
| `Rscript tests/test_specs.R` | 29 通过 / 0 失败 |
| `Rscript tests/test_codegen_exec.R` | 9 通过 / 0 失败 |
| `Rscript tests/test_edits.R` | 全部通过（含因子列） |
| `Rscript tests/test_patchwork.R` | 全部通过 |
| `Rscript tests/test_api_guard.R` | 7 项全部通过 |
| `npm run build` | 通过；`dist/index.html` 不再预加载 plotly |
| 真实服务端到端（httpuv 4323 端口） | 上传 CSV → 预览 3 行 → 编辑 → 渲染 → 取图 5.9KB 全通；`/../run.R`、`/%2e%2e/run.R`、`/assets/../../run.R` 均回落到 index.html（无穿越）；`text/plain`、跨站 Origin、`Host: evil.example` 均 403 |

## 批次 8 — 界面改进（走查后追加）

| 项 | 改动 |
|---|---|
| 标签统一中文 | 59 个 geom + 30 stat + 8 position + 11 coord + 12 guide + 30 标度类型全部改为纯中文；R 函数名改在 tooltip / 选项右侧显示（[registry_meta.R](R/registry_meta.R)、[registry_core.R](R/registry_core.R)） |
| 补齐缺失标签 | 8 个原本回退成英文/包名的 geom（curve、bin2d、density2d、density2d_filled、marquee_repel、rangeframe、tufteboxplot…）补上中文标签并归入正确分组 |
| 修掉假 geom | `geom_column` 是取 sf 几何列名的**内部工具函数**，被注册表当成 geom 列在"添加图层"里，点了必报错。现在「拿不到 LayerInstance 且匹配不到 Geom 对象」的函数会被跳过（58 个 geom） |
| 修掉假 guide | guide 列表里混入 7 个内部泛型方法（guide_train / guide_gengrob / guide_geom / guide_grid / guide_merge / guide_transform 及 .default），选到会生成非法代码；已剔除，并补回被误排除的 guide_custom |
| geom 示意图 | 新增 [tools/make_geom_thumbs.R](tools/make_geom_thumbs.R)：为每个 geom 生成 96×72 示意图（走同一条 spec→代码→渲染 管线），产物在 `frontend/public/geom-thumbs/`（58 张，51 张真实渲染 + 7 张占位）；选择器改为 3 列卡片网格，tooltip 显示「说明 · 函数名 · 需要映射的 aes」 |
| 分组切换 | geom 选择器支持「按图形族 / 按数据形态」两种分组（后者即 cheatsheet 的一变量/两变量/三变量/地图组织方式），选择写入 localStorage；分类表在 [registry_meta.R](R/registry_meta.R) 的 `GEOM_SHAPE`（每个 geom 单归属，11 组） |
| 预览表格紧凑化 | 字号 11.5px、行高 ~19px、表头按钮缩小并悬停变实、行悬停高亮 |
| 映射操作左移 | 新增 [ColumnActions.vue](frontend/src/components/ColumnActions.vue)：点击左栏列行就地展开「映射到第 N 层（按 geom 过滤 aes）+ 插入列名 + 统计 + 取值预览」，预览弹窗的列菜单复用同一组件 |

## 批次 9 — 拼图与扩展包（2026-11-04）

| 问题 | 改动 | 位置 |
|---|---|---|
| 拼图渲染报 `'package' must be of length 1` | `ggspec_compose_code()` 里的 `pkgs` 收集的是 `spec_to_code()` 返回的 `library(pkg)` 文本，又被二次包成 `library(library(pkg))`。改为先剥成包名再 union；同时去掉子图块里重复的 `library()` 行，只保留顶层一次 | [R/spec_to_code.R](R/spec_to_code.R) |
| 回归缺失 | `test_patchwork.R` 新增「ggprism 主题 + 标度」的拼图用例（两个 Prism 图），断言代码含 `library(ggprism)`、不含 `library(library(`，并真实渲染 | [tests/test_patchwork.R](tests/test_patchwork.R) |

触发条件：图库里的图用了扩展包（默认 Prism 主题就会带 `ggprism`），普通 ggplot2 图不会触发，所以此前测试没覆盖。
## 批次 10 — 走查修复（2026-11-09）

| 问题 | 改动 | 位置 |
|---|---|---|
| `theme_prism` 的 palette 等控件退化成文本框 | 扩展主题扫描在生成 args 后补 `.ggprism_theme_args()`，恢复 65 选 1 下拉 / 字号 / 边框控件 | [R/registry_core.R](R/registry_core.R) |
| 基线表 `add_p()` 失败被静默吞掉、生成代码不可跑 | 记录 `p_error` 写进 notes 与 `warnings`；生成代码对 `add_p` 与 Word 导出加 `requireNamespace("stringr")` 守卫，缺依赖时跳过并 message | [R/table1.R](R/table1.R) |
| 缺可选包时 5 个测试套件直接失败 | `ext_batch2/3`、`newscale` 缺少包时打印 `[SKIP]` 并以 0 退出；`ext_batch1` 的 ggtext 用例缺 stringi 时跳过 | `tests/test_ext_batch*.R`、`tests/test_newscale.R` |
| 「已安装但缺运行期依赖」误报为可用 | `ext_catalog()` 增加 `missingDeps`/`usable`（ggtext → stringi）；高级面板显示「缺依赖 stringi」标签 | [R/extensions.R](R/extensions.R)、[AdvancedPanel.vue](frontend/src/components/AdvancedPanel.vue) |
| 1100px 下图层名竖排 | `.layer-name` 加 nowrap + ellipsis | [LayerPanel.vue](frontend/src/components/LayerPanel.vue) |
| Positron 扩展：spawn 失败空等 60s、POSIX 留子进程、webview iframe 可能被 CSP 拦 | 增加 `proc.on('error')` 快速失败；POSIX 用 detached + 进程组 kill；心跳超时 120s；兜底改为系统浏览器打开；`@posit-dev/positron` 移到 devDependencies | [positron-ext/src/extension.ts](positron-ext/src/extension.ts)、[package.json](positron-ext/package.json) |
| 品牌改名不彻底 | README / REVIEW / UI_REVIEW / EXTENSIONS / RESEARCH_WORKFLOW 统一为 Glyph，并注明 `app: "ggplotgui"` 等兼容标识保留 | 各文档 |
| 未安装扩展无法在界面内处理 | 新增一键安装：白名单校验 + 后台 Rscript 安装 + 状态轮询 + 完成后自动重建注册表；高级面板对未安装/缺依赖显示「安装」按钮 | [R/ext_install.R](R/ext_install.R)、[AdvancedPanel.vue](frontend/src/components/AdvancedPanel.vue) |
| 安装/启停扩展后 `/api/meta` 仍返回旧注册表 | `run.R` 的 `STATE` 改为 environment（引用语义），请求内的 `state$meta <-` 才能真正生效 | [run.R](run.R) |

验证：全套测试 20 个套件全绿（3 个因缺少可选扩展打印 SKIP）；`test_extension_prism` 3/3、`test_table1_l5` 42/42；Positron 扩展 `tsc` 编译通过。
## 批次 11 — 数据导入向导（2026-11-09）

| 内容 | 说明 |
|---|---|
| 统一导入弹层 | 文件 / 剪贴板 / SQLite 三种来源；文件先配置（分隔符、编码、表头、跳过行、NA）再预览前 50 行 |
| 后端会话 | 上传一次返回 token，预览/建表/导入复用；预览只读前 N 行，提交才整表读入 |
| SQLite | 选择 .db/.sqlite 文件 → 表列表（含行数）→ 预览 100 行 → 导入；驱动缺失可一键安装 |
| 来源记录 | DataStore origin 落盘（kind/file/table/importedAt），重新加载仍在；供图注/可复现包使用 |
| 左栏入口 | 「添加数据」下拉改为「导入数据」按钮，导入后自动选中新数据源 |
| 测试 | 新增 tests/test_import.R（12 项：预览/类型/来源/持久化/SQLite/拒绝不支持类型） |
| P0 细节 | 文件大小、导入按钮显示总行数（文本按行数估算）、列统计页签内可改列类型、两步指示、更换文件/库 |
| 修复 | SQLite「选择数据库文件…」点击无反应：模板用了 `dbInput` 但未声明 ref，补 `const dbInput = ref(null)` | 
| 设计稿 | docs/import_mock_file.png、docs/import_mock_db.png |## 批次 12 — 远程数据库（P1，2026-11-09）

| 内容 | 说明 |
|---|---|
| 驱动 | PostgreSQL（RPostgres）、MySQL/MariaDB（RMariaDB）、ODBC；未安装可在面板内一键装 |
| 连接 | 主机/端口/库/用户/密码/SSL（ODBC 支持 DSN），测试连接返回版本与耗时 |
| 浏览 | schema 表列表（含估算行数）、只读预览 100 行、自定义 SELECT（单语句守卫，包一层 LIMIT） |
| 安全 | 连接对象只存后端内存（connId）；密码不回传/不落盘；短密码不做全局替换避免破坏错误信息 |
| 导入 | 表或查询结果快照进 DataStore，origin 记录 driver/host/database/schema/table |
| 测试 | 新增 tests/test_db_p1.R（18 项：SQL 守卫、标识符、驱动清单、错误脱敏、未知连接） |
| 边界 | 连接成功路径需真实数据库实例验证；保存的连接/keyring 留待 P2 |## 批次 13 — 导入弹层 v2 重构（2026-11-09）

| 内容 | 说明 |
|---|---|
| 顶部标签 | 文件 / SQLite / 远程数据库 / 剪贴板，无步骤条；标签按内容宽度，切换保留现场 |
| 远程库 | 三栏（连接 / schema 表树 / 预览）+ 常驻只读 SQL 条；连接状态放入 Pinia store，关闭弹层不断开 |
| 底部栏 | 来源靠左，数据源名称 + 取消 + 导入靠右，单行 |
| 文件 | 预览/列统计/原始文本、类型覆盖、文件大小、总行数 |
| SQLite | 表列表 + 预览 + 行数摘要 |
| 剪贴板 | 粘贴 → 解析预览 → 导入 |
| 交互说明 | docs/IMPORT_DIALOG_V2.md 更新为“已实现”，四张设计稿 docs/import_design_*.png |## 批次 14 — 数据源卡片列表（2026-11-09）

| 内容 | 说明 |
|---|---|
| 我的数据 | 左栏由下拉改为卡片列表：来源图标 + 名称 + 来源/维度，点击切换活动数据集，选中高亮 |
| 内置数据集 | 保留可搜索下拉，与「我的数据」分区，避免 50+ 数据集撑满左栏 |
| 删除 | 卡片 hover 出现删除按钮（popconfirm），删除后自动切换 |
| 滚动 | 卡片区最高 220px，选中项自动滚入可视区 |## 批次 15 — 列清单统一到加工后数据（2026-11-09）

- `/api/columns` 新增 POST：带 `prep`（filter/mutate/sample）时先走 `.prepared_full()`（含手工编辑），
  返回加工后的列；`.gg_rid` 不出现在列清单。
- 前端 `data.refresh()` 改为 POST 并携带当前加工配置；加工弹层「应用并刷新预览」同时刷新列清单，
  新增列会立即出现在左栏。
- 加工表达式暂时不合法时，列清单回退到原始列，避免面板突然清空（预览仍显示具体错误）。
- 行锚补全：导入提交（文件 / SQLite / 远程库）与 `DataStore` 加载旧数据时自动补 `.gg_rid`；
  `test_project_data` 比较时忽略锚列。
- 加工弹层「常用列」点击插入改为直接写 Vue 状态（默认行筛选，聚焦新增列则写该行），不再依赖 DOM 焦点。## 批次 16 — 「加工」更名「数据准备」与入口分层（2026-11-09）

- 按钮、弹层标题、重置按钮、提示文案统一改名「数据准备」；README 同步。
- 三个数据动作等宽均分（导入数据主按钮，数据准备 / 预览为次级按钮）。
- 数据集卡片 hover 增加「数据准备」快捷入口：先选中该数据集再打开弹层。
- 导入成功提示补充「可在『数据准备』中清洗与转换」。
- 位置维持数据面板顶部：准备是高频、作用于当前数据集，导入是低频一次性会话，两者不合并。## 批次 17 — 数据准备：过程可见（2026-11-09）

- 弹层顶部显示「原始 26×31 → 当前 24×31」，并注明原始数据不会被修改、可随时重置。
- 步骤摘要 chips：`新增 ratio`、`筛选 −2 行`、`抽样 100 行`，随输入实时更新。
- 可折叠查看生成的 R 代码（mutate / subset / sample + seed）。
- 新增 `POST /api/prep/summary`：逐步计算影响（mutate → filter → sample），最终行数列数取 `.prepared_full()`（含手工编辑）。
- 修复：`data_prepare` 定义处误合并换行（仅格式）。## 批次 18 — 数据准备：步骤化（2026-11-09）

- 弹层改为三张编号步骤卡：① 新增列 → ② 行筛选 → ③ 抽样。
- 每步可**单独停用/启用**：筛选 `filterDisabled`、抽样 `sampleDisabled`、新增列逐行 `disabled`；
  停用后预览行数、列清单、生成代码、汇总 chips 同步忽略该步。
- `data_prepare`、`data_prep_summary`、`spec_to_code` 三处统一尊重停用标记；
  历史项目没有标记时默认启用，无需迁移。
- 步骤顺序固定为 新增列 → 筛选 → 抽样（语义依赖：新列可被筛选使用），暂不支持拖拽重排。
- 前端所有 prep 请求（预览、列清单、统计、基线表、数据预览弹窗）补齐停用标记。## 批次 19 — 数据准备：类型转换（2026-11-09）

- 新增步骤①类型转换：逐行选择列 + 目标类型（num/chr/fct/lgl/date），可单独停用、删除、新增。
- 类型转换在新增列之前执行，后续筛选/派生使用转换后的类型。
- `data_prepare`、`data_prep_summary`、`spec_to_code` 均支持 `prep$types`，
  生成代码如 `df$年龄 <- as.character(df$年龄)`。
- 步骤编号更新：① 类型转换 → ② 新增列 → ③ 缺失值 → ④ 行筛选 → ⑤ 去重 → ⑥ 抽样。
- 所有前端 prep 请求（预览、列清单、统计、基线表、数据预览）补齐 types / dropna / dedup 字段。## 批次 20 — 数据准备：文本清洗（2026-11-09）

- 新增步骤②文本清洗：按列执行 去空格 / 转大写 / 转小写 / 替换（查找→替换为），逐行可停用、删除。
- 执行顺序：类型转换 → 文本清洗 → 新增列 → 缺失值 → 行筛选 → 去重 → 抽样。
- 后端 `data_prepare` / `data_prep_summary` / `spec_to_code` 支持 `prep$text`，
  记录影响行数（changed）并生成 `trimws` / `toupper` / `tolower` / `gsub` 代码。
- 清理了残留 R 服务进程后重启，验证 `/api/prep/summary` 返回 `text 备注 op=trim` 与对应代码。## 批次 21 — 数据准备：异常值（2026-11-09）

- 新增步骤③异常值：按数值列选择 IQR / z-score 与倍数 k，动作支持 标记 / 删除行 / 缩尾。
- 默认「标记」：新增 `<列>_outlier` 布尔列，不静默删数据；删除/缩尾需显式选择。
- 执行顺序：类型转换 → 文本清洗 → 异常值 → 新增列 → 缺失值 → 行筛选 → 去重 → 抽样。
- `data_prepare` / `data_prep_summary` / `spec_to_code` 统一支持 `prep$outliers`，
  生成边界与处理代码（quantile/mean+sd、pmax/pmin）。
- API 验证：`年龄` IQR 1.5 → 边界 39.375/94.375，步骤 `outlier 年龄 action=flag`。## 批次 22 — 数据准备：缺失值填充（2026-11-09）

- 新增步骤⑥缺失值填充：按列选择 常数 / 均值 / 中位数 / 众数，逐行可停用、删除。
- 执行顺序：类型转换 → 文本清洗 → 异常值 → 新增列 → 缺失值删除 → 缺失值填充 →
  行筛选 → 去重 → 抽样。
- `data_prepare` / `data_prep_summary` / `spec_to_code` 支持 `prep$fillna`，
  summary 返回 `filled` 个数并生成 mean/median/mode/常数填充代码。
- 修复 codegen 插入时丢失换行导致的 `}  if` 语法错误（已 parse 校验）。
- 验证：含 NA 数据 1,NA,3 → 均值填充为 1,2,3；字符列众数填充；步骤记录 filled=1。## 批次 23 — 数据准备：文本拆分列 + 填充（2026-11-09）

- 文本清洗新增「拆分列」：按分隔符拆成两个新列（可指定新列名），生成
  `tidyr::separate(...)` 代码。
- 新增缺失值填充步骤（常数/均值/中位数/众数），summary 记录 filled 数量。
- 步骤顺序：类型 → 文本 → 异常值 → 新增列 → 缺失删除 → 缺失填充 → 筛选 → 去重 → 抽样。
- 修复 codegen/摘要块插入时丢失换行导致的 `}  if`、`}    new` 语法错误（已 parse 校验）。
- 验证：code = "A-1","B-2" 拆分后得到 grp=A,B / num=1,2。## 批次 24 — 图库 P0：缩略图网格（2026-11-09）

- 图库改为缩略图卡片网格：预览图 + 名称 + 类型徽标 + 层数/数据源 + 操作
- 搜索框 + 类型筛选（全部 / 图 / 代码）
- 缩略图懒生成：spec 图按 spec 渲染 480×300，代码图按代码渲染，首次访问缓存到 Pxx.png
- 图库卡片显示代码图「代码」徽标，打开仍走缺包检查与代码恢复
- 验证：新建 spec 图缩略图 HTTP 200（37KB）；代码图卡片 img 自然宽 900## 批次 25 — 拉取最新代码走查（2026-11-10）

- 修复 DataStore 删除最后一条数据后重新 bind 会复用旧 id：新增 `.next_id` 计数器持久化，
  bind 时读取并与 meta 最大值取大。
- 修复切换工作区后仍沿用上一个项目 `state$raw_data` / `pending_code`：切换时清空。
- 修正 `test_extension_prism` 的过时断言：theme_prism 调色板应取 `ggprism_data$themes`（44），
  而非 scale 用的 colour_palettes（65）。
- 拉取后前端构建失败的根因是新增 `@codemirror/autocomplete` 未安装：执行 `npm install` 后恢复，
  已重建 dist。
- 走查结果：R 套件 24 项全绿（ext_batch3 SKIP）、Node 2 项全绿、前端构建通过。## 批次 26 — 数据预览页布局 A+C（2026-11-10）

- 顶部合并为一条工具栏：左侧加工 chips、右侧「搜索列 / 每页条数 / 导出 CSV」
- 列头去掉每列计数徽标，唯一值/缺失数移入列名 tooltip；保留排序与列操作
- 行高 ~26px、斑马纹、数值列右对齐、表头吸顶
- 底部分页统一：左侧编辑模式/撤销/添加行，中间范围+分页，右侧「映射：第 N 层」
- 新增列搜索（过滤显示列），编辑定位按列名查找，避免过滤后索引错位
- 修复：预览弹层未 append-to-body，左栏收起时弹层被隐藏（宽度 0）## 仍未处理（有意留下）

1. **httpuv 单线程**：已用前端串行化 + 长超时缓解，但重渲染期间取图仍会排队；彻底解决需要异步任务队列或子进程渲染。
2. **`state$raw_data` 全局**：~~原始代码模式的 df 仍挂在全局，多标签页并发时可能互相覆盖。~~（2026-12-18 已修：`/api/rawrender` 改用显式 `data_df` 参数，不再写共享 `state$raw_data`；图库内部仅在单请求内使用）
3. **预览图仍走「渲染 + 二次取图」**：极端时序下（渲染中立刻再渲染）可能取到上一张图。
4. **`Rplots.pdf` / `rt2.json`**：~~仓库里的历史产物，已在 `.gitignore` 中忽略，但文件仍在，可自行删除。~~（2026-12-18 已修：`ggspec_export_check` / `.ggspec_theme_args` 套 dummy device，根目录 `Rplots.pdf` 已删且不再再生）
5. **`exprInsert` 的全局焦点元素**未在弹窗关闭时清理（影响很小）。

## 批次 27 — 全项目冗余代码复审（2026-12-03）

复审方式：`tools/find_dead_r.R`（R→AST 全仓库引用扫描）+ 自写前端 AST 近似扫描（未用导入/导出、store 成员、CSS 类使用）+ 人工逐条确认，改完跑全量回归与无头浏览器冒烟。

### R 后端

| 项 | 改动 |
|---|---|
| 死函数 | 删除 `.ggspec_is_discrete_x()`（sig.R，body 读取一个从未设置的 `attr(spec,"state")`，属废弃设计） |
| 死路由 | 删除无人调用的 `GET /api/extensions`、`GET /api/db/connections`、`GET /api/workspace`；删除前端删掉调用方后成为死接口的 `POST /api/packages/check` |
| 只写字段 | `STATE$version`、`state$pin_file`（bind_workspace 里赋值但全仓库无读取） |
| 重复块合并 | `pkg_ver()` 在 bundle.R 里两处定义 → 一个 `.pkg_ver(p, absent)`；`DataStore$info` 与 `.info_wrap` 重复构记录 → 复用；`/api/table1/build` 与 `/export` 的 9 行构表参数 → `.table1_from_body()`；代码图缩略图三处（save-code / open / thumb）→ `.pin_render_thumb()` + `.pin_load_data()` |
| 冗余写法 | `.request_guard(req, state=NULL)` 去掉永不生效的默认值；`max(vals) %||% 0L` 去掉死分支；`/api/code/push` 的裸 `cat(file=stderr())` 改 `glog()` |
| 陈述性注释 | 删除 dataio.R 里「旧实现已删除」这类墓碑注释 |

### 前端

| 项 | 改动 |
|---|---|
| 未用导入 | AnnotatePanel 的 `ref`；ImportDialog 的 `getImportDrivers` / `installExtension` / `getInstallStatus`；PinPanel 的 `checkPackages` |
| 未用导出 | api.js 删 `getImportDrivers()` / `checkPackages()`，`T_NORMAL/T_HEAVY/T_UPLOAD` 收回为模块内常量；spec.js 的 `loadUserDefault` / `defaultSpec` 不再 export |
| 死组件接口 | CodeEditor：`placeholder` prop、`save` emit（无监听）、`defineExpose`（无调用方）；AdvancedPanel：`codeEditorRef`、`setEditorText()`；ActionBar：`compact` prop 与对应 CSS 分支；StatsRegTab：`numericCols/groupCols/catCols` 三个从未传入的 props |
| 死状态/函数 | data.js `previewLoading`（只写）、DataPanel `originLabel()` 与本地 `columnOptions`、ThemePanel `propSchemaFor()`、DataPreviewDialog `currSrcName` |
| 真 bug（伪装成重复） | DataPanel 加工摘要手抄了一份 prep，漏掉 `text`（文本清洗步骤不显示影响）→ 改用 `buildPrep()`；ImportDialog / RemoteDbPane 的 `TYPE_CLASS` 用缩写作键，而 `/api/columns`、远程库预览返回长名（numeric/…），徽标配色恒为 chr → 统一到 `src/columnTypes.js`（两套词表都认） |
| 重复实现 | `downloadBlob()` 替代两处手写 a[download]；`statsShared.stars()` 替代 StatsMarkTab 的 `starOf()`；`data.srcSpec` 替代三处手写数据源对象；类型徽标 `.tp` 样式从两个组件提到 styles.css（`.gg-tp`） |
| 死 CSS | 删除 ~160 行：DataPanel 旧列详情/预览/库列表样式、PinPanel 从 GalleryPanel 复制的整组卡片样式（GalleryPanel 仍在用）、AdvancedPanel 旧扩展列表样式、DataPreviewDialog 三组、全局 `.gg-float-tools` / `.gg-panel-title` / `.gg-tabs` / `.code-block` / `.gg-section-gap` 及随之失效的 7 个 CSS 变量 |

### 脚本与仓库卫生

- 删除 28 个一次性脚本：`frontend/tools/*`（4 个）与 `tools/` 下 20+ 个无断言、永远 exit 0 的 `check_*` / `test_*` / `probe_*`（含互相复制的 CDP 样板）；保留了发布、手册、缩略图、插件宿主验证、诊断脚本与 `shot_cdp.mjs` / `shot_html.mjs` 两个通用截图工具。`tools/README.md` 已同步。
- 需要旧脚本时从 git 历史取（删除前它们都已入库）。

### 验证

| 检查 | 结果 |
|---|---|
| `Rscript run_tests.R` | 26 通过 / 0 失败（与改动前一致） |
| `npm run build` | 通过 |
| `Rscript tools/find_dead_r.R` | 零引用函数 0 个 |
| `node tools/find_dead_js.mjs` | 未用组件 0、未用导出 0 |
| 无头 Edge 冒烟（1600×1000） | 主界面 / 导入弹窗（含类型徽标）/ 图库 / 高级代码编辑器 / 统计抽屉均正常，console 无错误 |

## 批次 28 — 按 2026-12-18 审查报告逐项修复（2026-12-18）

对照 [docs/history/REVIEW_2026-12-18.md](docs/history/REVIEW_2026-12-18.md)（13 项 P1 + 45 项 P2）逐项修复；同时修复了上批在本文件批次 27 中被 PowerShell 转义吞掉的 3 处文字。新增回归：
`tests/test_review_data.R`（136）、`tests/test_review_stats.R`（115）、`tests/test_review_api.R`（52）、`tests/test_contract.R`（68）、`tests/test_contract_real.R`；其余测试随行为变更更新断言。

### P1

| 编号 | 修复 |
|---|---|
| P1-1 | 非语法列名全链路转义：`R/utils.R` 新增 `r_backtick()` / `.df_col()` / `.num_literal()`；aes 列映射、内联 `data.frame`、加工/编辑代码一律反引号或 `df[["col"]]`；导入向导 CSV `blood pressure,outcome y` 现在可渲染、可执行 |
| P1-2 | `.data_lines()` 不再手抄第二套代码：数据加工段直接复用 `.prep_run(collect=TRUE, df_name=)` 的唯一生成器，因此步骤顺序/类型/字面量/异常值边界与实际引擎一致；`.data_lines` 的 inline data.frame 支持类型化（factor 水平 / Date / POSIXct / integer）；fillna 引擎改为按列类型安全赋值（numeric/logical/factor/Date/POSIXct，非法值明确报错） |
| P1-3 | 配对 t：按原始行序逐位置配对、不完整对整对删除、组大小不等明确报错；`paired=TRUE`、`d_z=mean(diff)/sd(diff)`、只查差值正态、`n=2k`、组标签 n=k；生成代码保留完整对并 `paired=TRUE`；`stats_paired_df` 同口径 |
| P1-4 | logistic 保留因子结局/自变量的原始水平顺序，生成代码显式 `factor(..., levels=c(...))`，返回 `outcomeLevels`/`eventLevel`/`referenceLevel` 并在 notes 明示事件水平 |
| P1-5 | Table 1 不再把数值整数评分强制转 factor；gtsummary 按变量显式传 `type`（数值=continuous），base 引擎同口径；评分 1–5 的 mean(SD) 不再变成 n(%) |
| P1-6 | `/api/data/delete` 只接受存在且 `^u[0-9]+$` 的 id（400/404）；`DataStore$remove` 再做 id + 归属 + normalizePath 包含校验，不再可 unlink 任意 `.rds` |
| P1-7 | DSH 插件 token 改为 fail-closed：`generateClientBundle` 写失败时记录 `lastError`/`needsReload`，**不启动无鉴权控制服务/R 进程**；非 OPTIONS 请求也校验 Origin，POST 强制 `application/json`，body 2MB 上限；新增 `stopControlServer/dispose/getStatus`，ctx cleanup 关闭 server |
| P1-8 | `/api/pins/open` 返回保存的 `data`（source/prep）与 `hasSnapshot`；`/api/rawrender` 接受 `pinId` 用保存 RDS 作 df，不再被当前 spec 覆盖；前端新增 `codePinId`/`codeSource`/`renderMode` 显式状态，打开代码图/运行/自适应重渲染走同一 store action；快照缺失时回退 spec |
| P1-9 | 代码图模式改由显式 `renderMode` 状态驱动；`reset()/loadProject()/restoreDraft()` 清空 `last`、`codeSource`、`codePinId`、bump `renderToken`；载入 spec 项目/清空画布不再用旧代码重绘；`saveProject` 依据 `renderMode` 保存 |
| P1-10 | 撤销/重做：store 记录所有修改，`setLayerAes/setLayerParam/setSigMark/setTheme/setCoord/setFacet/setSource` 自动记录并按字段 ~900ms 合并；新增 `recordEdit` / `beginHistoryGroup` / `endHistoryGroup` 与逐组件 setter；各面板不再裸写 `spec.spec.*`；`reset({keepHistory:true})` 支持清空画布可撤销 |
| P1-11 | 删除当前用户数据集：`data.load()` 当前源消失时清 `srcKey`/columns/preview 并同步清 spec source；`data.remove` 若为当前/被引用源则先设 spec source=none 清状态再重载 |
| P1-12 | 接入生产出口 `POST /api/contract`（`{title,files,code,spec,...}` → `{ok,result,issues}`）；契约测试改名 `test_contract.R` / `test_contract_real.R` 并由 `run_tests.R` 发现；`emit-contract-json.R` 改为手动诊断、默认写 tempdir 且先 validate |
| P1-13 | 所有写 `last` 的入口收拢到 store（`renderNow/runCode/loadCodePin/backToSpec`）；`runCode` 等先 `renderToken++` 作废在飞请求；queued 渲染重新读取最新意图；旧响应按 token 丢弃；`runCode` 失败恢复原意图 |

### P2 对应

- **数据/代码生成**：P2-1 collect 离群值 drop 取反/精度丢 → 改 `.prep_run` 真引擎生成，`%.17g` 边界；P2-2 0 行 frame 新行类型通过 `x[NA_integer_]` 原型保留 numeric/Date/factor；P2-6 import prune/commit 删临时文件 + `import_cancel`；P2-7 无种子抽样统一默认 `seed=1L` 且引擎/展示代码同结果；P2-9 collect 非 logical filter 写 error step；P2-8 `/api/rawrender` 改为显式 `data_df` 参数、不再写共享 `state$raw_data`（图库内部仍是 route 内同步）；P2-5 `ggspec_export_check` 与 `.ggspec_theme_args` 套 dummy device，不再产生 `Rplots.pdf`（包括 313/337 处 `par()` 默认值）。
- **统计**：P2-10 Cramér's V 用未校正 χ²；P2-11 小期望自动 2×2 Fisher / r×c 固定种子 Monte Carlo 并返回 `pMethod` 等；P2-12 两两比较 Holm 并在 notes 说明；P2-13 显著性标注先按原序预计算每条 y，共用 y 上限；P2-14 Table1 分组时先分析集剔除 `by` 缺失，n 为分析数；P2-15 标量安全（Fisher r×c estimate=NA、Spearman df=NA）、suggest 增加 chisq.test/paired；P2-17 后端 `y==group`/`x==y` 报错。
- **前端**：P2-16 Stats 结果与列选择随 source/prep 清理、Reg/T1 激活时响应 prep 变化（带请求 token）；P2-17 前端 Y/group 候选互斥+校验；P2-18 换源先 `spec.setSource` 再 refresh + source 变更清旧列绑定 prep；P2-19 prep 失败回退 raw 不再 prune 派生列映射；P2-20 代码图模式禁用交互预览并说明原因；P2-21 拖拽/多 sheet 上传后设置 spec source；P2-22 compose-only 可 dirty/自动存/恢复草稿；P2-23 CodeEditor 同步 unmount guard、watcher 停止、await 后检查 host；P2-24 待恢复草稿独立保存（`DRAFT_OFFER_KEY`/`holdDraft`），新编辑不再覆盖/清空；P2-25 remoteDb 与预览弹窗请求序号 + 过期结果丢弃 + SQL 编辑使 preview 失效；P2-26 `labelFor` 无对应 pair 时不再用 omnibus p；P2-27 Canvas resize 监听/观察器同步注册 + alive 检查；P2-28 prepCount 计 fillna；P2-38 主题默认测试改为 import 产品导出的 `buildDefaultTheme`/`mergeThemeDefaults`。
- **契约内部**：P2-29 严格标量/类型校验，validate 永不 throw、conforming 稳定 bool，figures 必为字符串数组、rows/tables/group span 等；P2-30/31/32 `geoms` 等数组字段恒数组、`.gg_spec_table` 遍历全部可见层/组合/颜色 fill 等多通道、`[[ ]]` 精确取值、user source 用 id、NA/空 title/files 过滤；P2-33 snap/snap_hash 文档对齐（可选 pass-through、nullable）；P2-34 emit 脚本写 tempdir+验证+空 extras `{}`；P2-35 删 `.gg_num`。
- **CI/测试/插件/工具/文档**：P2-36 CI 补 RSQLite/DBI/writexl/flextable/officer/zip/stringi/ggsignif/tidyr，`run_tests.R` 统计 `[SKIP]`，CI 设 `GLYPH_TESTS_FAIL_ON_SKIP=1`；P2-37 CI 加 `npm ci` + `npm run build`；P2-39 positron 并发 open 缓存 in-flight promise、exit 清心跳；P2-40 `test_host.mjs` 有 watchdog、显式退出码、总能清理/关闭控制 server；P2-41 verify-core 失败 exit 1、POSIX 进程组清理、带 heartbeat/timeout；P2-42 make_geom_thumbs 先渲染 temp 只发布成功 PNG、fail>0 exit 1、占位需 `--placeholders`；P2-43 make_release 默认拒 dirty（显式 `--allow-dirty`）、校验 dist 新鲜/资源存在/扫 staging 无用户数据/无 token；P2-44 POSITRON_PLAN 标历史、README/docs 要求一致（≥4.2 推荐4.6+）、plugin troubleshooting curl 带 token；P2-45 本文件批次 27 三处转义损坏修复。

### 验证（本批）

| 检查 | 结果 |
|---|---|
| `GLYPH_TESTS_FAIL_ON_SKIP=1 Rscript run_tests.R` | 31 通过 / 0 失败 / 0 跳过 |
| `npm run build` | 通过 |
| `node tools/test_host.mjs` / `--negative` | PASS（鉴权/Origin/Content-Type/只读 fail-closed/清理端口） |
| `node positron-ext/verify-core.js` | PASS；失败路径 exit 1 |
| 无头 Edge 冒烟（1600×1000） | 页面加载、加载 mpg→加 point 层渲染成功、改参后 undo 保留图层且参数回退、`loadCodePin` 后 `reset()` 回到 spec 模式；console 0 error |
| 元数据自省是否再生 `Rplots.pdf` | 修复后 false |
