// Glyph DSH 插件 —— 宿主半（Node）
//
// 职责：
//   1. 管理 Glyph 的 R 服务进程（启动 / 健康检查 / 退出 / 心跳）
//   2. 起一个本地控制服务，供浏览器半调用（start / stop / status / push）
//
// 为什么要有控制服务：
//   浏览器半无法启动进程，而 Glyph 是一个常驻的 R 进程，
//   两者需要一个通道。用本地 HTTP 最简单，也便于外部调试（curl）。
//
// 安全模型（重要）：
//   控制服务只绑 127.0.0.1，且所有路由无条件要求 x-glyph-token 头。
//   token 由宿主生成一次、持久化在配置文件里，并在启动时回写进 lib/client.js
//   （浏览器半没有文件系统权限，只能靠宿主改写源文件把 token 交到它手里；
//   token 绝不经 HTTP 提供，因此被 CORS 放行的来源也拿不到它）。
//   Origin 白名单只对非公网来源放行（file:// 的 null、127.0.0.1/localhost、配置允许的来源）：
//   除 OPTIONS 预检外，所有携带 Origin 的请求也要过同一白名单；所有 POST 必须是
//   application/json（text/plain 等简单请求在读请求体前就被拒绝）。
//   若 client.js 无法回写（只读安装目录、磁盘满等），则 fail closed：
//   不启动控制服务、不启动 Glyph，记录 state.lastError 并让 DSH 继续运行；
//   绝不把服务降级成无 token 校验。
//
// 配置（环境变量，都有默认值）：
//   GLYPH_HOME      Glyph 安装目录     默认自动探测
//   GLYPH_RSCRIPT   Rscript 可执行文件  默认自动探测
//   GLYPH_PORT      控制服务端口        默认 4399
//   GLYPH_DATADIR   项目目录（数据存放） 默认取 DSH 工作区，再退回 process.cwd()
//   配置文件 ~/.dsh/glyph-plugin.json 还支持 token（自动生成，勿手填）与
//   allowedOrigins（额外放行的 CORS 来源数组，仅当 DSH 渲染层不是 file:// 时才需要）

import { spawn, execFileSync } from 'node:child_process'
import { createServer } from 'node:http'
import { existsSync, readFileSync, writeFileSync, readdirSync } from 'node:fs'
import { createServer as createNetServer } from 'node:net'
import { randomUUID, timingSafeEqual } from 'node:crypto'
import { homedir } from 'node:os'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

// ---- 配置 ----
// 优先级：环境变量 > 配置文件 > 自动探测
// 配置文件：~/.dsh/glyph-plugin.json  { "glyphHome": "...", "rscript": "...", "port": 4399, "appPort": 4321 }
const CONFIG_FILE = join(homedir(), '.dsh', 'glyph-plugin.json')
const PLUGIN_DIR = dirname(dirname(fileURLToPath(import.meta.url)))

function readConfigFile() {
  try {
    const obj = JSON.parse(readFileSync(CONFIG_FILE, 'utf8'))
    return (obj && typeof obj === 'object') ? obj : {}
  } catch { return {} }
}

/** 在若干候选位置里找 Rscript.exe */
function detectRscript() {
  // 1) PATH 里能直接找到
  try {
    const out = execFileSync(process.platform === 'win32' ? 'where' : 'which',
      ['Rscript'], { encoding: 'utf8', timeout: 4000 })
    const first = out.split(/\r?\n/).map(s => s.trim()).filter(Boolean)[0]
    if (first && existsSync(first)) return first
  } catch { /* 继续 */ }
  // 2) 常见安装目录
  const roots = [
    'C:/Program Files/R', 'C:/Program Files (x86)/R',
    'D:/R', 'E:/R', '/usr/lib/R', '/usr/local/lib/R', '/Library/Frameworks/R.framework/Resources'
  ]
  for (const root of roots) {
    if (!existsSync(root)) continue
    let entries = []
    try { entries = readdirSync(root).sort().reverse() } catch { continue }
    for (const e of entries) {
      const cands = [
        join(root, e, 'bin', 'x64', 'Rscript.exe'),
        join(root, e, 'bin', 'Rscript.exe'),
        join(root, e, 'bin', 'Rscript')
      ]
      for (const c of cands) if (existsSync(c)) return c
    }
    const direct = join(root, 'bin', 'Rscript')
    if (existsSync(direct)) return direct
  }
  return ''
}

