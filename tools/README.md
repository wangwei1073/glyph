# tools 目录说明

这里是**手工验证与生成脚本**的集合，不是自动化测试套件（测试在 `tests/`，入口 `Rscript run_tests.R`）。

## 常用 / 持续维护

| 脚本 | 用途 |
|---|---|
| `make_geom_thumbs.R` | 重新生成 geom 示意图缩略图（改了默认主题/映射后跑一次，README 有说明）。先渲染到 temp 目录，仅发布成功 PNG；`--placeholders` 才生成占位图；有失败 exit 1 |
| `manual_build.mjs` / `manual_shots*.mjs` / `manual_verify.mjs` | 生成用户手册（`docs/manual/`）：截图 → 组装 HTML/PDF |
| `make_release.mjs` | 发布打包：`git archive` 干净源码树 + dist → `releases/glyph-<版本>.zip`。默认拒绝 dirty 工作区，`--allow-dirty` 才跳过；校验 dist 新鲜度与 staging 无用户数据/token |
| `test_host.mjs` | 单独验证 DSH 插件宿主半（加载 → 控制服务 → Glyph 进程 → 自动 stop 退出）；带 watchdog 与明确 exit code，`--negative` 测只读目录 fail-closed |
| `shot_cdp.mjs` / `shot_html.mjs` | 通用截图工具：CDP 驱动无头 Edge 给运行中的界面 / 静态 HTML 截图 |

## 代码健康诊断（可复用）

| 脚本 | 用途 |
|---|---|
| `find_dead_r.R` | 扫 R/ + run.R 的函数定义，跨仓库统计引用，列出零引用候选（需人工确认动态调用） |
| `find_dead_js.mjs` | 找 frontend/src 中未被 import 的组件与未使用导出 |
| `find_dup_r.R` | 找 R/ 下同名函数多处定义（source 顺序静默覆盖隐患） |
| `del_block.mjs` | 按签名正则 + 花括号配平，**就地删除**一个 `{…}` 块（通用重构助手，具破坏性，先提交再跑） |

## 一次性界面验证

改前端 UI 时，用 `shot_cdp.mjs` 起一个临时 Edge 实例截图核对即可：

```bash
Rscript run.R --no-browser        # 另开终端，服务跑在 127.0.0.1:4321
node tools/shot_cdp.mjs myshot 1600 900
```

脚本假定 Edge 安装在 `C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`、Node ≥ 21（原生 WebSocket）。
用完记得删 `%TEMP%` 里的 `gg-cdp-profile` 临时浏览器 profile。

> 历史上曾有 20+ 个 `check_*` / `test_*` 专项脚本（每个只验证一处改动、无断言、永远 exit 0）。
> 它们已删除，需要时从 git 历史里取。

## 存档

- `extension-eval/` + `fetch_ext_gallery.R` + `ggplot2_extensions_170.csv`：
  2026-11 扩展包可行性调研的输入与探针脚本（结论见 `docs/history/EXTENSIONS_ASSESSMENT.md`）。
- `probe_theme_args.R` / `probe_theme_values.R`：主题元素取值探针，`R/registry_meta.R` 的默认值出处。
