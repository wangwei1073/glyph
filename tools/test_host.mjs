// 单独验证插件宿主半：加载 → apply → 控制服务 + Glyph 进程 → 自动清理退出
// 用法: node tools/test_host.mjs [--negative]
//   --negative  只跑只读插件目录的 fail-closed 回归（不启动 R）
// 成功标准: 所有检查通过后自动 stop + 关闭控制服务 + 退出码 0；任何检查失败或超时退出码 1。
// 环境变量: GLYPH_TEST_TIMEOUT（总超时毫秒，默认 120000）、GLYPH_HOME / GLYPH_RSCRIPT（同插件）。
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createConnection, createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const TIMEOUT_MS = Number(process.env.GLYPH_TEST_TIMEOUT || 120000)
const START_TIMEOUT_MS = Math.min(60000, Math.max(10000, TIMEOUT_MS - 20000))
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
let activeDispose = null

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
  const dataDir = mkdtempSync(join(tmpdir(), 'glyph-host-test-'))
  process.env.GLYPH_HOME = ROOT
  process.env.GLYPH_PORT = String(port)
  process.env.GLYPH_APP_PORT = '0'      // 让 Glyph 端口自动选空闲端口，避免和正在运行的真实实例冲突
  process.env.GLYPH_DATADIR = dataDir
  // 测试会按测试端口重写 plugin/lib/client.js；先备份，结束后恢复，避免影响本机正在用的 DSH 插件
  const clientFile = join(ROOT, 'plugin', 'lib', 'client.js')
  const prevClient = existsSync(clientFile) ? readFileSync(clientFile) : null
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
    try {
      if (prevClient !== null) writeFileSync(clientFile, prevClient)
      else rmSync(clientFile, { force: true })
    } catch { /* 恢复失败不影响退出码 */ }
    activeDispose = null
    rmSync(dataDir, { recursive: true, force: true })
  }
}

async function runNegative() {
  const tmp = mkdtempSync(join(tmpdir(), 'glyph-readonly-test-'))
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
  }
}

let exitCode = 0
const watchdog = setTimeout(() => {
  console.error(`[test] 超过 ${TIMEOUT_MS}ms 未完成，强制清理退出`)
  Promise.resolve().then(() => activeDispose?.()).catch(() => {}).finally(() => process.exit(1))
  setTimeout(() => process.exit(1), 4000).unref?.()
}, TIMEOUT_MS)

try {
  if (!process.argv.includes('--negative')) await runPositive()
  await runNegative()
  console.log('[test] 全部通过')
} catch (e) {
  exitCode = 1
  console.error('[test] 失败:', e && e.stack || e)
  try { await activeDispose?.() } catch { /* 忽略 */ }
} finally {
  clearTimeout(watchdog)
  // 显式退出：undici keep-alive 连接等不再阻塞测试进程
  process.exit(exitCode)
}