/** 在若干候选位置里找 Glyph 的 run.R */
function detectHome() {
  const cands = [
    process.env.GLYPH_HOME || '',
    // 插件放在仓库内部时的常见布局：<repo>/plugin/lib/index.js
    join(PLUGIN_DIR, '..', '..'),
    join(PLUGIN_DIR, '..'),
    join(homedir(), 'ggplot-gui'),
    join(homedir(), 'Documents', 'ggplot-gui')
  ]
  for (const c of cands) {
    if (!c) continue
    try { if (existsSync(join(c, 'run.R'))) return c.replace(/\\/g, '/') } catch { /* 忽略 */ }
  }
  return ''
}

function loadConfig() {
  const f = readConfigFile()
  return {
    home: process.env.GLYPH_HOME || f.glyphHome || detectHome(),
    rscript: process.env.GLYPH_RSCRIPT || f.rscript || detectRscript(),
    controlPort: Number(process.env.GLYPH_PORT || f.port || 4399),
    glyphPort: Number(process.env.GLYPH_APP_PORT || f.appPort || 4321),
    dataDir: process.env.GLYPH_DATADIR || f.dataDir || ''
  }
}

const DEFAULTS = loadConfig()

// ---- token（控制服务的访问凭证）----
// 生成一次、持久化到配置文件；启动时由 generateClientBundle 写进生成的 client.js。
function ensureToken() {
  const f = readConfigFile()
  if (typeof f.token === 'string' && f.token) return f.token
  const t = randomUUID()
  try {
    writeFileSync(CONFIG_FILE, JSON.stringify({ ...f, token: t }, null, 2), 'utf8')
  } catch { /* 写不进时每次启动生成新的内存 token；client 回写若失败会 fail closed */ }
  return t
}

/** 把控制端口 / token 回写进 lib/client.js（浏览器半从同一目录加载它）。 */
// 从模板生成浏览器半的 bundle。
//
// 为什么要有模板：token 是运行时生成的密钥，必须让浏览器半拿到它才能调用控制服务。
// 早期做法是直接改写 lib/client.js（受版本控制的源文件）——
// 结果每跑一次插件，git status 就脏一行 token，一不小心就会把密钥提交进仓库。
// 现在留 client.template.js（入库、占位值为空），生成物 client.js 只存在于磁盘、
// 已加入 .gitignore，源文件永远保持干净。
// 成功返回空串；失败返回可读的错误原因（调用方据此 fail closed）。
function generateClientBundle(token, controlPort) {
  try {
    const dir = dirname(fileURLToPath(import.meta.url))
    const tplFile = join(dir, 'client.template.js')
    const outFile = join(dir, 'client.js')
    let src
    try {
      src = readFileSync(tplFile, 'utf8')
    } catch {
      // 没有模板（老版本安装）→ 退化为直接读现有文件，保持向后兼容
      try {
        src = readFileSync(outFile, 'utf8')
      } catch (e2) {
        return `读取模板与现有 client.js 均失败：${String(e2 && e2.message || e2)}`
      }
    }
    const portRe = /^(\s*)const CONTROL_PORT = \d+.*$/m
    const tokenRe = /^(\s*)const GLYPH_TOKEN = '[^']*'.*$/m
    // 占位行没匹配到 → 模板版本与宿主不一致，不能保证客户端带上 token
    if (!portRe.test(src) || !tokenRe.test(src)) return 'client.template.js 缺少 CONTROL_PORT / GLYPH_TOKEN 占位行'
    const next = src
      .replace(portRe, `$1const CONTROL_PORT = ${controlPort}`)
      .replace(tokenRe, `$1const GLYPH_TOKEN = '${token}'`)
    if (!next.includes(`const GLYPH_TOKEN = '${token}'`)) return '生成 client.js 失败：token 未写入'
    writeFileSync(outFile, next, 'utf8')
    return ''
  } catch (e) {
    return String(e && e.message || e)
  }
}

