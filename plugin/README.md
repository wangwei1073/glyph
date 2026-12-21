# Glyph DSH 插件

把 Glyph（ggplot2 图形界面，本仓库 `run.R`）接进 DeepSeek Harness：
右栏多一个 **Glyph** 原生页签，聊天里的 R 代码块一键推送出图。

---

## 一、它是什么

| 组成 | 说明 |
|---|---|
| **宿主半** `lib/index.js` | 随 DSH 启动自动拉起 Glyph 的 R 服务，并提供一个本地控制服务 |
| **浏览器半** `lib/client.template.js` → 生成 `lib/client.js` | 在 DSH 右栏注册一个原生页签，内嵌 Glyph 界面；并给聊天代码块加「推送」按钮。`client.js` 是宿主启动时按模板生成的（含运行时 token），已在 `.gitignore` 里，**不要提交** |

数据流：

```
聊天代码块 [推送] ──┐
                    ├─→ 控制服务(127.0.0.1:4399) ─→ Glyph(/api/code/push) ─→ 渲染
右栏 Glyph 页签 ────┘
```

---

## 二、前置条件

1. **R ≥ 4.2（推荐 4.6+）**。安装后在命令行能跑 `Rscript --version`
2. **Glyph 仓库**（需要一个含 `run.R` 的目录）
3. Glyph 所需 R 包：

   ```r
   install.packages(c(
     "ggplot2", "jsonlite", "httpuv", "ragg", "systemfonts", "png",
     "ggrepel", "ggsci", "ggthemes", "ggprism", "ggpubr", "ggbeeswarm",
     "ggtext", "ggside", "ggstats", "ggridges", "ggh4x", "ggnewscale",
     "ggdist", "ggforce", "ggbreak", "hrbrthemes",
     "patchwork", "plotly", "readr", "readxl", "scales"
   ))
   ```

   缺包不会崩，对应功能会静默不可用；但 `ggplot2 / jsonlite / httpuv / ragg` 是必需的。

---

## 三、安装

### 方式 A：DSH 插件管理器（推荐）

1. 把本目录（`plugin/`）拷到目标机器任意位置，例如 `D:\tools\dsh-plugin-glyph`
2. 在 DSH 里打开插件管理，用「从本地安装」，填：

   ```
   file:D:/tools/dsh-plugin-glyph
   ```

   或命令行：

   ```bash
   dsh plugin --profile desktop add file:D:/tools/dsh-plugin-glyph
   ```

3. 重启 DSH（宿主侧代码只在重启后加载）

### 方式 B：手动安装

编辑 profile 目录（Windows 为 `%USERPROFILE%\.dsh\profiles\desktop`）：

1. `package.json` 的 `dependencies` 加一行：

   ```json
   "dsh-plugin-glyph": "file:D:/tools/dsh-plugin-glyph"
   ```

2. 同文件的 `dsh.profile.bundles` 数组末尾加一项：

   ```json
   "dsh-plugin-glyph"
   ```

3. 在该目录执行 `pnpm install`，然后重启 DSH

---

## 四、配置路径（换机器必做）

插件需要知道两件事：**Glyph 目录** 和 **Rscript 路径**。

### 自动探测（通常够用）

不放任何配置时，插件会尝试：

| 目标 | 探测顺序 |
|---|---|
| Rscript | `PATH` 里的 `Rscript` → `C:/Program Files/R/*/bin/x64/Rscript.exe` → `D:/R/*/...` → `/usr/lib/R/bin/Rscript` 等 |
| Glyph 目录 | 环境变量 `GLYPH_HOME` → 插件所在仓库的上级目录 → `~/ggplot-gui` → 若干常见路径 |

**如果你的 Glyph 就放在插件目录的上一级**（即 `plugin/` 与 `run.R` 同级），通常无需任何配置。

### 显式配置（推荐，最可靠）

写配置文件 `~/.dsh/glyph-plugin.json`：

```json
{
  "glyphHome": "D:/vibecoding/ggplot-gui",
  "rscript": "D:/R/R-4.6.1/bin/x64/Rscript.exe",
  "appPort": 4321
}
```

也可以只用环境变量（优先级高于配置文件）：

```
GLYPH_HOME       Glyph 目录
GLYPH_RSCRIPT    Rscript 可执行文件
GLYPH_APP_PORT   Glyph 端口（默认 4321）
GLYPH_PORT       控制服务端口（默认 4399）
GLYPH_DATADIR    Glyph 项目目录（数据/图库存这里）
```

### 运行时改配置

控制服务提供接口（改完会自动重启 Glyph）。所有请求都需要带 `x-glyph-token` 头
（见下方「安全模型」；token 存在配置文件里）：

```bash
TOKEN=$(node -p "require(require('os').homedir()+'/.dsh/glyph-plugin.json').token")
curl -s http://127.0.0.1:4399/status -H "x-glyph-token: $TOKEN"
curl -s http://127.0.0.1:4399/config -H "x-glyph-token: $TOKEN"
curl -s -X POST http://127.0.0.1:4399/config \
  -H "x-glyph-token: $TOKEN" -H 'Content-Type: application/json' \
  -d '{"glyphHome":"D:/vibecoding/ggplot-gui","rscript":"D:/R/R-4.6.1/bin/x64/Rscript.exe"}'
```

配置文件还支持两个可选键：

```json
{
  "allowedOrigins": ["http://127.0.0.1:5000"],
  "port": 4399
}
```

`allowedOrigins` 仅当 DSH 渲染层不是 `file://` 加载（CORS 来源不是 `null`）时才需要，
把渲染页面的完整来源加进去即可。

