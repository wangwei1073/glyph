// 单独验证插件宿主半：加载 → apply → 控制服务 + Glyph 进程 → 自动清理退出
// 用法: node tools/test_host.mjs [--negative]
//   --negative  只跑只读插件目录的 fail-closed 回归（不启动 R）
// 成功标准: 所有检查通过后自动 stop + 关闭控制服务 + 退出码 0；任何检查失败或超时退出码 1。
// 环境变量: GLYPH_TEST_TIMEOUT（总超时毫秒，默认 120000）、GLYPH_HOME / GLYPH_RSCRIPT（同插件）。
import { spawn } from 'node:child_process'
import {
  copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, unlinkSync, writeFileSync
} from 'node:fs'
import { createConnection, createServer } from 'node:net'
import { homedir, tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const SELF = fileURLToPath(import.meta.url)
const ROOT = resolve(dirname(SELF), '..')
const TIMEOUT_MS = Number(process.env.GLYPH_TEST_TIMEOUT || 120000)
const START_TIMEOUT_MS = Math.min(60000, Math.max(10000, TIMEOUT_MS - 20000))
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
let activeDispose = null
let activeRestore = null
let activeDataDir = null
let activeNegDir = null
let ISOLATED = process.env.GLYPH_TEST_ISOLATED === '1'

/** 强制退出（watchdog/信号/异常）前同步清掉本子进程创建的临时数据目录。 */
function cleanupChildTemps() {
  for (const d of [activeDataDir, activeNegDir]) {
    if (!d) continue
    try { rmSync(d, { recursive: true, force: true }) } catch { /* 忽略 */ }
  }
  activeDataDir = null
  activeNegDir = null
}

// ---- 隔离运行：隔离 HOME/USERPROFILE，绝不读写真实 ~/.dsh（配置/token/工作区/日志）----
// 父进程只负责：备份待观察文件 → 在临时 HOME 下重跑本脚本 → 无论正常/异常/信号都恢复。
if (!ISOLATED) {
  const tempHome = mkdtempSync(join(tmpdir(), 'glyph-host-home-'))
  // 正向/负向测试的临时数据目录由父进程预先创建并跟踪，子进程被强杀时父进程仍可清理
  const tempDataDir = mkdtempSync(join(tmpdir(), 'glyph-host-test-'))
  const tempNegDir = mkdtempSync(join(tmpdir(), 'glyph-readonly-test-'))
  mkdirSync(join(tempHome, '.dsh'), { recursive: true })
  const realHome = homedir()
  const watched = [
    join(ROOT, 'plugin', 'lib', 'client.js'),
    join(realHome, '.dsh', 'glyph-workspace.txt'),
    join(realHome, '.dsh', 'glyph-plugin.json')
  ].map((f) => ({ f, prev: existsSync(f) ? readFileSync(f) : null }))
  const restore = () => {
    for (const { f, prev } of watched) {
      try {
        if (prev === null) {
          // 用 unlinkSync：部分 Node/Windows 路径（如含 #）上 rmSync 会静默不删文件
          if (existsSync(f)) unlinkSync(f)
        } else if (!existsSync(f) || !readFileSync(f).equals(prev)) {
          mkdirSync(dirname(f), { recursive: true })
          writeFileSync(f, prev)
        }
      } catch { /* 恢复失败不掩盖测试结果 */ }
    }
  }
  const cleanupAll = () => {
    restore()
    for (const d of [tempHome, tempDataDir, tempNegDir]) {
      try { rmSync(d, { recursive: true, force: true }) } catch { /* 忽略 */ }
    }
  }
  let child = null
  let leaving = false
  const leave = (code) => {
    if (leaving) return
    leaving = true
    try { child?.kill() } catch { /* 忽略 */ }
    cleanupAll()
    process.exit(code)
  }
  for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    try { process.once(sig, () => leave(1)) } catch { /* 平台不支持该信号 */ }
  }
  process.once('exit', cleanupAll)
  const env = {
    ...process.env, HOME: tempHome, USERPROFILE: tempHome, GLYPH_TEST_ISOLATED: '1',
    GLYPH_TEST_DATADIR: tempDataDir, GLYPH_TEST_NEGDIR: tempNegDir
  }
  const code = await new Promise((resolve) => {
    child = spawn(process.execPath, [SELF, ...process.argv.slice(2)], {
      env, stdio: 'inherit', windowsHide: true
    })
    child.once('error', (e) => {
      console.error('[test] 无法启动隔离子进程：', e && e.message || e)
      resolve(1)
    })
    child.once('exit', (c, sig) => resolve(typeof c === 'number' ? c : (sig ? 1 : 1)))
  })
  leaving = true
  cleanupAll()
  process.exit(code)
}