// 记住上次选的项目目录（只在用户显式指定过之后才写）
const WS_FILE = join(homedir(), '.dsh', 'glyph-workspace.txt')

// 浏览器半的调试日志：客户端把加载/报错写回宿主，方便在没有开发者工具时定位问题
const CLIENT_LOG = join(homedir(), '.dsh', 'glyph-client.log')

function appendClientLog(obj) {
  try {
    const line = JSON.stringify({ at: new Date().toISOString(), ...obj }) + '\n'
    writeFileSync(CLIENT_LOG, line, { flag: 'a' })
  } catch { /* 忽略 */ }
}

function readClientLog(limit) {
  try {
    const txt = readFileSync(CLIENT_LOG, 'utf8')
    return txt.split('\n').filter(Boolean).slice(-limit).join('\n')
  } catch {
    return ''
  }
}

function loadSavedDir() {
  try {
    const d = readFileSync(WS_FILE, 'utf8').trim()
    return d || ''
  } catch { return '' }
}

function saveDir(dir) {
  try { writeFileSync(WS_FILE, dir, 'utf8') } catch { /* 忽略 */ }
}

// ---- 运行时状态（模块级：一个 DSH 进程只有一个 Glyph 实例）----
const state = {
  child: null,        // R 进程
  port: 0,            // Glyph 端口
  starting: false,
  startEpoch: 0,      // 每次 stop() 递增：旧 epoch 的在飞启动必须放弃，不能起心跳/覆盖新启动
  startPromise: null, // 当前启动尝试（可能包含等待被 stop 中止的旧尝试退出）
  startAttemptEpoch: -1,
  lastError: '',
  workspace: '',      // 当前项目目录
  controlPort: DEFAULTS.controlPort,
  server: null,
  token: '',          // 控制服务访问凭证；为空时拒绝启动控制服务（fail closed）
  controlState: 'stopped', // stopped | listening | error
  needsReload: false, // true 表示需要用户把插件移到可写目录并重新加载 DSH
  hbTimer: null       // 心跳定时器（宿主 → Glyph /api/heartbeat）
}

/** 挑一个空闲端口，避免和用户自己的 Glyph 实例冲突。 */
function freePort() {
  return new Promise((resolve, reject) => {
    const srv = createNetServer()
    srv.unref()
    srv.on('error', reject)
    srv.listen(0, '127.0.0.1', () => {
      const p = srv.address().port
      srv.close(() => resolve(p))
    })
  })
}

/** 指定端口可用就用它，否则退回随机空闲端口。 */
async function pickPort() {
  const want = DEFAULTS.glyphPort
  if (!want) return freePort()
  const ok = await new Promise((resolve) => {
    const srv = createNetServer()
    srv.once('error', () => resolve(false))
    srv.listen(want, '127.0.0.1', () => srv.close(() => resolve(true)))
  })
  return ok ? want : freePort()
}

/** 轮询 /api/meta，直到服务就绪或超时。 */
async function waitReady(port, timeoutMs = 45000, shouldAbort = null) {
  const t0 = Date.now()
  while (Date.now() - t0 < timeoutMs) {
    if (shouldAbort && shouldAbort()) return false
    let r = null
    try {
      r = await fetch(`http://127.0.0.1:${port}/api/meta`, { signal: AbortSignal.timeout(2000) })
    } catch { /* 还没起来 */ }
    // fetch 在飞期间 stop()/子进程 exit 可能已发生：响应成功也必须先复查，不能直接起心跳
    if (shouldAbort && shouldAbort()) return false
    if (r && r.ok) return true
    if (shouldAbort && shouldAbort()) return false
    await new Promise(r => setTimeout(r, 500))
  }
  return false
}