---

## 四点五、安全模型

控制服务能启动进程、执行 R 代码推送（`/push`），必须防止任意网页驱动它，做了四层防护：

1. **只绑 127.0.0.1** —— 外部机器连不上。
2. **Origin 白名单** —— 只对 `file://`（Electron 渲染层，来源为 `null`）、
   `127.0.0.1` / `localhost`、以及配置文件 `allowedOrigins` 里的来源回 CORS 头。
   `OPTIONS` 预检和之后的非预检请求都校验 Origin：公网页面读不到响应、预检被拒，
   非白名单 Origin 的 GET/POST 即使带 token 也返回 403。
3. **所有路由强制 token** —— 所有路径的 GET/POST 都要求 `x-glyph-token` 头，且与宿主当前 token 一致；
   不存在无 token 的模式。token 由宿主生成一次、存在配置文件里；浏览器半没有文件系统权限，
   只能靠宿主**按模板生成** `lib/client.js` 把 token 交给它（源文件 `lib/client.template.js`
   保持占位空串，生成物已 gitignore，避免密钥进版本库）。token 绝不经 HTTP 提供，
   因此被来源白名单放行的页面也拿不到它。
4. **POST 必须是 `application/json`** —— `text/plain` 等浏览器跨站「简单请求」不触发预检，
   但会在读取请求体前被 HTTP 415 拒绝；`readBody` 自身也只解析 JSON。

**fail closed（只读安装目录等）**：宿主启动时必须把 token 写入 `plugin/lib/client.js`。
若插件目录不可写、模板不匹配或写入失败，宿主**不会**放弃 token 校验：它拒绝启动控制服务
和 Glyph 进程，把原因记入 `state.lastError`（`getStatus()` 中 `error` / `needsReload: true`），
DSH 本身继续运行。右栏页签连接失败时会提示插件目录可能不可写或宿主尚未重新加载；
把插件复制到可写目录并重新加载/重启 DSH 即可恢复。不会出现无鉴权的控制服务。

另外，宿主以 `--heartbeat --heartbeat-timeout 120` 启动 Glyph 并每 10 秒 ping 一次 `/api/heartbeat`：
DSH 退出后心跳停止，Glyph 超过 120 秒没收到心跳会自行退出，不留孤儿 R 进程；停止时用 `taskkill /T /F`
整树杀进程（R 会派生渲染/装包子进程，普通 kill 杀不干净）。启动/停止用 epoch 队列串行化：
`stop()` 递增 epoch 并作废在飞的启动，即使 `/api/meta` 已返回、start 尚未恢复也不会复活心跳；
`stop()` 后立刻再次 `start()` 会等旧启动收尾，再用新子进程真正启动（不会静默丢弃重启）。
插件卸载/清理时控制服务也会关闭并释放端口；
`node tools/test_host.mjs` 可验证控制服务关闭、fail closed 与鉴权/Content-Type 负向用例。
该测试会在临时 `HOME`/`USERPROFILE` 下隔离子进程运行，不会改动本机 `~/.dsh` 的配置、token
或工作区记录；`plugin/lib/client.js` 仅在测试期间生成并在结束/信号/超时/watchdog 时恢复，
临时数据目录也会在强制退出前清理。

---

## 五、验证

1. 重启 DSH
2. 右栏点 `+` → 应出现 **Glyph** 一项
3. 打开后应看到 Glyph 界面（数据 / 画布 / 设置三栏）
4. 在对话里让 AI 给一段 R 代码，代码块右上角点 **推送** → 图形出现在 Glyph 页签里

排查（所有接口都需要 `x-glyph-token`，token 存在配置文件里）：

```bash
TOKEN=$(node -p "require(require('os').homedir()+'/.dsh/glyph-plugin.json').token")
curl -s http://127.0.0.1:4399/status -H "x-glyph-token: $TOKEN"
```

返回里 `running` 为 true 即服务正常；`error` 字段会给出具体原因（找不到 run.R、找不到 Rscript、端口占用等）。
若 `curl` 连不上：多半是插件目录不可写导致宿主 fail closed（没有启动控制服务），
查看 DSH 日志或把插件复制到可写目录后重新加载。

---

## 六、常见问题

**右栏没有 Glyph 页签**
浏览器半没加载。硬刷新（Ctrl+Shift+R）；仍不行则确认 `package.json` 里有 `dsh.client` 段，
且 profile 的 `bundles` 已包含本插件。

**页签里显示「找不到 Glyph 入口」/「找不到 Rscript」**
按第四节配好两个路径，然后重启 DSH（或调 `POST /config`）。

**Glyph 起不来但 curl /status 显示 running=false**
看 `error` 字段。常见原因：R 包缺失（先跑一次 `Rscript run.R --port 4321` 看报错）、
端口被占用（插件会自动换端口，但 `appPort` 指定的端口若被占则退回随机端口）。

**改了 `lib/index.js` 不生效**
宿主侧是 Node 模块，有缓存，必须重启 DSH。浏览器半（`lib/client.js`）硬刷新即可。

**数据存在哪**
存放在 `GLYPH_DATADIR`（或配置里的 `dataDir`）指向的目录：`pins.json`、`pins/`、`userdata/`、
`edits.json`。默认取 DSH 进程的工作目录。

---

## 七、卸载

```bash
dsh plugin --profile desktop remove dsh-plugin-glyph
```

或从 profile 的 `package.json` 里删掉 `dependencies` 与 `bundles` 中对应项，再 `pnpm install`。
Glyph 的数据目录不受影响，可手动删除。