// 子进程内的信号兜底：同步恢复 client.js 后退出（不等待异步 dispose）
let emergencyDone = false
for (const sig of ['SIGINT', 'SIGTERM']) {
  try {
    process.once(sig, () => {
      if (emergencyDone) return
      emergencyDone = true
      try { activeRestore?.() } catch { /* 忽略 */ }
      try { cleanupChildTemps() } catch { /* 忽略 */ }
      try { Promise.resolve(activeDispose?.()).catch(() => {}) } catch { /* 忽略 */ }
      process.exit(1)
    })
  } catch { /* 忽略 */ }
}

function freePort() {
  return new Promise((res, rej) => {
    const s = createServer()
    s.once('error', rej)
    s.listen(0, '127.0.0.1', () => {
      const port = s.address().port
      s.close(() => res(port))
    })
  })
}

function canConnect(port, timeoutMs = 800) {
  return new Promise((res) => {
    const sock = createConnection({ host: '127.0.0.1', port })
    let done = false
    const finish = (v) => { if (done) return; done = true; sock.destroy(); res(v) }
    sock.setTimeout(timeoutMs, () => finish(false))
    sock.once('connect', () => finish(true))
    sock.once('error', () => finish(false))
  })
}

async function waitPortClosed(port, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    if (!(await canConnect(port, 300))) return true
    await sleep(100)
  }
  return false
}

async function expectHttp(label, url, opts, expectedStatus) {
  const r = await fetch(url, { ...opts, signal: AbortSignal.timeout(5000) })
  await r.arrayBuffer().catch(() => {})
  if (r.status !== expectedStatus) throw new Error(`${label}: 期望 HTTP ${expectedStatus}，实际 ${r.status}`)
  console.log(`[test] PASS ${label} -> HTTP ${r.status}`)
}