/** 实际启动一次子进程（只由 start() 的队列串行调用）。 */
async function runStartAttempt(dir, epoch) {
  const aborted = () => epoch !== state.startEpoch
  if (!aborted()) state.lastError = ''
  try {
    const runR = join(DEFAULTS.home || '.', 'run.R')
    if (!DEFAULTS.home || !existsSync(runR)) {
      throw new Error(
        `找不到 Glyph 入口（run.R）。\n` +
        `当前配置的 Glyph 目录：${DEFAULTS.home || '(未设置)'}\n` +
        `请设置环境变量 GLYPH_HOME，或写入配置文件 ${CONFIG_FILE}：` +
        `{"glyphHome":"<Glyph 目录>","rscript":"<Rscript 路径>"}`
      )
    }
    if (!DEFAULTS.rscript || !existsSync(DEFAULTS.rscript)) {
      throw new Error(
        `找不到 Rscript。当前值：${DEFAULTS.rscript || '(未检测到)'}\n` +
        `请把 R 加入 PATH，或写入配置文件 ${CONFIG_FILE}：` +
        `{"glyphHome":"<Glyph 目录>","rscript":"<Rscript 路径>"}`
      )
    }

    const port = await pickPort()
    if (aborted()) return status()
    const ws = dir || state.workspace || DEFAULTS.dataDir || loadSavedDir() || DEFAULTS.home
    state.workspace = ws
    if (dir) saveDir(dir)

    const args = ['run.R', '--port', String(port), '--no-browser', '--data-dir', ws,
      // 心跳自监：宿主每隔几秒 ping 一次 /api/heartbeat；DSH 退出后没人 ping，
      // 超过 --heartbeat-timeout（120 秒，容忍 R 渲染/装包期间的短暂卡顿）R 进程会自行结束，
      // 避免宿主崩溃后留下孤儿 R 服务（run.R 专为插件实现的机制，这里必须接上）
      '--heartbeat', '--heartbeat-timeout', '120']
    const child = spawn(DEFAULTS.rscript, args, {
      cwd: DEFAULTS.home,
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe']
    })
    state.child = child
    state.port = port

    // 收集输出，出错时能看到原因
    let errBuf = ''
    child.stderr?.on('data', (b) => { errBuf = (errBuf + b.toString()).slice(-4000) })
    child.stdout?.on('data', () => {})
    child.on('error', (e) => {
      // 异步 spawn 失败（POSIX 上存在但不可执行/无权限等）只发 error 事件、不走 exit；
      // 必须有监听器，否则 EventEmitter 会抛未捕获异常直接打崩 DSH 宿主。
      const msg = String(e && e.message || e)
      if (!state.lastError) state.lastError = `Glyph 进程启动失败：${msg}`
      if (state.child === child) {
        stopHeartbeat()
        state.child = null
        state.port = 0
      }
    })
    child.on('exit', (code) => {
      // 只清理属于这个子进程的状态：stop() 后立刻重启时，旧进程的 exit 可能晚于新进程启动
      if (state.child !== child) return
      stopHeartbeat()
      state.child = null
      if (!state.lastError && (code !== 0 || state.starting)) {
        state.lastError = `Glyph 进程退出（code=${code}）${errBuf ? '：' + errBuf.slice(-300) : ''}`
      }
      state.port = 0
    })

    const ready = await waitReady(port, 45000,
      () => aborted() || state.child !== child || state.port !== port)
    if (!ready) {
      const stillOwned = state.child === child
      // 保留 error/exit 处理器记录的真实原因；只有确实等到超时才写超时信息
      // （失败已由 handler 清空 state.child；被用户 /stop 主动中止也不算超时错误）
      if (stillOwned && !aborted() && !state.lastError) {
        state.lastError = 'Glyph 启动超时' + (errBuf ? '：' + errBuf.slice(-300) : '')
      }
      if (stillOwned) {
        try { child.kill() } catch { /* 忽略 */ }
        state.child = null
        state.port = 0
      }
    } else {
      // 只有仍是本次启动拥有当前子进程/端口/epoch 才能起心跳；stop() 抢先发生时绝不复活心跳
      if (!aborted() && state.child === child && state.port === port) {
        startHeartbeat(port)
      }
    }
  } catch (e) {
    if (!aborted()) state.lastError = String(e && e.message || e)
  }
  return status()
}

/**
 * 启动 Glyph R 服务。已运行则直接返回。
 * 并发 start 在同一 epoch 内共享同一启动 promise；stop() 递增 epoch 并丢弃在飞启动。
 * stop() 之后立即再次 start：等待旧启动退出后，用新 epoch 真正启动自己的子进程（不是只等完返回）。
 */
async function start(dir) {
  if (state.child && state.port && (!dir || dir === state.workspace)) return status()
  // 同一 epoch 的启动在飞：并发调用共享（双击/open 去重）
  if (state.startPromise && state.startAttemptEpoch === state.startEpoch) {
    return state.startPromise
  }
  const prev = state.startPromise
  const epoch = state.startEpoch
  state.starting = true
  const p = (async () => {
    if (prev) { try { await prev } catch { /* 旧启动失败不影响新启动 */ } }
    // 排队等待旧启动期间又被 stop()：本次尝试作废，不再拉起子进程
    if (epoch !== state.startEpoch) return status()
    return runStartAttempt(dir, epoch)
  })()
  state.startPromise = p
  state.startAttemptEpoch = epoch
  try {
    return await p
  } finally {
    if (state.startPromise === p) {
      state.startPromise = null
      state.starting = false
    }
  }
}

/** 心跳：让 Glyph 知道宿主还活着（详见 run.R 的 --heartbeat 说明）。 */
function startHeartbeat(port) {
  stopHeartbeat()
  state.hbTimer = setInterval(() => {
    fetch(`http://127.0.0.1:${port}/api/heartbeat`, { signal: AbortSignal.timeout(3000) })
      .catch(() => { /* 服务忙或正在重启，超时判定交给 R 侧 */ })
  }, 10_000)
}

function stopHeartbeat() {
  if (state.hbTimer) { clearInterval(state.hbTimer); state.hbTimer = null }
}

function stop() {
  // 先递增 epoch：任何在飞/排队的启动从此作废；紧接着的 start() 会排队等旧启动收尾后真正重启。
  state.startEpoch = (state.startEpoch || 0) + 1
  stopHeartbeat()
  if (state.child) {
    try {
      if (process.platform === 'win32' && state.child.pid) {
        // R 会派生渲染/装包子进程，直接 kill 只杀得到父进程 —— 必须整树杀
        execFileSync('taskkill', ['/pid', String(state.child.pid), '/T', '/F'], { stdio: 'ignore' })
      } else {
        state.child.kill()
      }
    } catch { try { state.child.kill() } catch { /* 忽略 */ } }
  }
  state.child = null
  state.port = 0
  return status()
}

function status() {
  return {
    running: !!state.child && !!state.port,
    starting: state.starting,
    port: state.port,
    url: state.port ? `http://127.0.0.1:${state.port}` : '',
    workspace: state.workspace,
    home: DEFAULTS.home,
    rscript: DEFAULTS.rscript,
    configFile: CONFIG_FILE,
    tokenEnforced: !!state.token,
    controlServer: !!state.server,
    controlState: state.controlState,
    needsReload: state.needsReload,
    error: state.lastError
  }
}

/** 关闭控制服务并等待端口释放。可重复调用。 */
export async function stopControlServer() {
  const srv = state.server
  state.server = null
  if (!srv) return
  await new Promise((resolve) => {
    try {
      if (!srv.listening) { srv.close(() => resolve()); return }
      srv.close(() => resolve())
      // 浏览器半 fetch 会复用 keep-alive 连接；主动关掉，避免 server.close 一直等
      srv.closeAllConnections?.()
    } catch {
      resolve()
    }
  })
  if (state.controlState !== 'error') state.controlState = 'stopped'
}