async function runPositive() {
  const port = await freePort()
  const inheritedDataDir = process.env.GLYPH_TEST_DATADIR || ''
  const dataDir = inheritedDataDir || mkdtempSync(join(tmpdir(), 'glyph-host-test-'))
  if (inheritedDataDir) mkdirSync(dataDir, { recursive: true })
  activeDataDir = dataDir
  process.env.GLYPH_HOME = ROOT
  process.env.GLYPH_PORT = String(port)
  process.env.GLYPH_APP_PORT = '0'      // 让 Glyph 端口自动选空闲端口，避免和正在运行的真实实例冲突
  process.env.GLYPH_DATADIR = dataDir
  // 测试会按测试端口重写 plugin/lib/client.js；先备份，结束后恢复，避免影响本机正在用的 DSH 插件
  const clientFile = join(ROOT, 'plugin', 'lib', 'client.js')
  const prevClient = existsSync(clientFile) ? readFileSync(clientFile) : null
  let restoredClient = false
  const restoreClient = () => {
    if (restoredClient) return
    restoredClient = true
    try {
      if (prevClient !== null) writeFileSync(clientFile, prevClient)
      else if (existsSync(clientFile)) unlinkSync(clientFile)
    } catch { /* 恢复失败不影响退出码 */ }
  }
  activeRestore = restoreClient
  const mod = await import(pathToFileURL(join(ROOT, 'plugin', 'lib', 'index.js')).href)
  activeDispose = () => mod.dispose()
  let disposed = false
  try {
    const cleanups = []
    mod.apply({
      effect(fn) {
        const d = fn()
        if (typeof d === 'function') cleanups.push(d)
      }
    })
    if (!cleanups.length) throw new Error('apply() 没有通过 ctx.effect 注册清理函数')
    console.log('[test] plugin applied (controlPort=' + port + ')')

    // 生成的 client.js 是浏览器半实际加载的文件：token / 端口必须与本次宿主一致
    if (!existsSync(clientFile)) throw new Error('未生成 plugin/lib/client.js')
    const bundle = readFileSync(clientFile, 'utf8')
    const token = (bundle.match(/^\s*const GLYPH_TOKEN = '([^']+)'.*$/m) || [])[1]
    if (!token) throw new Error('生成的 client.js 缺少 token')
    if (!new RegExp(`^\\s*const CONTROL_PORT = ${port}\\s*$`, 'm').test(bundle)) {
      throw new Error('生成的 client.js 端口与本次控制端口不一致')
    }

    const base = `http://127.0.0.1:${port}`
    const auth = { 'x-glyph-token': token }
    let st = null
    let lastErr = ''
    const deadline = Date.now() + START_TIMEOUT_MS
    while (Date.now() < deadline) {
      let r
      try {
        r = await fetch(base + '/status', { headers: auth, signal: AbortSignal.timeout(2500) })
      } catch (e) {
        lastErr = e && e.message || String(e)
        await sleep(400)
        continue
      }
      const j = await r.json().catch(() => ({}))
      if (!r.ok || !j.ok) throw new Error(`/status 返回 HTTP ${r.status}: ${j.error || ''}`)
      st = j
      if (st.running) break
      if (!st.starting && st.error) throw new Error('Glyph 未就绪：' + st.error)
      await sleep(400)
    }
    if (!st || !st.running) {
      throw new Error(`等待 Glyph 就绪超时（${Math.round(START_TIMEOUT_MS / 1000)}s）` +
        (st && st.error ? '：' + st.error : lastErr ? '：' + lastErr : ''))
    }
    if (st.tokenEnforced !== true || st.controlServer !== true) {
      throw new Error('status 未显示 token 强制/控制服务运行：' + JSON.stringify(st))
    }
    console.log('[test] Glyph 就绪:', st.url)

    // ---- 鉴权 / 来源 / Content-Type 负向回归 + 合法客户端路径 ----
    await expectHttp('无 token GET /status', base + '/status', {}, 403)
    await expectHttp('错误 token GET /status', base + '/status', { headers: { 'x-glyph-token': token + 'x' } }, 403)
    await expectHttp('合法 token + 非白名单 Origin 的 GET', base + '/status',
      { headers: { ...auth, Origin: 'http://evil.example' } }, 403)
    await expectHttp('非白名单 Origin 的预检 OPTIONS', base + '/push',
      { method: 'OPTIONS', headers: { Origin: 'http://evil.example' } }, 403)
    await expectHttp('合法 token + 非白名单 Origin 的 JSON POST', base + '/push',
      { method: 'POST', headers: { ...auth, Origin: 'http://evil.example', 'Content-Type': 'application/json' }, body: '{}' }, 403)
    await expectHttp('无 token 的 text/plain 简单 POST', base + '/push',
      { method: 'POST', headers: { 'Content-Type': 'text/plain' }, body: JSON.stringify({ code: '1+1', run: false }) }, 403)
    await expectHttp('合法 token 但 text/plain POST', base + '/push',
      { method: 'POST', headers: { ...auth, 'Content-Type': 'text/plain' }, body: JSON.stringify({ code: '1+1', run: false }) }, 415)
    await expectHttp('合法 token 但缺失 Content-Type 的 POST', base + '/stop',
      { method: 'POST', headers: auth, body: '{}' }, 415)
    // DSH 渲染层（Origin: null）+ 合法 token + JSON：请求应进入路由（缺 code → 400，证明不是被鉴权/Content-Type 拒绝）
    await expectHttp('白名单 Origin null + 合法 token 的 JSON POST /push（空 body 校验）', base + '/push',
      { method: 'POST', headers: { ...auth, Origin: 'null', 'Content-Type': 'application/json; charset=utf-8' }, body: '{}' }, 400)
    await expectHttp('白名单 Origin null + 合法 token 的 GET /status', base + '/status',
      { headers: { ...auth, Origin: 'null' } }, 200)
    // 预检白名单来源应通过
    {
      const r = await fetch(base + '/push', { method: 'OPTIONS', headers: { Origin: 'null' }, signal: AbortSignal.timeout(5000) })
      if (r.status !== 204) throw new Error(`白名单来源 OPTIONS 期望 204，实际 ${r.status}`)
      await r.arrayBuffer().catch(() => {})
      console.log('[test] PASS 白名单来源 OPTIONS 预检 -> HTTP 204')
    }
    // /stop 必须带 JSON Content-Type（与 client.template.js 的 api('/stop', {}) 一致）
    await expectHttp('合法客户端 POST /stop', base + '/stop',
      { method: 'POST', headers: { ...auth, Origin: 'null', 'Content-Type': 'application/json' }, body: '{}' }, 200)
    await sleep(300)
    if (mod.getStatus().running) throw new Error('/stop 后宿主仍报告 running=true')
    await expectHttp('停止 Glyph 后控制服务仍在响应 /status', base + '/status', { headers: auth }, 200)

    // ---- 清理：走 ctx.effect 注册的 cleanup，控制端口必须释放 ----
    for (const fn of cleanups) fn()
    if (!(await waitPortClosed(port))) throw new Error('ctx.effect 清理后控制端口仍可连接')
    console.log('[test] PASS ctx.effect 清理关闭控制服务')
    await mod.dispose()
    disposed = true
  } finally {
    if (!disposed) { try { await mod.dispose() } catch { /* 忽略 */ } }
    restoreClient()
    activeRestore = null
    activeDispose = null
    rmSync(dataDir, { recursive: true, force: true })
    if (activeDataDir === dataDir) activeDataDir = null
  }
}