/** 插件完整清理：停 Glyph 子进程（含心跳）并关闭控制服务。可重复调用。 */
export async function dispose() {
  stop()
  await stopControlServer()
}

/** 把代码推给 Glyph 的编辑器。 */
async function push(code, run) {
  if (!status().running) {
    const st = await start()
    if (!st.running) return { ok: false, error: st.error || 'Glyph 未运行' }
  }
  const r = await fetch(`http://127.0.0.1:${state.port}/api/code/push`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json; charset=utf-8' },
    body: JSON.stringify({ code: String(code ?? ''), run: !!run })
  })
  const j = await r.json().catch(() => ({}))
  if (!r.ok || !j.ok) return { ok: false, error: j.error || `HTTP ${r.status}` }
  return { ok: true, seq: j.seq, url: `http://127.0.0.1:${state.port}` }
}

// ---- 控制服务 ----
/** CORS 来源白名单：只放行非公网来源（file:// 渲染层、本机环回、显式配置的来源）。
 *  公网页面（evil.com 等）拿不到 CORS 头：读不了响应、POST 预检也过不去。 */
function originAllowed(origin) {
  if (!origin) return false
  const o = String(origin)
  if (o === 'null') return true   // Electron file:// 渲染层的 fetch
  if (/^http:\/\/(127\.0\.0\.1|localhost)(:\d+)?$/i.test(o)) return true
  const extra = readConfigFile().allowedOrigins
  return Array.isArray(extra) && extra.some(e => String(e) === o)
}

function tokenMatches(got) {
  if (!state.token || typeof got !== 'string') return false
  const a = Buffer.from(got, 'utf8')
  const b = Buffer.from(state.token, 'utf8')
  return a.length === b.length && timingSafeEqual(a, b)
}

function isJsonContentType(req) {
  const ct = String(req.headers['content-type'] || '').split(';')[0].trim().toLowerCase()
  return ct === 'application/json'
}

function json(res, code, obj, origin) {
  const headers = { 'Content-Type': 'application/json; charset=utf-8' }
  if (origin && originAllowed(origin)) {
    // 只回显白名单内的来源，绝不使用 *
    headers['Access-Control-Allow-Origin'] = origin
    headers['Access-Control-Allow-Headers'] = 'Content-Type, X-Glyph-Token'
    headers['Access-Control-Allow-Methods'] = 'GET,POST,OPTIONS'
    headers['Vary'] = 'Origin'
    headers['Cache-Control'] = 'no-store'
  }
  // 204 不允许带响应体
  if (code === 204) { res.writeHead(204, headers); return res.end() }
  res.writeHead(code, headers)
  res.end(JSON.stringify(obj))
}

const MAX_BODY_BYTES = 2 * 1024 * 1024

function httpError(statusCode, message) {
  return Object.assign(new Error(message), { statusCode })
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    // 纵深防御：即使路由漏检，readBody 自身也绝不解析 text/plain 等简单请求
    if (!isJsonContentType(req)) return reject(httpError(415, 'POST 请求必须使用 Content-Type: application/json'))
    const chunks = []
    let size = 0
    req.on('data', c => {
      size += c.length
      if (size > MAX_BODY_BYTES) { reject(httpError(413, '请求体过大')); req.destroy(); return }
      chunks.push(c)
    })
    req.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8')
      if (!raw) return resolve({})
      try { resolve(JSON.parse(raw)) } catch { reject(httpError(400, '请求体不是合法 JSON')) }
    })
    req.on('error', (e) => reject(e))
  })
}

function startControlServer() {
  if (state.server) return true
  if (!state.token) {
    state.controlState = 'error'
    state.needsReload = true
    state.lastError = '控制服务未启动：缺少访问 token（插件目录可能不可写）。请将插件复制到可写目录后重新加载 DSH。'
    return false
  }
  const srv = createServer(async (req, res) => {
    const origin = req.headers.origin || ''
    const url = new URL(req.url || '/', 'http://127.0.0.1')
    const p = url.pathname
    // 预检：只给白名单来源过（公网页面的 JSON POST 在这一步就死掉）
    if (req.method === 'OPTIONS') {
      if (originAllowed(origin)) return json(res, 204, {}, origin)
      return json(res, 403, { ok: false, error: '来源不被允许' })
    }
    // 纵深防御：非 OPTIONS 请求也校验 Origin；没有 Origin 的本地工具（curl）靠下一行的 token 把关
    if (origin && !originAllowed(origin)) {
      return json(res, 403, { ok: false, error: '来源不被允许' })
    }
    // token 校验（GET/POST 所有路由无条件要求，无 token 状态一律拒绝）：token 只存在于配置文件与 client.js，
    // 不经 HTTP 提供，所以即使来源被 CORS 放行也伪造不了它
    if (!tokenMatches(req.headers['x-glyph-token'])) {
      return json(res, 403, {
        ok: false,
        error: 'token 缺失或不匹配（客户端与宿主不同步？重启 DSH 或硬刷新页面）'
      }, origin)
    }
    // POST 必须是 application/json：浏览器跨站简单请求（text/plain）无法触发预检，
    // 这里直接拒绝，readBody 也会再查一次
    if (req.method === 'POST' && !isJsonContentType(req)) {
      return json(res, 415, { ok: false, error: 'POST 请求必须使用 Content-Type: application/json' }, origin)
    }
    try {
      if (p === '/status' && req.method === 'GET') return json(res, 200, { ok: true, ...status() }, origin)
      if (p === '/start' && req.method === 'POST') {
        const b = await readBody(req)
        // 指定了不同目录且正在运行 → 先停再起（切工作区）
        const wantDir = (b.dir && String(b.dir).trim()) || ''
        if (wantDir && state.child && wantDir !== state.workspace) stop()
        return json(res, 200, { ok: true, ...(await start(wantDir || undefined)) }, origin)
      }
      if (p === '/stop' && req.method === 'POST') return json(res, 200, { ok: true, ...stop() }, origin)
      if (p === '/push' && req.method === 'POST') {
        const b = await readBody(req)
        if (!b.code || !String(b.code).trim()) return json(res, 400, { ok: false, error: '缺少 code' }, origin)
        return json(res, 200, { ok: true, ...(await push(b.code, b.run)) }, origin)
      }
      // 配置读写：换机器时不用改代码，写配置文件即可
      if (p === '/config' && req.method === 'GET') {
        return json(res, 200, {
          ok: true,
          configFile: CONFIG_FILE,
          config: {
            glyphHome: DEFAULTS.home,
            rscript: DEFAULTS.rscript,
            appPort: DEFAULTS.glyphPort,
            controlPort: DEFAULTS.controlPort
          }
        }, origin)
      }
      if (p === '/config' && req.method === 'POST') {
        const b = await readBody(req)
        const next = readConfigFile()  // 含 token / allowedOrigins，只改下面三个键，其余原样保留
        if (b.glyphHome !== undefined) next.glyphHome = String(b.glyphHome || '')
        if (b.rscript !== undefined) next.rscript = String(b.rscript || '')
        if (b.appPort !== undefined) next.appPort = Number(b.appPort) || 4321
        try {
          writeFileSync(CONFIG_FILE, JSON.stringify(next, null, 2), 'utf8')
        } catch (e) {
          return json(res, 500, { ok: false, error: '写配置文件失败：' + String(e && e.message || e) }, origin)
        }
        if (b.glyphHome !== undefined) DEFAULTS.home = String(b.glyphHome || '')
        if (b.rscript !== undefined) DEFAULTS.rscript = String(b.rscript || '')
        if (b.appPort !== undefined) DEFAULTS.glyphPort = Number(b.appPort) || 4321
        // 路径变了要重启才生效
        stop()
        return json(res, 200, { ok: true, configFile: CONFIG_FILE, ...(await start()) }, origin)
      }
      // 浏览器半上报的调试事件
      if (p === '/log' && req.method === 'POST') {
        const b = await readBody(req)
        appendClientLog(b)
        return json(res, 200, { ok: true }, origin)
      }
      if (p === '/log' && req.method === 'GET') {
        const n = Number(url.searchParams.get('n') || 60)
        return json(res, 200, { ok: true, text: readClientLog(n) }, origin)
      }
      return json(res, 404, { ok: false, error: 'not found' }, origin)
    } catch (e) {
      return json(res, Number(e && e.statusCode) || 500, { ok: false, error: String(e && e.message || e) }, origin)
    }
  })
  srv.on('error', (e) => {
    state.lastError = `控制服务端口 ${state.controlPort} 不可用：${e.message}`
    state.controlState = 'error'
    if (state.server === srv) state.server = null
  })
  srv.listen(state.controlPort, '127.0.0.1', () => {
    if (state.server === srv) state.controlState = 'listening'
  })
  state.server = srv
  state.controlState = 'starting'
  return true
}