async function runNegative() {
  const inheritedNegDir = process.env.GLYPH_TEST_NEGDIR || ''
  const tmp = inheritedNegDir || mkdtempSync(join(tmpdir(), 'glyph-readonly-test-'))
  if (inheritedNegDir) mkdirSync(tmp, { recursive: true })
  activeNegDir = tmp
  try {
    const libDir = join(tmp, 'plugin', 'lib')
    mkdirSync(libDir, { recursive: true })
    copyFileSync(join(ROOT, 'plugin', 'lib', 'index.js'), join(libDir, 'index.js'))
    copyFileSync(join(ROOT, 'plugin', 'lib', 'client.template.js'), join(libDir, 'client.template.js'))
    // 用同名目录占住 client.js：任何平台写文件都会失败（等价于只读插件目录）
    mkdirSync(join(libDir, 'client.js'))
    const port = await freePort()
    process.env.GLYPH_HOME = ROOT
    process.env.GLYPH_PORT = String(port)
    process.env.GLYPH_APP_PORT = '0'
    process.env.GLYPH_DATADIR = join(tmp, 'data')
    const mod = await import(pathToFileURL(join(libDir, 'index.js')).href + '?t=' + Date.now())
    activeDispose = () => mod.dispose()
    let cleaned = false
    try {
      const cleanups = []
      mod.apply({
        effect(fn) {
          const d = fn()
          if (typeof d === 'function') cleanups.push(d)
        }
      })
      const st = mod.getStatus()
      if (!/不可写|client\.js/.test(st.error || '')) {
        throw new Error('未记录明确的 lastError：' + JSON.stringify(st))
      }
      if (st.running || st.controlServer || st.controlState !== 'error' || st.needsReload !== true) {
        throw new Error('fail-closed 状态不正确：' + JSON.stringify(st))
      }
      if (st.tokenEnforced !== true) throw new Error('token 不应被清空：' + JSON.stringify(st))
      if (await canConnect(port)) throw new Error('client.js 写入失败后控制服务仍在监听（fail open）！')
      let reached = false
      try {
        const r = await fetch(`http://127.0.0.1:${port}/status`, { signal: AbortSignal.timeout(1000) })
        reached = r.ok
        await r.arrayBuffer().catch(() => {})
      } catch { reached = false }
      if (reached) throw new Error('无 token 的控制服务仍可访问 (fail open)')
      console.log('[test] PASS fail-closed：' + st.error)
      for (const fn of cleanups) fn()
      await mod.dispose()
      cleaned = true
    } finally {
      if (!cleaned) { try { await mod.dispose() } catch { /* 忽略 */ } }
      activeDispose = null
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true })
    if (activeNegDir === tmp) activeNegDir = null
  }
}

let exitCode = 0
const watchdog = setTimeout(() => {
  console.error(`[test] 超过 ${TIMEOUT_MS}ms 未完成，强制清理退出`)
  const finish = () => {
    try { activeRestore?.() } catch { /* 忽略 */ }
    cleanupChildTemps()
    process.exit(1)
  }
  Promise.resolve().then(() => activeDispose?.()).catch(() => {}).finally(finish)
  setTimeout(finish, 4000).unref?.()
}, TIMEOUT_MS)

try {
  if (!process.argv.includes('--negative')) await runPositive()
  await runNegative()
  console.log('[test] 全部通过')
} catch (e) {
  exitCode = 1
  console.error('[test] 失败:', e && e.stack || e)
  try { await activeDispose?.() } catch { /* 忽略 */ }
  try { activeRestore?.() } catch { /* 忽略 */ }
  cleanupChildTemps()
} finally {
  clearTimeout(watchdog)
  try { activeRestore?.() } catch { /* 忽略 */ }
  cleanupChildTemps()
  // 显式退出：undici keep-alive 连接等不再阻塞测试进程
  process.exit(exitCode)
}