/** 只读状态快照（测试/诊断用；控制服务上的 /status 返回同一份数据）。 */
export { status as getStatus }

/** 仅隔离探针/回归使用的最小启动控制面（不暴露 token/配置写入口）。 */
export const __test = {
  start: (dir) => start(dir),
  stop: () => stop(),
  waitReady: (port, timeoutMs, shouldAbort) => waitReady(port, timeoutMs, shouldAbort),
  heartbeatRunning: () => !!state.hbTimer,
  startEpoch: () => state.startEpoch,
  starting: () => state.starting,
  childPid: () => (state.child && state.child.pid) || null
}

// ---- 插件入口 ----
// cordis 约定：模块要同时导出 name 与 apply（缺少 name 时加载器不会把它当作插件行）。
export const name = 'glyph'

// 注意：cordis 对未在 inject 里声明的服务会直接抛错，所以这里不碰 ctx.workspace，
// 项目目录取「DSH 进程的工作目录」——也就是用户启动 DSH 的项目文件夹。
export function apply(ctx) {
  // 整个启动过程包在 try/catch 里：插件出问题绝不能影响 DSH 自身启动
  const cleanup = () => { dispose().catch(() => { /* 忽略清理错误 */ }) }
  try {
    // token：生成/读取 → 回写 client.js（浏览器半从同一目录加载它，刷新后即持有 token）。
    // 回写失败（只读目录/版本不一致/磁盘满）时 fail closed：不启动控制服务、不启动 Glyph，
    // 把原因记入 state.lastError；DSH 本身继续运行。
    state.token = ensureToken()
    state.lastError = ''
    state.needsReload = false
    const bundleErr = generateClientBundle(state.token, DEFAULTS.controlPort)
    if (bundleErr) {
      state.controlState = 'error'
      state.needsReload = true
      state.lastError =
        `插件目录不可写，无法生成 plugin/lib/client.js（${bundleErr}）。` +
        '为避免启动无鉴权的控制服务，已拒绝启动控制服务与 Glyph。' +
        '请把插件复制到可写目录后重新加载 DSH/重启。'
      console.error('[glyph] ' + state.lastError)
      ctx?.effect?.(() => cleanup)
      return
    }
    if (!startControlServer()) {
      console.error('[glyph] ' + state.lastError)
      ctx?.effect?.(() => cleanup)
      return
    }
    const ws = DEFAULTS.dataDir || loadSavedDir() || DEFAULTS.home
    start(ws).catch(() => { /* 失败信息记录在 status 里 */ })
    ctx?.effect?.(() => cleanup)
  } catch (e) {
    // 记录但不抛出
    state.lastError = String(e && e.message || e)
    state.controlState = 'error'
    state.needsReload = true
    console.error('[glyph] ' + state.lastError)
  }
}
