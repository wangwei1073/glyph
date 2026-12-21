// 前端回归（Node，无需浏览器）：渲染意图/撤销快照/草稿/统计请求门卫/契约与 pinId API/导入取消接线。
// 运行：node tests/test_store_review_fixes.mjs
import { register, createRequire } from 'node:module'
import { readFileSync, writeFileSync, mkdtempSync, rmSync, existsSync } from 'node:fs'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { dirname, join, resolve as pathResolve, isAbsolute } from 'node:path'
import { tmpdir } from 'node:os'

const __dirname = dirname(fileURLToPath(import.meta.url))
const frontend = join(__dirname, '..', 'frontend')
const srcDir = join(frontend, 'src')

// 运行时测试临时目录：element-plus 的 ElMessage 桩（记录 toast 供断言）+ 编译后的 SFC 模块
const TMP = mkdtempSync(join(tmpdir(), 'glyph-store-test-'))
const epStub = join(TMP, 'element-plus-stub.mjs')
writeFileSync(epStub, [
  'export const ElMessage = {',
  '  success: (m) => { (globalThis.__elMessages ||= []).push({ type: "success", m: String(m) }) },',
  '  error: (m) => { (globalThis.__elMessages ||= []).push({ type: "error", m: String(m) }) },',
  '  warning: (m) => { (globalThis.__elMessages ||= []).push({ type: "warning", m: String(m) }) },',
  '  info: (m) => { (globalThis.__elMessages ||= []).push({ type: "info", m: String(m) }) },',
  '  closeAll() {}', '}', ''
].join('\n'))
const epStubUrl = pathToFileURL(epStub).href
const vueUrl = pathToFileURL(join(frontend, 'node_modules', 'vue', 'dist', 'vue.runtime.esm-bundler.js')).href
const reqFromFrontend = createRequire(pathToFileURL(join(frontend, 'package.json')).href)
const { parse: parseSFC, compileScript } = reqFromFrontend('@vue/compiler-sfc')

// 产品源码用 Vite 的无扩展名相对导入；给 Node 补 .js 解析（同 test_theme_default.mjs）；
// element-plus 映射到 ElMessage 桩（组件模板里的 <el-*> 由自定义渲染器当普通节点处理）。
register('data:text/javascript,' + encodeURIComponent(`
const EP = ${JSON.stringify(epStubUrl)}
export async function resolve(specifier, context, nextResolve) {
  if (specifier === 'element-plus') return { url: EP, shortCircuit: true }
  try { return await nextResolve(specifier, context) }
  catch (e) {
    if (specifier.startsWith('.') && !/\\.[a-z0-9]+$/i.test(specifier)) {
      try { return await nextResolve(specifier + '.js', context) } catch (_) { /* fallthrough */ }
    }
    throw e
  }
}
`), import.meta.url)

// ---------- 浏览器环境最小桩 ----------
const mem = new Map()
globalThis.localStorage = {
  getItem: (k) => (mem.has(k) ? mem.get(k) : null),
  setItem: (k, v) => mem.set(k, String(v)),
  removeItem: (k) => mem.delete(k),
  clear: () => mem.clear()
}

const pinia = await import(pathToFileURL(join(frontend, 'node_modules', 'pinia', 'dist', 'pinia.mjs')).href)
const { createPinia, setActivePinia } = pinia
const vue = await import(vueUrl)
const mod = (rel) => import(pathToFileURL(join(srcDir, rel)).href)
const { useSpecStore } = await mod('stores/spec.js')
const { useDataStore } = await mod('stores/data.js')
const { useMetaStore } = await mod('stores/meta.js')
const { createRequestGate } = await mod('statsRequest.js')
const { plannedYPositions, yPositionsChanged } = await mod('sigLayout.js')
const { isTemporalColumnType, table1DefaultVars } = await mod('table1Defaults.js')
const { num, formatEstimate } = await mod('statsShared.js')
const { buildContractPayload, deliverContract, fetchRenderedFigureBlob, CODE_PLOT_CONTRACT_NOTES } = await mod('contractExport.js')
const { scriptExportPinId } = await mod('pinScope.js')
const api = await mod('api.js')

// ---------- 控制台/网络桩 ----------
let pending = []
let calls = []
let auto = null
globalThis.fetch = (url, opts = {}) => {
  let body = null
  try { body = opts && opts.body ? JSON.parse(opts.body) : null } catch { /* 非 JSON */ }
  const req = { url: String(url), body, method: opts && opts.method ? opts.method : 'GET' }
  calls.push(req)
  if (auto) return Promise.resolve(auto(req))
  return new Promise((resolve, reject) => {
    req.resolve = (payload, status = 200) => resolve({ ok: status < 400, status, json: async () => payload })
    req.reject = (e) => reject(e)
    pending.push(req)
  })
}
function resetNet() { pending = []; calls = []; auto = null }
function take(expectedUrl) {
  if (!pending.length) throw new Error('expected a pending request' + (expectedUrl ? ' for ' + expectedUrl : ''))
  const r = pending.shift()
  if (expectedUrl) eq(r.url, expectedUrl, 'pending request url')
  return r
}
const tick = (ms = 0) => new Promise((r) => setTimeout(r, ms))

let pass = 0
let fail = 0
async function test(name, fn) {
  resetNet()
  try { await fn(); pass++; console.log('[OK] ' + name) }
  catch (e) { fail++; console.log('[FAIL] ' + name + '\n       ' + String((e && e.stack) || e).split('\n').slice(0, 4).join('\n       ')) }
}
function ok(cond, label) { if (!cond) throw new Error(label || 'assertion failed') }
function eq(actual, expected, label) {
  if (actual !== expected) throw new Error(`${label || 'eq'}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`)
}

// ---------- 真实 SFC 运行时测试底座：@vue/compiler-sfc 编译 script setup + 自定义渲染器挂载 ----------
const sfcCache = new Map()
const sfcUrl = new Map()
let sfcCounter = 0
async function compileSFC(relOrAbs) {
  const file = isAbsolute(relOrAbs) ? relOrAbs : pathResolve(srcDir, relOrAbs)
  if (sfcCache.has(file)) return sfcCache.get(file)
  const src = readFileSync(file, 'utf8')
  const parsed = parseSFC(src, { filename: file })
  if (parsed.errors && parsed.errors.length) throw new Error('SFC parse error: ' + parsed.errors.map(String).join('; '))
  const out = compileScript(parsed.descriptor, { id: 'test-' + file.replace(/[^a-z0-9]/gi, '_'), inlineTemplate: true })
  // 先递归编译相对 .vue 子组件（如 ImportDialog → RemoteDbPane）
  for (const m of out.content.matchAll(/(?:from\s+|import\s*\(\s*)['"]([^'"]+\.vue)['"]/g)) {
    const dep = m[1].startsWith('.') ? pathResolve(dirname(file), m[1]) : m[1]
    await compileSFC(dep)
  }
  let code = out.content.replace(/(from\s+|import\s*\(\s*)(['"])([^'"]+)\2/g, (whole, pre, q, spec) => {
    let target = null
    if (spec === 'vue') target = vueUrl
    else if (spec === 'element-plus') target = epStubUrl
    else if (spec.startsWith('.')) {
      let p = pathResolve(dirname(file), spec)
      if (p.endsWith('.vue')) target = sfcUrl.get(p)
      else {
        if (!existsSync(p) && existsSync(p + '.js')) p = p + '.js'
        target = pathToFileURL(p).href
      }
    }
    return target ? `${pre}'${target}'` : whole
  })
  const outFile = join(TMP, `sfc-${++sfcCounter}.mjs`)
  writeFileSync(outFile, code)
  const url = pathToFileURL(outFile).href
  sfcUrl.set(file, url)
  const promise = import(url)
  sfcCache.set(file, promise)
  return promise
}

// 最小内存自定义渲染器：把 <el-*> 当普通节点，保存 props/子节点/文本供断言与触发事件
function hostNode(tag) {
  return { tag, props: {}, children: new Map(), parent: null, text: '' }
}
const renderer = vue.createRenderer({
  patchProp(el, key, prev, next) { el.props[key] = next },
  insert(child, parent, anchor) {
    if (child.parent) {
      for (const [k, v] of child.parent.children) if (v === child) child.parent.children.delete(k)
    }
    child.parent = parent
    parent.children.set(Symbol(), child)
  },
  remove(child) {
    if (child.parent) {
      for (const [k, v] of child.parent.children) if (v === child) child.parent.children.delete(k)
      child.parent = null
    }
  },
  createElement(type, isSVG, is, props) { return hostNode(type) },
  createText(text) { const n = hostNode('#text'); n.text = text; return n },
  createComment() { return hostNode('#comment') },
  setText(node, text) { node.text = text },
  setElementText(node, text) { node.text = text; node.children.clear() },
  parentNode(node) { return node.parent },
  nextSibling(node) {
    if (!node.parent) return null
    const arr = [...node.parent.children.values()]
    return arr[arr.indexOf(node) + 1] || null
  },
  querySelector() { return null },
  setScopeId() {},
  cloneNode(node) { return { ...node } },
  insertStaticContent() { return [hostNode('#static'), hostNode('#staticend')] }
})
function collectNodes(node, out = []) {
  if (!node) return out
  if (node.tag) out.push(node)
  if (node.children) for (const c of node.children.values()) collectNodes(c, out)
  return out
}
function subtreeText(node) {
  let s = node && node.tag === '#text' ? String(node.text || '') : (node && node.children && node.children.size ? '' : String((node && node.text) || ''))
  if (node && node.children) for (const c of node.children.values()) s += subtreeText(c)
  return s
}
function mountSFC(comp, initial = {}) {
  const state = vue.reactive({ ...initial })
  const errors = []
  const Wrapper = vue.defineComponent({
    setup() {
      return () => {
        const props = { ...state }
        for (const k of Object.keys(state)) props['onUpdate:' + k] = (v) => { state[k] = v }
        return vue.h(comp, props)
      }
    }
  })
  const app = renderer.createApp(Wrapper)
  app.config.warnHandler = () => {}
  app.config.errorHandler = (e) => { errors.push(e) }
  const root = hostNode('root')
  app.mount(root)
  return {
    state, root, app, errors,
    nodes: () => collectNodes(root),
    text: () => collectNodes(root).map((n) => (n.tag === '#text' ? String(n.text || '') : String(n.text || ''))).join(' '),
    tagNodes: (tag) => collectNodes(root).filter((n) => n.tag === tag),
    findButton: (...words) => collectNodes(root).find((n) => n.tag === 'el-button' &&
      words.some((w) => subtreeText(n).includes(w))),
    flush: async (ms = 0) => {
      await Promise.resolve(); await vue.nextTick()
      if (ms) await tick(ms)
      await vue.nextTick()
    }
  }
}
const flushSFC = async (ctx, ms = 5) => {
  await Promise.resolve(); await vue.nextTick()
  if (ms) await tick(ms)
  await vue.nextTick()
}

// ---------- 产品 store 测试夹具 ----------
function freshStore() {
  setActivePinia(createPinia())
  const s = useSpecStore()
  const d = useDataStore()
  const m = useMetaStore()
  m.geomByName = {
    point: { name: 'point', aes: { required: ['x', 'y'] } },
    col: { name: 'col', aes: { required: ['x', 'y'] } }
  }
  m.layerAes = (g) => (m.geomByName[g] && m.geomByName[g].aes.required) || []
  m.layerParams = () => []
  m.layerStatParams = () => []
  m.statParamsOf = () => []
  m.positionParamsOf = () => []
  m.ext = {}
  m.loaded = true
  return { s, d, m }
}
const specPayload = (tag) => ({ ok: true, pngUrl: `/plot/${tag}.png`, png: null, code: `# generated ${tag}`, elapsedMs: 5, warnings: [], messages: [] })
const rawOk = (tag) => ({ ok: true, pngUrl: `/plot/${tag}.png`, elapsedMs: 2, warnings: [], messages: [] })
const rawFail = (msg) => ({ ok: false, error: msg, warnings: [], elapsedMs: 1 })
async function renderedSpec(tag = 'spec1') {
  const ctx = freshStore()
  ctx.s.addLayer('point')
  const p = ctx.s.renderNow()
  const req = take('/api/render')
  req.resolve(specPayload(tag))
  await p
  eq(ctx.s.last.ok, true, 'setup spec render ok')
  eq(ctx.s.last.renderedFromCode, false, 'setup spec render flag')
  return ctx
}

// =====================================================================
// A. 渲染意图：已提交状态与 runCode 临时尝试分离；失败/过期响应回滚
// =====================================================================
await test('A1 单次坏代码失败：回到已提交 spec 意图，保留旧图+错误，下次渲染走 /api/render', async () => {
  const { s } = await renderedSpec('spec1')
  const p = s.runCode('bad_code')
  const req = take('/api/rawrender')
  eq(req.body.code, 'bad_code', 'rawrender code')
  ok(!Object.prototype.hasOwnProperty.call(req.body, 'pinId'), 'no pinId in rawrender body')
  eq(s.codeMode, true, 'provisional codeMode while in flight')
  eq(s.renderMode, 'code', 'provisional renderMode')
  req.resolve(rawFail('parse error'))
  const res = await p
  eq(res.ok, false, 'runCode result ok')
  eq(s.renderMode, 'spec', 'mode restored')
  eq(s.codeMode, false, 'codeMode restored')
  eq(s.codeSource, '', 'codeSource cleared')
  eq(s.codePinId, '', 'codePinId cleared')
  eq(s.last.ok, false, 'last ok false')
  eq(s.last.error, 'parse error', 'last error')
  eq(s.last.pngUrl, '/plot/spec1.png', 'old accepted image kept')
  eq(s.last.renderedFromCode, false, 'old flag spec')
  // 之后仍可编辑并正常重绘
  s.addLayer('col')
  const p2 = s.renderNow()
  const req2 = take('/api/render')
  eq(req2.url, '/api/render', 'manual/next auto render uses spec')
  req2.resolve(specPayload('after-fix'))
  await p2
  eq(s.last.ok, true, 'spec redraw ok')
  eq(s.last.pngUrl, '/plot/after-fix.png', 'spec redraw image')
  eq(s.renderMode, 'spec', 'mode spec after redraw')
})

await test('A2 连续两次坏代码重叠：第二次失败回到已提交 spec，不停留在第一次的临时 codeSource', async () => {
  const { s } = await renderedSpec('specA')
  const pA = s.runCode('bad_1')
  const reqA = take('/api/rawrender')
  eq(reqA.body.code, 'bad_1', 'A code')
  const pB = s.runCode('bad_2')
  const reqB = take('/api/rawrender')
  eq(reqB.body.code, 'bad_2', 'B code')
  // 过期结果：A 成功也不得提交/写 last
  reqA.resolve(rawOk('first-but-stale'))
  const resA = await pA
  eq(resA.ok, true, 'A transport ok')
  eq(s.renderMode, 'code', 'still trying B')
  eq(s.codeSource, 'bad_2', 'still provisional B')
  eq(s.last.pngUrl, '/plot/specA.png', 'stale A did not overwrite last')
  eq(s.last.renderedFromCode, false, 'stale A did not flip flag')
  reqB.resolve(rawFail('parse error B'))
  const resB = await pB
  eq(resB.ok, false, 'B ok false')
  eq(s.renderMode, 'spec', 'restored committed spec mode')
  eq(s.codeSource, '', 'codeSource empty (not bad_1/bad_2)')
  eq(s.codePinId, '', 'pin empty')
  eq(s.last.error, 'parse error B', 'latest error shown')
  eq(s.last.pngUrl, '/plot/specA.png', 'accepted spec image kept')
  eq(s.last.renderedFromCode, false, 'flag spec')
  const p3 = s.renderNow()
  const req3 = take('/api/render')
  eq(req3.url, '/api/render', 'next render uses spec')
  req3.resolve(specPayload('specB'))
  await p3
  eq(s.last.pngUrl, '/plot/specB.png', 'spec redraw overwrites stale error image')
})

await test('A3 第一次成功被第二次失败取代：只认最后被接受状态（回到 spec，不提交第一次）', async () => {
  const { s } = await renderedSpec('spec3')
  const pA = s.runCode('code_first')
  const reqA = take('/api/rawrender')
  const pB = s.runCode('code_second_bad')
  const reqB = take('/api/rawrender')
  reqA.resolve(rawOk('first'))
  await pA
  eq(s.last.pngUrl, '/plot/spec3.png', 'superseded success not shown')
  eq(s.renderMode, 'code', 'B provisional')
  reqB.resolve(rawFail('parse error B'))
  await pB
  eq(s.renderMode, 'spec', 'committed remains spec')
  eq(s.codeSource, '', 'no stale code_first')
  eq(s.codePinId, '', 'no pin')
  eq(s.last.pngUrl, '/plot/spec3.png', 'accepted spec image remains')
  eq(s.last.renderedFromCode, false, 'flag spec')
  eq(s.last.error, 'parse error B', 'error from latest attempt')
})

await test('A4 runCode 在飞时触发 renderNow（手动/尺寸/resize）且两者都失败：回滚到已提交 spec 而不是卡 code', async () => {
  const { s } = await renderedSpec('spec4')
  const pRun = s.runCode('bad_C')
  const reqRun = take('/api/rawrender')
  const pNow = s.renderNow()   // runCode 未占用 rendering 门 → 立即发出（带同一临时代码）
  const reqNow = take('/api/rawrender')
  eq(reqNow.body.code, 'bad_C', 'renderNow renders provisional code')
  reqRun.resolve(rawFail('bad from run'))
  const res = await pRun
  eq(res.ok, false, 'run result')
  // 第一个响应过期（token 已被 renderNow 更新），仍等待 renderNow 的结果
  eq(s.renderMode, 'code', 'still awaiting renderNow result')
  reqNow.resolve(rawFail('bad from renderNow'))
  await pNow
  eq(s.renderMode, 'spec', 'failed renderNow restored committed spec')
  eq(s.codeMode, false, 'codeMode false')
  eq(s.codeSource, '', 'codeSource cleared')
  eq(s.codePinId, '', 'pin cleared')
  eq(s.last.error, 'bad from renderNow', 'latest error preserved')
  eq(s.last.pngUrl, '/plot/spec4.png', 'accepted image kept')
  eq(s.last.renderedFromCode, false, 'flag spec')
  const p3 = s.renderNow()
  const req3 = take('/api/render')
  eq(req3.url, '/api/render', 'next manual render uses spec')
  req3.resolve(specPayload('spec4b'))
  await p3
  eq(s.last.pngUrl, '/plot/spec4b.png', 'recovered')
})

await test('A5 runCode 在飞时 Ctrl+Z（undo）：作废临时尝试并恢复已提交意图，迟到失败不再写状态', async () => {
  const { s } = await renderedSpec('specU')
  eq(s.last.ok, true, 'setup accepted render present')
  const p = s.runCode('bad_U')
  const req = take('/api/rawrender')
  eq(s.codeMode, true, 'provisional code before undo')
  s.undo()
  eq(s.spec.layers.length, 0, 'undo removed layer')
  eq(s.renderMode, 'spec', 'undo invalidated provisional code intent')
  eq(s.codeMode, false, 'codeMode false after undo')
  req.resolve(rawFail('late failure'))
  const res = await p
  eq(res.ok, false, 'late result still returned')
  eq(s.renderMode, 'spec', 'late failure did not flip mode')
  eq(s.codeSource, '', 'late failure did not write codeSource')
  eq(s.last.ok, true, 'last accepted result untouched')
  eq(s.last.error, null, 'late failure did not write error')
  eq(s.last.pngUrl, '/plot/specU.png', 'accepted image untouched')
  eq(s.last.renderedFromCode, false, 'accepted flag still spec')
})

await test('A6 打开代码图 pin 后：已提交 code+pin；编辑坏代码失败回滚到原 pin 代码并继续按 pinId 重渲染', async () => {
  const { s } = freshStore()
  s.addLayer('point')
  s.loadCodePin({ id: 'P1', code: 'plot(df)', pngUrl: '/api/pins/thumb/P1.png' })
  eq(s.renderMode, 'code', 'loadCodePin mode')
  eq(s.codeSource, 'plot(df)', 'loadCodePin code')
  eq(s.codePinId, 'P1', 'loadCodePin pin')
  eq(s.last.renderedFromCode, true, 'thumbnail is code')
  let p = s.renderNow()
  let req = take('/api/rawrender')
  eq(req.body.code, 'plot(df)', 'pin rawrender code')
  eq(req.body.pinId, 'P1', 'pin rawrender pinId')
  req.resolve(rawOk('pin1'))
  await p
  eq(s.last.pngUrl, '/plot/pin1.png', 'pin accepted render')
  // 在代码图模式下运行编辑后的坏代码：沿用已提交 pin 作用域
  p = s.runCode('plot(df) + bad()')
  req = take('/api/rawrender')
  eq(req.body.code, 'plot(df) + bad()', 'edited provisional code')
  eq(req.body.pinId, 'P1', 'edited code inherits pin scope')
  eq(s.codeSource, 'plot(df) + bad()', 'provisional codeSource while in flight')
  req.resolve(rawFail('boom edited'))
  const res = await p
  eq(res.ok, false, 'edited failed')
  eq(s.renderMode, 'code', 'restored code mode')
  eq(s.codeSource, 'plot(df)', 'restored accepted pin code')
  eq(s.codePinId, 'P1', 'restored pin id')
  eq(s.last.renderedFromCode, true, 'last is still accepted code image')
  eq(s.last.pngUrl, '/plot/pin1.png', 'accepted pin image kept')
  eq(s.last.ok, false, 'error flagged on last')
  eq(s.last.error, 'boom edited', 'error text')
  // 再点渲染/尺寸变化：按原 pin 代码+快照重渲染
  p = s.renderNow()
  req = take('/api/rawrender')
  eq(req.body.code, 'plot(df)', 'rerender uses accepted pin code')
  eq(req.body.pinId, 'P1', 'rerender passes pinId')
  req.resolve(rawOk('pin2'))
  await p
  eq(s.last.pngUrl, '/plot/pin2.png', 'pin rerender succeeded')
  eq(s.last.ok, true, 'pin rerender ok')
  eq(s.last.error, null, 'error cleared')
})

await test('A7 runCode 显式 pinId 成功才提交；loadProject 后不传 pinId 时请求体不含 pinId（undefined 不字符串化）', async () => {
  const { s } = await renderedSpec('spec7')
  let p = s.runCode('pinned code', { pinId: 'P2' })
  let req = take('/api/rawrender')
  eq(req.body.pinId, 'P2', 'explicit pin sent')
  req.resolve(rawOk('explicit'))
  await p
  eq(s.renderMode, 'code', 'explicit success mode code')
  eq(s.codeSource, 'pinned code', 'explicit success code')
  eq(s.codePinId, 'P2', 'explicit success pin')
  eq(s.last.renderedFromCode, true, 'explicit success last flag')
  // 下一次无显式 pin 的 runCode 继承已提交 P2
  p = s.runCode('edited pinned')
  req = take('/api/rawrender')
  eq(req.body.pinId, 'P2', 'inherits committed pin')
  req.resolve(rawOk('edited'))
  await p
  eq(s.codePinId, 'P2', 'pin kept on accepted edit')
  // 模拟载入普通代码项目：reset/loadProject 清已提交意图；传 undefined 不产生 pinId
  s.loadProject({ layers: [{ geom: 'point', aes: { x: { map: 'a' }, y: { map: 'b' } }, params: {}, position: { type: '', params: {} } }] })
  eq(s.renderMode, 'spec', 'loadProject resets mode')
  eq(s.codePinId, '', 'loadProject resets codePinId')
  p = s.runCode('project code', { pinId: undefined })
  req = take('/api/rawrender')
  ok(!Object.prototype.hasOwnProperty.call(req.body, 'pinId'), 'undefined pinId omitted from body')
  eq(req.body.code, 'project code', 'project code sent')
  req.resolve(rawOk('proj'))
  await p
  eq(s.codePinId, '', 'project code not pinned')
  eq(s.last.renderedFromCode, true, 'project code accepted')
})

await test('A8 代码图模式 backToSpec/清空：显式退出 code 意图并按 spec 渲染（可编辑、可返回）', async () => {
  const { s } = freshStore()
  s.addLayer('point')
  s.loadCodePin({ id: 'P1', code: 'plot(df)', pngUrl: '/api/pins/thumb/P1.png' })
  const okBack = s.backToSpec()
  eq(okBack, true, 'backToSpec returns true with layers')
  eq(s.renderMode, 'spec', 'mode spec immediately')
  eq(s.codeMode, false, 'codeMode false')
  eq(s.codeSource, '', 'codeSource cleared')
  eq(s.codePinId, '', 'pin cleared')
  eq(s.last.renderedFromCode, false, 'header flag cleared')
  await tick()
  const req = take('/api/render')
  eq(req.url, '/api/render', 'backToSpec renders spec')
  req.resolve(specPayload('back'))
  await tick(5)
  eq(s.last.pngUrl, '/plot/back.png', 'spec image after back')
  eq(s.last.renderedFromCode, false, 'spec flag')
  eq(s.last.ok, true, 'back render ok')
  s.addLayer('col')
  s.renderNow()
  const req2 = take('/api/render')
  req2.resolve(specPayload('back2'))
  await tick(5)
  eq(s.last.pngUrl, '/plot/back2.png', 'editable after return')
})

await test('A9 renderNow 串行门/排队行为保留：渲染中的新请求合并为结束后的再一次', async () => {
  const { s } = freshStore()
  s.addLayer('point')
  const p1 = s.renderNow()
  const req1 = take('/api/render')
  eq(s.rendering, true, 'rendering true')
  const p2 = s.renderNow()
  await p2
  eq(s.renderQueued, true, 'queued flag')
  eq(pending.length, 0, 'no concurrent second render request')
  req1.resolve(specPayload('q1'))
  await p1
  eq(s.last.pngUrl, '/plot/q1.png', 'first result')
  await tick()
  const req2 = take('/api/render')
  eq(s.rendering, true, 'queued rerender started')
  req2.resolve(specPayload('q2'))
  await tick(5)
  eq(s.last.pngUrl, '/plot/q2.png', 'queued rerender result')
  eq(s.last.ok, true, 'queued rerender ok')
  eq(s.rendering, false, 'rendering false after queue drained')
  eq(s.renderQueued, false, 'queue cleared')
  eq(s.renderMode, 'spec', 'mode spec')
})

await test('A10 runCode 返回 accepted/superseded 区分 + 完整完成顺序：后发成功提交，迟到失败静默不改写', async () => {
  const { s } = await renderedSpec('order0')
  const pA = s.runCode('code_A_old')
  const reqA = take('/api/rawrender')
  const pB = s.runCode('code_B_new')
  const reqB = take('/api/rawrender')
  // 后发 B 先完成成功（或先返回）→ accepted
  reqB.resolve(rawOk('B'))
  const resB = await pB
  eq(resB.ok, true, 'B ok')
  eq(resB.accepted, true, 'B accepted')
  eq(resB.superseded, false, 'B not superseded')
  eq(s.codeSource, 'code_B_new', 'B committed')
  eq(s.last.pngUrl, '/plot/B.png', 'B last')
  // 先发 A 迟到失败 → 可区分的过期结果，不写 last/error、不覆盖 B
  reqA.resolve(rawFail('A late failure'))
  const resA = await pA
  eq(resA.ok, false, 'A res ok false')
  eq(resA.superseded, true, 'A marked superseded')
  eq(resA.accepted, false, 'A not accepted')
  eq(resA.error, 'A late failure', 'A error kept for diagnostics')
  eq(s.codeSource, 'code_B_new', 'B still committed after stale A')
  eq(s.last.pngUrl, '/plot/B.png', 'B last untouched')
  eq(s.last.ok, true, 'B ok untouched')
  eq(s.last.error, null, 'no stale error written')
  eq(s.last.renderedFromCode, true, 'B still code flag')
  // AdvancedPanel 接线：superseded 静默，不按 res.ok 弹成功/失败
  const adv = readFileSync(join(srcDir, 'components', 'AdvancedPanel.vue'), 'utf8')
  const iSilent = adv.indexOf('if (res && res.superseded) return')
  const iOk = adv.indexOf('if (res && res.ok)', iSilent)
  const iErr = adv.indexOf('ElMessage.error', iOk)
  ok(iSilent >= 0 && iOk > iSilent && iErr > iOk, 'AdvancedPanel checks superseded before success/error toast')
})

await test('A11 迟到的网络异常（已被 renderNow 取代）也返回 superseded 对象而不抛出/写 last', async () => {
  const { s } = await renderedSpec('order1')
  const pRun = s.runCode('net_bad')
  const reqRun = take('/api/rawrender')
  const pNow = s.renderNow()
  const reqNow = take('/api/rawrender')
  eq(reqNow.body.code, 'net_bad', 'renderNow retries same provisional code')
  reqRun.reject(new Error('network down'))
  const res = await pRun
  eq(res.ok, false, 'late rejection ok false')
  eq(res.superseded, true, 'late rejection superseded')
  eq(res.accepted, false, 'late rejection accepted false')
  eq(res.error, 'network down', 'late rejection error passthrough')
  eq(s.last.error, null, 'late rejection did not write error')
  reqNow.resolve(rawOk('recoveredNet'))
  await pNow
  eq(s.last.pngUrl, '/plot/recoveredNet.png', 'newer render accepted')
  eq(s.codeSource, 'net_bad', 'newer render committed code')
  eq(s.last.renderedFromCode, true, 'successful code rerender accepted')
})

await test('A12 backToSpec 取代在飞 runCode：迟到成功为 superseded 且不写 last/不改回 code 意图', async () => {
  const { s } = await renderedSpec('order2')
  const pRun = s.runCode('provisional_after_back')
  const reqRun = take('/api/rawrender')
  eq(s.codeMode, true, 'provisional code')
  const okBack = s.backToSpec()
  eq(okBack, true, 'backToSpec true (has layers)')
  eq(s.renderMode, 'spec', 'back committed spec immediately')
  const reqSpec = take('/api/render')
  reqRun.resolve(rawOk('staleCode'))
  const res = await pRun
  eq(res.superseded, true, 'runCode superseded by backToSpec')
  eq(res.accepted, false, 'not accepted')
  eq(res.ok, true, 'transport ok preserved')
  eq(s.renderMode, 'spec', 'still spec after stale code success')
  eq(s.codeSource, '', 'no code committed')
  eq(s.last.renderedFromCode, false, 'last not flipped by stale code')
  reqSpec.resolve(specPayload('afterBack'))
  await tick(5)
  eq(s.last.pngUrl, '/plot/afterBack.png', 'backToSpec spec render result')
  eq(s.last.ok, true, 'backToSpec render ok')
})

await test('A13 committedCodeState：慢 runCode 在飞/失败时保存只读已提交意图（不把临时坏代码写入项目）', async () => {
  const { s } = await renderedSpec('projSpec')
  // 已提交 spec；启动慢 runCode（临时 code 意图已安装）
  eq(s.renderMode, 'spec', 'before run: mode spec')
  const pBad = s.runCode('NOT_ACCEPTED_BAD')
  const reqBad = take('/api/rawrender')
  eq(s.renderMode, 'code', 'provisional mode code')
  eq(s.codeSource, 'NOT_ACCEPTED_BAD', 'provisional codeSource')
  let committed = s.committedCodeState
  eq(committed.mode, 'spec', 'committed still spec while provisional in flight')
  eq(committed.isCode, false, 'committed not code')
  eq(committed.codeSource, '', 'committed codeSource empty')
  eq(committed.codePinId, '', 'committed pin empty')
  // App.saveProject 若此刻保存，按 committed 写出的字段应为 spec/null/''/null
  const saveSpecFields = (c) => {
    const isCodePlot = c.mode === 'code' && !!c.codeSource
    return {
      mode: isCodePlot ? 'code' : 'spec',
      code: isCodePlot ? c.codeSource : null,
      codePinId: isCodePlot ? (c.codePinId || '') : '',
      renderOpts: isCodePlot ? c.renderOpts : null
    }
  }
  eq(JSON.stringify(saveSpecFields(committed)), JSON.stringify({ mode: 'spec', code: null, codePinId: '', renderOpts: null }), 'in-flight provisional not saved')
  reqBad.resolve(rawFail('provisional failed'))
  await pBad
  committed = s.committedCodeState
  eq(committed.mode, 'spec', 'after failure committed spec')
  eq(committed.codeSource, '', 'after failure code empty')
  eq(s.renderMode, 'spec', 'mode restored spec')
  // 已提交代码图 pin P1；再启动编辑后的慢 runCode
  s.loadCodePin({ id: 'P1', code: 'plot(original)', pngUrl: '/api/pins/thumb/P1.png' })
  let p = s.renderNow(); let req = take('/api/rawrender'); req.resolve(rawOk('pinAccepted')); await p
  committed = s.committedCodeState
  eq(committed.mode, 'code', 'committed code pin')
  eq(committed.codeSource, 'plot(original)', 'committed pin code')
  eq(committed.codePinId, 'P1', 'committed pin id')
  const edited = 'plot(original) + stop("edited not accepted")'
  const pEdit = s.runCode(edited)
  const reqEdit = take('/api/rawrender')
  eq(reqEdit.body.code, edited, 'edited provisional sent')
  committed = s.committedCodeState
  eq(committed.mode, 'code', 'still committed code')
  eq(committed.codeSource, 'plot(original)', 'save while edited in flight keeps accepted code, not edited')
  eq(committed.codePinId, 'P1', 'accepted pin kept')
  eq(committed.renderOpts.width, s.renderOpts.width, 'committed renderOpts snapshot')
  eq(JSON.stringify(saveSpecFields(committed)), JSON.stringify({ mode: 'code', code: 'plot(original)', codePinId: 'P1', renderOpts: committed.renderOpts }), 'save payload uses committed code/pin/renderOpts')
  // 编辑失败 → 提交状态不变
  reqEdit.resolve(rawFail('edited failed'))
  await pEdit
  committed = s.committedCodeState
  eq(committed.codeSource, 'plot(original)', 'after failed edit committed unchanged')
  eq(s.codeSource, 'plot(original)', 'live restored')
  // 接受的新代码才更新提交状态（继承 pin P1）
  p = s.runCode('plot(accepted2)')
  req = take('/api/rawrender')
  req.resolve(rawOk('accepted2'))
  const rr = await p
  eq(rr.accepted, true, 'new accepted')
  committed = s.committedCodeState
  eq(committed.codeSource, 'plot(accepted2)', 'committed updated on acceptance')
  eq(committed.codePinId, 'P1', 'pin scope retained')
  // App.vue 接线：保存读 committedCodeState，不再读临时 renderMode/codeSource
  const app = readFileSync(join(srcDir, 'App.vue'), 'utf8')
  const iSave = app.indexOf('async function saveProject()')
  const iLoad = app.indexOf('function loadProjectClick()')
  const saveSrc = app.slice(iSave, iLoad)
  ok(saveSrc.includes('const committed = spec.committedCodeState'), 'saveProject reads committedCodeState')
  ok(saveSrc.includes("committed.mode === 'code' && !!committed.codeSource"), 'saveProject mode from committed')
  ok(saveSrc.includes('code: isCodePlot ? committed.codeSource : null'), 'saveProject code from committed')
  ok(saveSrc.includes('codePinId: isCodePlot ? (committed.codePinId') , 'saveProject pin from committed')
  ok(saveSrc.includes('renderOpts: isCodePlot ? committed.renderOpts : null'), 'saveProject renderOpts from committed')
  ok(!saveSrc.includes('spec.renderMode') && !saveSrc.includes('spec.codeSource'), 'saveProject no direct provisional reads')
})

// =====================================================================
// C. setter 先比较/记录快照再创建容器；早退/清空不留新容器
// =====================================================================
await test('C1 setCombineField(style)：首次设置后 undo 回到无 style 的精确快照；空/缺失早退不创建容器', async () => {
  const { s } = freshStore()
  s.addLayer('point')
  delete s.spec.combine.annotation.style
  let before = JSON.stringify(s.spec)
  // 清除不存在的字段：纯空操作，不创建 style、不推历史
  const hist0 = s.history.length
  s.setCombineField('style', 'title_size', null)
  eq(s.history.length, hist0, 'no history for no-op clear')
  eq(JSON.stringify(s.spec), before, 'no style created on no-op clear')
  ok(!Object.prototype.hasOwnProperty.call(s.spec.combine.annotation, 'style'), 'style still absent')
  // 首次设置：快照必须是「无 style」的修改前状态
  s.setCombineField('style', 'title_size', 16)
  eq(s.spec.combine.annotation.style.title_size, 16, 'style value set')
  s.undo()
  eq(JSON.stringify(s.spec), before, 'undo restores exact pre-edit snapshot')
  ok(!Object.prototype.hasOwnProperty.call(s.spec.combine.annotation, 'style'), 'undo removes style container')
  // 整个 annotation 都缺失时：清除早退不创建，设置后 undo 也不留下空 annotation/style
  delete s.spec.combine.annotation
  before = JSON.stringify(s.spec)
  s.setCombineField('style', 'tag_bold', undefined)
  eq(JSON.stringify(s.spec), before, 'missing annotation not created on empty clear')
  ok(!Object.prototype.hasOwnProperty.call(s.spec.combine, 'annotation'), 'annotation still absent')
  s.setCombineField('style', 'tag_bold', true)
  eq(s.spec.combine.annotation.style.tag_bold, true, 'created annotation/style + value')
  s.undo()
  eq(JSON.stringify(s.spec), before, 'undo restores absent annotation exactly')
  ok(!Object.prototype.hasOwnProperty.call(s.spec.combine, 'annotation'), 'annotation absent after undo')
  // layout 缺失时清空不创建容器；设置后 undo 返回缺失
  delete s.spec.combine.layout
  before = JSON.stringify(s.spec)
  s.setCombineField('layout', 'ncol', null)
  eq(JSON.stringify(s.spec), before, 'missing layout not created on empty clear')
  s.setCombineField('layout', 'ncol', 2)
  eq(s.spec.combine.layout.ncol, 2, 'layout value set')
  s.undo()
  eq(JSON.stringify(s.spec), before, 'layout undo restores missing layout')
})

await test('C2 setCombineField(style) 清空最后一个字段移除 style 容器', async () => {
  const { s } = freshStore()
  s.addLayer('point')
  delete s.spec.combine.annotation.style
  s.setCombineField('style', 'title_size', 15)
  s.setCombineField('style', 'title_size', null)
  ok(!Object.prototype.hasOwnProperty.call(s.spec.combine.annotation, 'style'), 'empty style removed after clearing last field')
})

await test('C3 setScaleParam / setGuideParam / setAnnotationParam / setLayerPositionParam：早退/清空不先建空容器，undo 返回缺失容器', async () => {
  const { s } = freshStore()
  s.addLayer('point')
  const layer = s.spec.layers[0]
  // --- layer.position 整个缺失 ---
  delete layer.position
  let before = JSON.stringify(layer)
  s.setLayerPositionParam(0, 'nudge', null)
  eq(JSON.stringify(layer), before, 'missing position: empty clear is no-op')
  ok(!Object.prototype.hasOwnProperty.call(layer, 'position'), 'position not created on empty clear')
  s.setLayerPositionParam(0, 'nudge', 3)
  eq(layer.position.params.nudge, 3, 'position/params created with value')
  s.undo()
  eq(JSON.stringify(s.spec.layers[0]), before, 'undo restores layer without position')
  ok(!Object.prototype.hasOwnProperty.call(s.spec.layers[0], 'position'), 'position absent after undo')
  // --- layer.position 有但 params 缺失 ---
  s.spec.layers[0].position = { type: 'identity' }
  before = JSON.stringify(s.spec.layers[0])
  s.setLayerPositionParam(0, 'nudge', null)
  eq(JSON.stringify(s.spec.layers[0]), before, 'missing position.params: empty clear is no-op')
  s.setLayerPositionParam(0, 'nudge', 2)
  eq(s.spec.layers[0].position.params.nudge, 2, 'position.params created with value')
  s.undo()
  eq(JSON.stringify(s.spec.layers[0]), before, 'undo restores position without params')
  // --- scale.params 缺失 ---
  s.spec.scales.push({ aes: 'fill', type: 'prism', params: undefined, auto: false })
  const sc = s.spec.scales[0]
  before = JSON.stringify(sc)
  s.setScaleParam(0, 'palette', null)
  eq(JSON.stringify(s.spec.scales[0]), before, 'scale missing params: empty clear no-op')
  s.setScaleParam(0, 'palette', 'floral')
  eq(s.spec.scales[0].params.palette, 'floral', 'scale params created with value')
  s.undo()
  eq(JSON.stringify(s.spec.scales[0]), before, 'undo restores scale without params')
  // auto=true 且 params 缺失时清除：只把 auto 置 false，不创建空 params；undo 回 true 且仍无 params
  s.spec.scales[0].auto = true
  before = JSON.stringify(s.spec.scales[0])
  s.setScaleParam(0, 'palette', null)
  eq(s.spec.scales[0].auto, false, 'auto turned off')
  ok(!Object.prototype.hasOwnProperty.call(s.spec.scales[0], 'params'), 'no empty params created by clear')
  s.undo()
  eq(JSON.stringify(s.spec.scales[0]), before, 'undo restores auto=true without params')
  // --- guide.params 缺失 ---
  s.setGuide('fill', { type: 'prism', params: {} })
  delete s.spec.guides.fill.params
  before = JSON.stringify(s.spec.guides.fill)
  s.setGuideParam('fill', 'nudge_x', null)
  eq(JSON.stringify(s.spec.guides.fill), before, 'guide missing params: empty clear no-op')
  s.setGuideParam('fill', 'nudge_x', 0.2)
  eq(s.spec.guides.fill.params.nudge_x, 0.2, 'guide params created with value')
  s.undo()
  eq(JSON.stringify(s.spec.guides.fill), before, 'undo restores guide without params')
  // --- annotation.params 缺失 ---
  s.addAnnotation({ kind: 'fn', name: 'log', params: {} })
  const idx = s.spec.annotations.length - 1
  delete s.spec.annotations[idx].params
  before = JSON.stringify(s.spec.annotations[idx])
  s.setAnnotationParam(idx, 'base', null)
  eq(JSON.stringify(s.spec.annotations[idx]), before, 'annotation missing params: empty clear no-op')
  s.setAnnotationParam(idx, 'base', 2)
  eq(s.spec.annotations[idx].params.base, 2, 'annotation params created with value')
  s.undo()
  eq(JSON.stringify(s.spec.annotations[idx]), before, 'undo restores annotation without params')
})

// =====================================================================
// E. 仅拼图（无图层）且关闭 active 但保留 slots：仍算内容 → dirty/草稿保留；composeActive 仍按 active
// =====================================================================
await test('E1 仅拼图：草稿内容(slots) 与可渲染内容(composeActive) 分离——关 active 仍保草稿，但不算可绘制内容', async () => {
  mem.clear()
  const { s } = freshStore()
  eq(s.dirty, false, 'blank not dirty')
  eq(s.hasContent, false, 'blank no renderable content')
  eq(s.hasDraftContent, false, 'blank no draft content')
  s.pushHistory()
  s.spec.combine.slots.push({ pin: 'P1', op: '+' })
  s.spec.combine.active = true
  eq(s.composeActive, true, 'active compose')
  eq(s.hasContent, true, 'active compose is renderable content')
  eq(s.hasDraftContent, true, 'slots are draft content')
  eq(s.dirty, true, 'compose-only dirty')
  eq(s.saveDraft(), true, 'saveDraft active compose')
  ok(mem.has('Glyph-draft-v1'), 'draft written')
  eq(s.readDraft().spec.combine.slots.length, 1, 'draft readable')
  mem.delete('Glyph-draft-v1')
  // 关闭「渲染组合图」：slots 保留
  s.setCombineActive(false)
  eq(s.spec.combine.slots.length, 1, 'slots retained after inactive')
  eq(s.composeActive, false, 'render flag off')
  eq(s.hasContent, false, 'inactive compose is NOT renderable content (empty canvas / backToSpec unavailable)')
  eq(s.hasDraftContent, true, 'retained slots still draft content')
  eq(s.dirty, true, 'still dirty with retained slots')
  eq(s.backToSpec(), false, 'backToSpec false: nothing renderable for inactive compose')
  eq(s.saveDraft(), true, 'draft saved while inactive')
  ok(mem.has('Glyph-draft-v1'), 'draft key present for inactive compose')
  const d = s.readDraft()
  ok(!!d, 'inactive slots draft remains valid')
  eq(d.spec.combine.active, false, 'draft preserves active=false')
  eq(d.spec.combine.slots.length, 1, 'draft preserves slots')
  // 重新开启可渲染；再关闭后清空槽位才真正无草稿内容，saveDraft 清掉草稿
  s.setCombineActive(true)
  eq(s.hasContent, true, 're-enabled compose renderable')
  s.setCombineActive(false)
  const c = s.spec.combine
  c.slots.splice(0)
  eq(s.hasDraftContent, false, 'no layers/no slots -> no draft content')
  eq(s.dirty, false, 'no content not dirty')
  eq(s.hasContent, false, 'no renderable content')
  eq(s.saveDraft(), false, 'saveDraft no content')
  ok(!mem.has('Glyph-draft-v1'), 'draft cleared only when truly empty')
  eq(s.composeActive, false, 'composeActive false')
  // 有图层则始终可渲染/有草稿内容（即使 active=false）
  s.addLayer('point')
  eq(s.hasContent, true, 'layer is renderable content')
  eq(s.hasDraftContent, true, 'layer is draft content')
  eq(s.dirty, true, 'layer dirty')
})

// =====================================================================
// B/D. 纯函数门卫与位置计算 + 组件接线
// =====================================================================
await test('B1 createRequestGate：source/prep/选项变化后旧票据 isCurrent=false，旧响应不能写结果/loading', async () => {
  const input = { source: { type: 'dataset', name: 'mpg' }, prep: { filter: 'hwy > 20' }, option: 'a' }
  const gate = createRequestGate(() => JSON.stringify(input))
  const t1 = gate.begin()
  ok(gate.isCurrent(t1) && gate.isLatest(t1), 'fresh ticket current')
  // 切 source：watcher cancel 后旧响应既非 current 也非 latest
  input.source = { type: 'dataset', name: 'iris' }
  gate.cancel()
  ok(!gate.isCurrent(t1) && !gate.isLatest(t1), 'cancelled ticket stale')
  // 新计算 t2；旧 t2 成功/失败均不可写
  const t2 = gate.begin()
  ok(gate.isCurrent(t2) && gate.isLatest(t2), 'new ticket current')
  // 改选项（指纹变）但 watcher 尚未 cancel：isCurrent 立即 false（不写 result），isLatest 仍 true（可收自己的 loading）
  input.option = 'b'
  ok(!gate.isCurrent(t2), 'changed option invalidates result write before cancel')
  ok(gate.isLatest(t2), 'still latest seq until watcher cancels')
  gate.cancel()
  ok(!gate.isLatest(t2), 'cancelled')
  // 新计算 t3 在飞：旧 t2 的 finally 不得清 t3 的 loading
  const t3 = gate.begin()
  ok(gate.isCurrent(t3) && gate.isLatest(t3), 't3 current')
  ok(!gate.isLatest(t2), 'old ticket cannot settle new loading')
  // prep 变化：t3 失败也不得写 tabError
  input.prep = { filter: 'class == "suv"' }
  ok(!gate.isCurrent(t3), 'prep change invalidates error write')
  // 回到相同指纹也不会复活旧票据（seq 已变）
  input.prep = { filter: 'hwy > 20' }; input.option = 'a'; input.source = { type: 'dataset', name: 'mpg' }
  ok(!gate.isCurrent(t3), 'old ticket never revives even if inputs return')
})

// ---- 真实运行时：编译并挂载 SFC（不再只做源码子串检查） ----
await test('B2 [运行时] StatsRegTab 挂载即真实调用 /api/reg/columns，填列选项/默认 regY；拟合过期响应被丢弃', async () => {
  resetNet(); setActivePinia(createPinia())
  const Comp = (await compileSFC('components/StatsRegTab.vue')).default
  const ctx = mountSFC(Comp, {
    active: true, source: { type: 'dataset', name: 'mpg' }, prep: { filter: 'hwy > 20' },
    hasSource: true, err: '', regMethod: 'lm', regY: '', regXs: [], result: null
  })
  const reqCols = take('/api/reg/columns')
  eq(reqCols.method, 'POST', 'reg columns POST')
  eq(JSON.stringify(reqCols.body), JSON.stringify({ source: { type: 'dataset', name: 'mpg' }, prep: { filter: 'hwy > 20' } }), 'reg columns body')
  eq(ctx.errors.length, 0, 'no runtime error on mount/load')
  // 响应前未选默认；响应后真实更新 model
  eq(ctx.state.regY, '', 'regY empty before response')
  reqCols.resolve({ ok: true, numeric: ['age', 'score'], categorical: ['sex'], binary: ['outcome'], count: ['visits'] })
  await ctx.flush()
  eq(ctx.errors.length, 0, 'no runtime error after columns')
  eq(ctx.state.regY, 'age', 'default regY filled from first Y option')
  eq(ctx.state.regXs.length, 0, 'default regXs stays empty')
  const vals = ctx.tagNodes('el-option').map((n) => n.props.value)
  for (const v of ['age', 'score', 'sex']) ok(vals.includes(v), 'rendered Y/X option ' + v)
  ok(!vals.slice(vals.indexOf('age') + 3).includes('age') || vals.filter(v => v === 'age').length === 1, 'X options exclude selected regY=age')
  // 实际拟合请求 + 过期响应门卫
  ctx.state.regXs = ['score']
  await ctx.flush()
  const fit = ctx.findButton('拟合')
  ok(!!fit, 'fit button rendered')
  fit.props.onClick()
  const reqFit1 = take('/api/reg/fit')
  eq(JSON.stringify(reqFit1.body), JSON.stringify({
    source: { type: 'dataset', name: 'mpg' }, prep: { filter: 'hwy > 20' },
    y: 'age', xs: ['score'], method: 'lm'
  }), 'reg fit request body')
  // 输入变化：作废旧拟合；迟到成功不得写 result
  ctx.state.regY = 'score'; ctx.state.regXs = ['sex']
  await ctx.flush()
  reqFit1.resolve({ ok: true, method: 'lm', fitStats: { r2: 0.11, adjR2: 0.1 }, n: 3, coefs: [], notes: [], code: 'old stale fit' })
  await ctx.flush()
  eq(ctx.state.result, null, 'stale fit result dropped after regY change')
  // 新拟合真实写回 result
  ctx.findButton('拟合').props.onClick()
  const reqFit2 = take('/api/reg/fit')
  eq(reqFit2.body.y, 'score', 'new fit uses updated regY')
  eq(JSON.stringify(reqFit2.body.xs), JSON.stringify(['sex']), 'new fit uses updated regXs')
  reqFit2.resolve({ ok: true, method: 'lm', fitStats: { r2: 0.77, adjR2: 0.7 }, n: 12, coefs: [], notes: ['ok'], code: 'new fit code' })
  await ctx.flush()
  eq(ctx.state.result && ctx.state.result.fitStats.r2, 0.77, 'current fit result written')
  ok(ctx.text().includes('0.77') && ctx.text().includes('new fit code') || ctx.state.result.code === 'new fit code', 'result rendered/current')
  eq(ctx.errors.length, 0, 'no runtime errors during reg flow')
  ctx.app.unmount()
})

await test('B3 [运行时] StatsTable1Tab 挂载即真实调用 /api/table1/columns，填列选项/统计量；自动变量排除 Date/datetime；生成写回', async () => {
  resetNet(); setActivePinia(createPinia())
  const Comp = (await compileSFC('components/StatsTable1Tab.vue')).default
  const columns = [
    { name: 'age', type: 'numeric' }, { name: 'sex', type: 'factor' },
    { name: 'visit_date', type: 'date' }, { name: 'ts', type: 'datetime' },
    { name: 'score', type: 'numeric' }
  ]
  const ctx = mountSFC(Comp, {
    active: true, source: { type: 'dataset', name: 'mpg' }, prep: {}, hasSource: true, err: '',
    columns, t1Vars: [], t1By: '', t1Stat: 'mean_sd', t1AddP: true, t1Overall: false, t1Digits: 2, result: null
  })
  const reqCols = take('/api/table1/columns')
  eq(reqCols.method, 'POST', 'table1 columns POST')
  eq(JSON.stringify(reqCols.body), JSON.stringify({ source: { type: 'dataset', name: 'mpg' }, prep: {} }), 'table1 columns body')
  eq(ctx.errors.length, 0, 'no runtime error mounting table1')
  reqCols.resolve({
    ok: true, all: ['age', 'sex', 'visit_date', 'ts', 'score'], groupable: ['sex'],
    stats: [{ id: 'mean_sd', label: '均数(SD)' }, { id: 'median', label: '中位数' }]
  })
  await ctx.flush()
  eq(ctx.errors.length, 0, 'no runtime error after table1 columns')
  eq(ctx.tagNodes('el-alert').length, 0, 'no tab error alert after table1 columns')
  eq(JSON.stringify(ctx.state.t1Vars), JSON.stringify(['age', 'sex', 'score']), 'auto-selected vars exclude date/datetime, retain normal cols')
  const vals = ctx.tagNodes('el-option').map((n) => n.props.value)
  for (const v of ['age', 'sex', 'visit_date', 'ts', 'score', 'mean_sd', 'median']) ok(vals.includes(v), 'rendered table1 option ' + v)
  ok(vals.includes('visit_date') && vals.includes('ts'), 'date columns still explicitly selectable in dropdown')
  // 生成请求 + 当前结果
  ctx.state.t1Vars = ['age', 'score']; ctx.state.t1By = 'sex'
  await ctx.flush()
  ctx.findButton('生成').props.onClick()
  const reqBuild = take('/api/table1/build')
  eq(JSON.stringify(reqBuild.body), JSON.stringify({
    source: { type: 'dataset', name: 'mpg' }, prep: {}, vars: ['age', 'score'], by: 'sex',
    statId: 'mean_sd', addP: true, includeOverall: false, digits: 2
  }), 'table1 build request body')
  reqBuild.resolve({ ok: true, n: 10, vars: ['age', 'score'], by: 'sex', engine: 'base', columns: ['变量', '总体'], table: [{ '变量': 'age', '总体': '1.0 (0.2)' }], notes: [], code: 't1 code' })
  await ctx.flush()
  eq(ctx.state.result && ctx.state.result.n, 10, 'table1 result written')
  ok(ctx.text().includes('age') && ctx.state.result.code === 't1 code', 'table1 result rendered')
  eq(ctx.errors.length, 0, 'no runtime errors during table1 flow')
  ctx.app.unmount()
})

await test('B4 [运行时] StatsTestTab/StatsDescTab 无自由变量遗漏：运行检验 → /api/stats/test、计算 → /api/stats/summary；过期结果不写回', async () => {
  resetNet(); setActivePinia(createPinia())
  const TestComp = (await compileSFC('components/StatsTestTab.vue')).default
  const tc = mountSFC(TestComp, {
    methods: [{ id: 't.test', label: 't 检验' }], numericCols: ['age', 'score'], groupCols: ['sex'],
    source: { type: 'dataset', name: 'mpg' }, prep: { filter: 'age > 20' }, hasSource: true, err: '', pairedLoading: false,
    testMethod: 't.test', testY: 'score', testX: '', testGroup: 'sex', result: null
  })
  eq(tc.errors.length, 0, 'no runtime error mounting StatsTestTab')
  tc.findButton('运行检验').props.onClick()
  const reqT1 = take('/api/stats/test')
  eq(JSON.stringify(reqT1.body), JSON.stringify({
    source: { type: 'dataset', name: 'mpg' }, prep: { filter: 'age > 20' },
    y: 'score', x: '', group: 'sex', method: 't.test'
  }), 'stats test request body')
  tc.state.testY = 'age'
  await tc.flush()
  reqT1.resolve({ ok: true, method: 't.test', methodLabel: '独立样本 t', estimateName: '差值', estimate: 9, statistic: 1, p: 0.01, n: 20, groups: ['a', 'b'], notes: [], code: 'old' })
  await tc.flush()
  eq(tc.state.result, null, 'stale stats test dropped after Y change')
  tc.findButton('运行检验').props.onClick()
  const reqT2 = take('/api/stats/test')
  eq(reqT2.body.y, 'age', 'new stats test uses updated Y')
  reqT2.resolve({ ok: true, method: 't.test', methodLabel: '独立样本 t', estimateName: '差值', estimate: 1.25, statistic: 2.3, p: 0.02, n: 20, groups: ['a', 'b'], notes: [], code: 'new test code' })
  await tc.flush()
  eq(tc.state.result && tc.state.result.p, 0.02, 'current stats test result written')
  ok(tc.text().includes('1.25'), 'estimate rendered via statsShared formatEstimate')
  eq(tc.errors.length, 0, 'no runtime errors during test flow')
  tc.app.unmount()

  const DescComp = (await compileSFC('components/StatsDescTab.vue')).default
  const dc = mountSFC(DescComp, {
    numericCols: ['age', 'score'], groupCols: ['sex'],
    source: { type: 'dataset', name: 'mpg' }, prep: {}, hasSource: true, err: '', loading: false, aggLoading: false,
    vars: ['score'], groupBy: ['sex'], result: null
  })
  eq(dc.errors.length, 0, 'no runtime error mounting StatsDescTab')
  dc.findButton('计算').props.onClick()
  const reqD1 = take('/api/stats/summary')
  eq(JSON.stringify(reqD1.body), JSON.stringify({
    source: { type: 'dataset', name: 'mpg' }, prep: {}, vars: ['score'], groupBy: ['sex']
  }), 'stats summary request body')
  dc.state.vars = ['age']
  await dc.flush()
  reqD1.resolve({ ok: true, nrow: 10, vars: ['score'], groupBy: ['sex'], summary: [{ variable: 'score', group: 'a', n: 5, nMissing: 0, mean: 8, sd: 1, median: 8, q1: 7, q3: 9, min: 6, max: 10 }], code: 'old desc' })
  await dc.flush()
  eq(dc.state.result, null, 'stale desc result dropped after vars change')
  dc.findButton('计算').props.onClick()
  const reqD2 = take('/api/stats/summary')
  eq(JSON.stringify(reqD2.body.vars), JSON.stringify(['age']), 'new desc uses updated vars')
  reqD2.resolve({ ok: true, nrow: 12, vars: ['age'], groupBy: [], summary: [{ variable: 'age', group: '', n: 12, nMissing: 0, mean: 42, sd: 3, median: 42, q1: 40, q3: 44, min: 36, max: 48 }], code: 'new desc code' })
  await dc.flush()
  eq(dc.state.result && dc.state.result.nrow, 12, 'current desc result written')
  ok(dc.text().includes('42') && dc.state.result.code === 'new desc code', 'desc result rendered')
  eq(dc.errors.length, 0, 'no runtime errors during desc flow')
  dc.app.unmount()
})

await test('B5 StatsTestTab 主效应量显示 estimateText / infiniteOddsRatio → Inf/∞，不空白；num 支持无穷', async () => {
  resetNet(); setActivePinia(createPinia())
  const Comp = (await compileSFC('components/StatsTestTab.vue')).default
  const ctx = mountSFC(Comp, {
    methods: [], numericCols: ['score'], groupCols: ['sex'], source: { type: 'object', name: 'x' }, prep: {},
    hasSource: true, err: '', pairedLoading: false, testMethod: 'fisher.test', testY: 'score', testX: '', testGroup: 'sex',
    result: { method: 'fisher.test', methodLabel: 'Fisher 精确检验', estimateName: 'odds ratio', estimate: null, estimateText: '∞', statistic: null, p: 0.0498, n: 17, groups: ['a', 'b'], notes: ['存在零格'], code: '' }
  })
  await ctx.flush()
  ok(ctx.text().includes('∞'), 'estimateText ∞ rendered in main effect metric')
  ok(ctx.text().includes('odds ratio'), 'estimate name rendered')
  ctx.state.result = { method: 'fisher.test', methodLabel: 'Fisher 精确检验', estimateName: 'odds ratio', estimate: null, extra: { infiniteOddsRatio: true }, statistic: null, p: 0.0498, n: 17, groups: [], notes: [], code: '' }
  await ctx.flush()
  ok(ctx.text().includes('Inf'), 'infiniteOddsRatio fallback renders Inf, not blank')
  ctx.state.result = { method: 'fisher.test', methodLabel: 'Fisher 精确检验', estimateName: 'odds ratio', estimate: 2.5, statistic: null, p: 0.03, n: 17, groups: [], notes: [], code: '' }
  await ctx.flush()
  ok(ctx.text().includes('2.5'), 'finite estimate still renders')
  ctx.app.unmount()
  // statsShared.num / formatEstimate 直接单元断言
  eq(num(Infinity), 'Inf', 'num(+Infinity)')
  eq(num(-Infinity), '-Inf', 'num(-Infinity)')
  eq(num('Infinity'), 'Inf', 'num("Infinity")')
  eq(num('∞'), 'Inf', 'num("∞")')
  eq(num('-∞'), '-Inf', 'num("-∞")')
  eq(num(NaN), '', 'num(NaN) blank')
  eq(num('abc'), '', 'num(non-numeric) blank')
  eq(num(1.25), '1.25', 'num finite')
  eq(formatEstimate({ estimateName: 'odds ratio', estimate: null, estimateText: '∞' }), '∞', 'formatEstimate prefers estimateText')
  eq(formatEstimate({ estimate: null, extra: { infiniteOddsRatio: true } }), 'Inf', 'formatEstimate infinite extra fallback')
  eq(formatEstimate({ estimate: 1.5 }), '1.5', 'formatEstimate finite fallback')
  eq(formatEstimate({ estimate: Infinity }), 'Inf', 'formatEstimate numeric Infinity fallback')
})

await test('B6 [运行时] Table1 默认变量（props 缺省时回退 data.columns）排除日期；显式选择仍允许', async () => {
  resetNet(); setActivePinia(createPinia())
  const data = useDataStore()
  data.columns = [
    { name: 'age', type: 'numeric' }, { name: 'visit_date', type: 'date' },
    { name: 'ts', type: 'datetime' }, { name: 'sex', type: 'factor' }
  ]
  const Comp = (await compileSFC('components/StatsTable1Tab.vue')).default
  // 不传 columns prop（默认 []）→ 组件读 data store 当前列类型
  const ctx = mountSFC(Comp, {
    active: true, source: { type: 'dataset', name: 'mpg' }, prep: {}, hasSource: true, err: '',
    t1Vars: [], t1By: '', t1Stat: 'mean_sd', t1AddP: true, t1Overall: false, t1Digits: 2, result: null
  })
  take('/api/table1/columns').resolve({
    ok: true, all: ['age', 'visit_date', 'ts', 'sex'], groupable: ['sex'],
    stats: [{ id: 'mean_sd', label: '均数(SD)' }]
  })
  await ctx.flush()
  eq(ctx.errors.length, 0, 'no runtime error')
  eq(JSON.stringify(ctx.state.t1Vars), JSON.stringify(['age', 'sex']), 'store fallback excludes Date/datetime')
  // 显式选择日期列：由用户主动设置，组件不强制剔除
  ctx.state.t1Vars = ['visit_date', 'age']
  await ctx.flush()
  eq(JSON.stringify(ctx.state.t1Vars), JSON.stringify(['visit_date', 'age']), 'explicit user selection kept for backend validation')
  ctx.app.unmount()
  // 纯函数：无日期列时保持全选；大小写/别名兼容
  eq(JSON.stringify(table1DefaultVars({ all: ['a', 'b', 'c'], by: 'b', columns: [{ name: 'a', type: 'numeric' }, { name: 'b', type: 'factor' }, { name: 'c', type: 'character' }] })), JSON.stringify(['a', 'c']), 'normal columns all selected except by')
  ok(isTemporalColumnType('Date') && isTemporalColumnType('POSIXct') && isTemporalColumnType('POSIXt') && isTemporalColumnType('dttm'), 'temporal type variants recognized')
  ok(!isTemporalColumnType('numeric') && !isTemporalColumnType('factor'), 'non-temporal types kept')
})

await test('D1 resetY 位置计算：位置未变返回 changed=false（不开启历史组）；变化才 true；空列表 false', async () => {
  const marks = [{ yPos: 1 }, { yPos: 2 }]
  const same = plannedYPositions(marks, 1, 1)
  eq(JSON.stringify(same), '[1,2]', 'planned same positions')
  eq(yPositionsChanged(marks, same), false, 'unchanged positions detected')
  const next = plannedYPositions(marks, 1.5, 0.5)
  eq(JSON.stringify(next), '[1.5,2]', 'planned changed positions')
  eq(yPositionsChanged(marks, next), true, 'changed position detected')
  eq(yPositionsChanged([], plannedYPositions([], 0, 1)), false, 'empty marks no change')
  eq(yPositionsChanged([{ yPos: undefined }], [1]), true, 'missing yPos counts as change')
  // 组件接线：先比较，未变化提前 return，之后才 beginHistoryGroup
  const txt = readFileSync(join(srcDir, 'components/StatsMarkTab.vue'), 'utf8')
  ok(txt.includes("import { plannedYPositions, yPositionsChanged } from '../sigLayout'"), 'StatsMarkTab imports pure helpers')
  ok(txt.includes('const nextY = plannedYPositions(marks, start, step)'), 'resetY computes planned positions')
  const iCheck = txt.indexOf('if (!yPositionsChanged(marks, nextY)) return false')
  const iBegin = txt.indexOf('spec.beginHistoryGroup()', iCheck)
  ok(iCheck >= 0 && iBegin > iCheck, 'no-op return happens before beginHistoryGroup')
  ok(txt.includes('marks.forEach((m, i) => spec.setSigMark(i, { yPos: nextY[i] }))'), 'actual writes use precomputed positions')
})

// =====================================================================
// F/G/H. api.js 请求体契约与组件接线
// =====================================================================
function autoJson(payload, status = 200) { return { ok: status < 400, status, json: async () => payload } }
await test('H1 exportPlot/checkExport/bundlePlot/rawRender：pinId 仅在非空时进 body', async () => {
  resetNet()
  auto = (req) => {
    if (req.url.startsWith('/dl/')) return { ok: true, status: 200, blob: async () => new Blob(['x']) }
    if (req.url === '/api/export') return autoJson({ ok: true, url: '/dl/figure.png', filename: 'figure.png' })
    return autoJson({ ok: true, pngUrl: '/plot/raw.png', issues: [], result: {}, url: '/dl/bundle.zip' })
  }
  const spec = { layers: [] }
  await api.exportPlot(spec, { code: 'plot(1)', pinId: 'P12' })
  let req = calls.filter((c) => c.url === '/api/export').pop()
  eq(req.body.pinId, 'P12', 'exportPlot forwards pinId')
  calls = []
  await api.exportPlot(spec, { code: 'plot(1)' })
  req = calls.filter((c) => c.url === '/api/export').pop()
  ok(!Object.prototype.hasOwnProperty.call(req.body, 'pinId'), 'exportPlot omits empty pinId')
  calls = []
  await api.checkExport(spec, { code: 'plot(1)', pinId: 'P12' })
  eq(calls.filter((c) => c.url === '/api/export/check').pop().body.pinId, 'P12', 'checkExport forwards pinId')
  calls = []
  await api.checkExport(spec, { code: 'plot(1)', pinId: '' })
  ok(!Object.prototype.hasOwnProperty.call(calls.filter((c) => c.url === '/api/export/check').pop().body, 'pinId'), 'checkExport omits empty pinId')
  calls = []
  await api.bundlePlot(spec, { code: 'plot(1)', pinId: 'P12' })
  eq(calls.filter((c) => c.url === '/api/bundle').pop().body.pinId, 'P12', 'bundlePlot forwards pinId')
  calls = []
  await api.bundlePlot(spec, { code: 'plot(1)' })
  ok(!Object.prototype.hasOwnProperty.call(calls.filter((c) => c.url === '/api/bundle').pop().body, 'pinId'), 'bundlePlot omits pinId by default')
  calls = []
  await api.rawRender('plot(1)', spec, {}, 'P12')
  eq(calls.filter((c) => c.url === '/api/rawrender').pop().body.pinId, 'P12', 'rawRender forwards pinId')
  calls = []
  await api.rawRender('plot(1)', spec, {}, '')
  ok(!Object.prototype.hasOwnProperty.call(calls.filter((c) => c.url === '/api/rawrender').pop().body, 'pinId'), 'rawRender omits empty pinId')
  // exportFullScript（完整脚本）：非空 pinId 才入 body
  calls = []
  await api.exportFullScript({ layers: [] }, 'plot(1)', 'P9')
  req = calls.filter((c) => c.url === '/api/script/export').pop()
  eq(req.body.pinId, 'P9', 'exportFullScript forwards non-empty pinId')
  eq(req.body.code, 'plot(1)', 'exportFullScript code')
  calls = []
  await api.exportFullScript({ layers: [] }, 'plot(1)', '')
  req = calls.filter((c) => c.url === '/api/script/export').pop()
  ok(!Object.prototype.hasOwnProperty.call(req.body, 'pinId'), 'exportFullScript omits empty pinId')
  calls = []
  await api.exportFullScript({ layers: [] }, 'plot(1)')
  req = calls.filter((c) => c.url === '/api/script/export').pop()
  ok(!Object.prototype.hasOwnProperty.call(req.body, 'pinId'), 'exportFullScript omits default pinId')
})

await test('G1 [运行时] 契约交付：spec 图 → 实际 PNG blob + 同名 JSON 成对下载，payload/files 与实际文件名一致', async () => {
  const fetched = []
  const downloads = []
  const payloads = []
  const figBlob = new Blob(['PNG-BYTES-SPEC'], { type: 'image/png' })
  const fetchImpl = async (url) => {
    fetched.push(url)
    return { ok: true, status: 200, blob: async () => figBlob }
  }
  const exportContract = async (payload) => {
    payloads.push(payload)
    return { ok: true, result: { schema: 'medsuite.result/v1', title: payload.title, files: payload.files }, issues: [{ level: 'info', title: 'note' }, { level: 'info', title: 'note2' }] }
  }
  const last = { pngUrl: '/api/plot/raw-result.png', renderedFromCode: false, code: 'ggplot(mpg) + geom_point()' }
  const spec = { layers: [{ geom: 'point' }], labs: { title: 'My Figure' } }
  const out = await deliverContract({
    mode: 'spec', title: 'My Figure', code: last.code, spec, last,
    exportContract, download: (blob, name) => downloads.push({ blob, name }),
    fetchImpl, now: () => 1700000000000
  })
  eq(out.pngName, 'glyph-result-1700000000000.png', 'unified PNG basename')
  eq(out.jsonName, 'glyph-result-1700000000000.json', 'unified JSON basename same stem')
  eq(JSON.stringify(fetched), JSON.stringify(['/api/plot/raw-result.png']), 'fetched current last.pngUrl')
  eq(payloads.length, 1, 'one contract call')
  eq(JSON.stringify(payloads[0].files), JSON.stringify(['glyph-result-1700000000000.png']), 'payload files = actual delivered PNG name')
  eq(payloads[0].title, 'My Figure', 'title from caller')
  eq(payloads[0].code, last.code, 'code from current result')
  eq(payloads[0].spec, spec, 'spec mode sends real spec object')
  ok(!Object.prototype.hasOwnProperty.call(payloads[0], 'notes'), 'spec mode no code-plot notes')
  eq(downloads.length, 2, 'exactly PNG + JSON downloaded')
  eq(downloads[0].name, out.pngName, 'first download is PNG with matching name')
  eq(downloads[1].name, out.jsonName, 'second download is JSON with same stem')
  eq(downloads[0].blob, figBlob, 'downloaded PNG blob is fetched current figure blob')
  const parsedJson = JSON.parse(await downloads[1].blob.text())
  eq(parsedJson.schema, 'medsuite.result/v1', 'downloaded JSON is backend result')
  eq(JSON.stringify(parsedJson.files), JSON.stringify([downloads[0].name]), 'JSON result references actually delivered PNG')
  eq(out.issues.length, 2, 'issues count returned for UI toast')
})

await test('G2 [运行时] 代码图契约：不发送无关 spec.spec，notes 明示代码图；仍交付 PNG+同名 JSON', async () => {
  const payloads = []
  const downloads = []
  const figBlob = new Blob(['PNG-BYTES-CODE'], { type: 'image/png' })
  const out = await deliverContract({
    mode: 'code', title: 'Code Figure', code: 'df <- read.csv(...); ggplot(df) + geom_point()',
    spec: { layers: [{ geom: 'col', aes: { x: { map: 'displ' } } }], labs: { title: 'UNRELATED_SPEC_TITLE' } },
    last: { pngUrl: '/api/plot/code-result.png', renderedFromCode: true, code: 'df <- read.csv(...); ggplot(df) + geom_point()' },
    exportContract: async (payload) => { payloads.push(payload); return { ok: true, result: { schema: 'medsuite.result/v1', files: payload.files, extras: { code: payload.code } }, issues: [] } },
    download: (blob, name) => downloads.push({ blob, name }), fetchImpl: async () => ({ ok: true, status: 200, blob: async () => figBlob }),
    now: () => 42
  })
  eq(payloads.length, 1, 'one contract call')
  const p = payloads[0]
  ok(!Object.prototype.hasOwnProperty.call(p, 'spec'), 'code mode must NOT send unrelated spec.spec')
  ok(!JSON.stringify(p).includes('UNRELATED_SPEC_TITLE'), 'no spec content leaked into code payload')
  ok(Array.isArray(p.notes) && p.notes.some((s) => s.includes('代码图')), 'notes explain code plot context')
  ok(CODE_PLOT_CONTRACT_NOTES.some((s) => s.includes('代码图')), 'exported code-plot notes constant')
  eq(JSON.stringify(p.files), JSON.stringify(['glyph-result-42.png']), 'files actual delivered PNG')
  eq(p.code, 'df <- read.csv(...); ggplot(df) + geom_point()', 'code is code-plot drawing code')
  eq(downloads.length, 2, 'PNG + JSON both downloaded')
  eq(downloads[0].name, p.files[0], 'PNG downloaded as files entry')
  eq(downloads[1].name, 'glyph-result-42.json', 'JSON same basename')
  // buildContractPayload 纯函数：title 缺省回退、空/异常 spec 不炸
  const fallback = buildContractPayload({ mode: 'spec', title: '   ', files: ['x.png'], code: 'c', spec: null })
  eq(fallback.title, 'Glyph figure', 'title fallback')
  eq(JSON.stringify(fallback.spec), '{}', 'missing spec -> empty object in spec mode')
})

await test('G3 [运行时] 契约失败安全：图取不到/为空/契约失败 均可见错误语义且不下载引用缺失文件的 JSON', async () => {
  const downloads = []
  let contractCalls = 0
  let fetches = 0
  const base = {
    mode: 'spec', title: 'T', code: 'c', spec: { layers: [] },
    last: { pngUrl: '/api/plot/missing.png' },
    exportContract: async () => { contractCalls++; return { ok: true, result: { files: ['should-not-download.png'] }, issues: [] } },
    download: (blob, name) => downloads.push({ blob, name }), now: () => 7
  }
  // 1) 当前图 HTTP 失败：直接报错，不调用契约、不下载任何东西
  let err1 = null
  try {
    await deliverContract({ ...base, fetchImpl: async () => { fetches++; return { ok: false, status: 404, blob: async () => new Blob([]) } } })
  } catch (e) { err1 = e }
  ok(!!err1 && /读取当前渲染图失败：HTTP 404/.test(err1.message), 'missing figure gives visible error with status')
  eq(fetches, 1, 'attempted figure fetch once'); eq(contractCalls, 0, 'contract not called when figure unavailable'); eq(downloads.length, 0, 'nothing downloaded (no dangling JSON)')
  // 2) 空 blob：报错且不调用契约/不下载
  fetches = 0; contractCalls = 0
  let err2 = null
  try {
    await deliverContract({ ...base, fetchImpl: async () => { fetches++; return { ok: true, status: 200, blob: async () => new Blob([]) } } })
  } catch (e) { err2 = e }
  ok(!!err2 && /当前渲染图为空/.test(err2.message), 'empty figure error')
  eq(contractCalls, 0, 'contract not called for empty figure'); eq(downloads.length, 0, 'no downloads for empty figure')
  // 3) 契约后端失败：已取到图也不下载任何文件（避免只剩 PNG 或坏 JSON）
  fetches = 0; contractCalls = 0
  let err3 = null
  try {
    await deliverContract({ ...base, fetchImpl: async () => { fetches++; return { ok: true, status: 200, blob: async () => new Blob(['PNG'], { type: 'image/png' }) } }, exportContract: async (p) => { contractCalls++; return { ok: false, error: '契约构建失败' } } })
  } catch (e) { err3 = e }
  eq(fetches, 1, 'fetched figure'); eq(contractCalls, 1, 'contract called')
  eq(err3 && err3.message, '契约构建失败', 'backend contract error surfaced')
  eq(downloads.length, 0, 'no partial downloads when contract fails')
  // 4) 无图 / base64 fallback
  let err4 = null
  try { await fetchRenderedFigureBlob({ pngUrl: '' }, async () => { throw new Error('should not fetch') }) } catch (e) { err4 = e }
  ok(!!err4 && /还没有可交付的渲染图/.test(err4.message), 'no figure error')
  const b64blob = await fetchRenderedFigureBlob({ pngUrl: '', png: 'UE5H' }, async () => { throw new Error('should not fetch') })
  eq(await b64blob.text(), 'PNG', 'base64 fallback produces figure blob without fetch')
})

await test('G4 契约导出接线：Canvas 用 deliverContract 成对交付、代码图口径；API exportContract 端点与可见提示保留', async () => {
  resetNet()
  auto = () => autoJson({ ok: true, result: { schema: 'medsuite.result/v1', title: 'My Figure' }, issues: [{ level: 'info', title: 'ok' }] })
  const payload = { title: 'My Figure', files: ['glyph-result-1.png'], code: 'plot(1)', spec: { layers: [] } }
  const res = await api.exportContract(payload)
  eq(calls.length, 1, 'one contract request')
  eq(calls[0].url, '/api/contract', 'contract endpoint')
  eq(calls[0].method, 'POST', 'contract POST')
  eq(JSON.stringify(calls[0].body), JSON.stringify(payload), 'contract payload passthrough')
  eq(res.result.title, 'My Figure', 'result returned')
  const c = readFileSync(join(srcDir, 'components', 'Canvas.vue'), 'utf8')
  ok(c.includes("import { deliverContract } from '../contractExport'"), 'Canvas imports deliverContract')
  ok(c.includes("if (format === 'contract') return exportContractJson()"), 'export command contract routes to handler')
  ok(c.includes('<el-dropdown-item command="contract"'), 'export dropdown exposes contract command')
  ok(!c.includes('lastRenderedFileName'), 'old JSON-only helper removed')
  const iFn = c.indexOf('async function exportContractJson()')
  const rest = c.slice(iFn)
  const endMatch = rest.match(/\r?\n}\r?\n/)
  const fn = endMatch ? rest.slice(0, endMatch.index) : rest
  ok(fn.includes('const isCodePlot = !!(spec.last && spec.last.renderedFromCode)'), 'mode chosen from actual last rendered result')
  ok(fn.includes("mode: isCodePlot ? 'code' : 'spec'"), 'code plot uses code contract mode (no unrelated spec)')
  ok(fn.includes("title: (spec.spec.labs && spec.spec.labs.title) || 'Glyph figure'"), 'title fallback')
  ok(fn.includes('spec: spec.spec') && fn.includes('last: spec.last'), 'passes real spec + last for delivery')
  ok(fn.includes('exportContract') && fn.includes('download: downloadBlob'), 'injects API + blob download')
  ok(fn.includes('out.pngName') && fn.includes('out.jsonName') && fn.includes('out.issues.length'), 'success toast uses delivered file names/issues')
  ok(c.includes("ElMessage.error('导出结果契约失败：'"), 'visible failure message')
})

await test('H2 Canvas 代码图导出带 pinId；App 保存/恢复项目携带 codePinId（接线检查）', async () => {
  const c = readFileSync(join(srcDir, 'components', 'Canvas.vue'), 'utf8')
  ok(c.includes('const activePinId = computed(() =>'), 'activePinId computed')
  ok(/\(spec\.last && spec\.last\.renderedFromCode && spec\.codePinId\) \? String\(spec\.codePinId\) : ''/.test(c), 'activePinId only when last is code plot')
  eq(c.split('pinId: activePinId.value').length - 1, 3, 'export/check/bundle all pass pinId')
  ok(c.includes("const codeMode = computed(() => spec.codeMode)"), 'Canvas codeMode reads store explicit intent')
  ok(c.includes('<template v-if="codeMode">'), 'code header/return button visible from codeMode')
  ok(c.includes('spec.hasContent || codeMode'), 'image condition uses explicit codeMode')
  const e = readFileSync(join(srcDir, 'components', 'EditorTabs.vue'), 'utf8')
  ok(e.includes('const isCodeImage = computed(() => spec.codeMode)'), 'EditorTabs lock uses same explicit codeMode')
  const app = readFileSync(join(srcDir, 'App.vue'), 'utf8')
  ok(app.includes("if (fromSpec && spec.renderMode === 'code') return"), 'App auto-render guard uses renderMode')
  ok(app.includes("codePinId: isCodePlot ? (committed.codePinId || '') : '',"), 'saveProject writes committed codePinId only for accepted code plots')
  ok(app.includes('spec.runCode(project.code, { pinId: project.codePinId || undefined })'), 'loadProject passes pinId or undefined')
  ok(app.includes('if (rr && rr.superseded)') && /renderedCode = !!\(spec\.last && spec\.last\.renderedFromCode\)/.test(app), 'loadProject handles superseded runCode without false failure toast')
})

await test('H3 完整脚本导出 pinId：仅 last 是已渲染代码图且编辑器文本仍等于 last.code 时绑定；API 非空才入 body', async () => {
  const last = { renderedFromCode: true, code: 'plot(df)' }
  eq(scriptExportPinId(last, 'P1', 'plot(df)'), 'P1', 'exact rendered editor code binds pin')
  eq(scriptExportPinId(last, 'P1', 'plot(df) + labs(title="edited")'), '', 'edited-not-rerun editor text must not bind old pin')
  eq(scriptExportPinId(last, 'P1', ''), '', 'empty/not-loaded editor must not bind pin')
  eq(scriptExportPinId({ renderedFromCode: false, code: 'plot(df)' }, 'P1', 'plot(df)'), '', 'spec image not code plot')
  eq(scriptExportPinId(last, '', 'plot(df)'), '', 'no codePinId')
  eq(scriptExportPinId(null, 'P1', 'plot(df)'), '', 'no last')
  eq(scriptExportPinId({ renderedFromCode: true, code: 'plot(df)' }, 'P1', undefined), '', 'undefined editor code mismatch')
  const adv = readFileSync(join(srcDir, 'components', 'AdvancedPanel.vue'), 'utf8')
  ok(adv.includes("import { scriptExportPinId } from '../pinScope'"), 'AdvancedPanel imports pin selection helper')
  ok(adv.includes('const pinId = scriptExportPinId(spec.last, spec.codePinId, rawCode.value)'), 'downloadScript computes pinId from last/pin/rawCode')
  ok(adv.includes('await exportFullScript(spec.spec, rawCode.value, pinId)'), 'downloadScript passes pinId to API')
  resetNet()
  auto = () => autoJson({ ok: true, script: '#!/usr/bin/env Rscript\nlibrary(ggplot2)\n', filename: 'figure.R' })
  await api.exportFullScript({ layers: [] }, 'plot(df)', 'P1')
  eq(calls.length, 1, 'script request')
  eq(calls[0].url, '/api/script/export', 'script endpoint')
  eq(calls[0].body.pinId, 'P1', 'script body pinId when bound')
  calls = []
  await api.exportFullScript({ layers: [] }, 'plot(df)', '')
  ok(!Object.prototype.hasOwnProperty.call(calls[0].body, 'pinId'), 'script body omits pinId when not bound')
})

await test('F1 cancelImport API 请求体 + ImportDialog 取消/关闭/换文件/卸载接线', async () => {
  resetNet()
  auto = () => autoJson({ ok: true })
  await api.cancelImport('tok-abc')
  eq(calls.length, 1, 'cancel request count')
  eq(calls[0].url, '/api/import/cancel', 'cancel endpoint')
  eq(calls[0].method, 'POST', 'cancel POST')
  eq(calls[0].body.token, 'tok-abc', 'cancel token body')
  const txt = readFileSync(join(srcDir, 'components', 'ImportDialog.vue'), 'utf8')
  ok(/sqliteCommit, cancelImport,/.test(txt), 'ImportDialog imports cancelImport')
  ok(txt.includes('onMounted, onBeforeUnmount') && txt.includes('nextTick'), 'onBeforeUnmount/nextTick imported')
  ok(txt.includes('let suppressFileDebounce = false') && txt.includes('function clearFileDebounce()'), 'debounce suppression helpers present')
  ok(/if \(suppressFileDebounce \|\| !props\.modelValue\) return/.test(txt), 'debouncePreview suppressed during programmatic reset/closed dialog')
  ok(txt.includes('suppressFileDebounce = true') && /nextTick\(\(\) => \{ suppressFileDebounce = false \}\)/.test(txt), 'suppress reset after watcher flush')
  ok(txt.includes('if (seq !== filePickSeq) return') && txt.indexOf('const b64 = await toBase64(f)') < txt.indexOf("await importUpload(f.name, extOf(f.name), b64)"), 'file upload checks seq after base64 before importUpload')
  ok(/const b64 = await toBase64\(f\)[\s\S]*?if \(seq !== dbPickSeq\) return[\s\S]*?await importUpload\(f\.name, extOf\(f\.name\), b64\)/.test(txt), 'sqlite upload checks seq after base64 before importUpload')
  ok(txt.includes('clearFileDebounce()               // 丢弃之前选项输入留下的待触发预览'), 'choosing new file cancels pending debounce before explicit preview')
  ok(txt.includes('function cancelToken(token)') && txt.includes('cancelImport(token)'), 'cancelToken helper calls cancelImport')
  ok(txt.includes('p.catch(() => {})'), 'cancel failures ignored')
  ok(txt.includes('function cleanupImportSessions()'), 'cleanup helper exists')
  ok((txt.match(/cancelToken\(tok\)/g) || []).length >= 1, 'cleanup cancels each live session')
  ok(txt.includes("watch(() => props.modelValue, (v) => { if (!v) cleanupImportSessions() })"), 'dialog close/cancel triggers cleanup')
  ok(txt.includes('onBeforeUnmount(cleanupImportSessions)'), 'component unmount triggers cleanup')
  ok((txt.match(/cancelToken\(oldTok\)/g) || []).length >= 3, 'file/sqlite/clipboard replace cancels old session')
  ok(txt.includes('fileSession.value = null') && txt.includes('dbSession.value = null') && txt.includes('clipSession.value = null'), 'committed sessions detached so success-close does not cancel them')
  ok(txt.includes('if (oldTok && oldTok !== res.session?.token) cancelToken(oldTok)'), 'file replace only cancels replaced session')
  // 提交成功后摘除会话的分支存在（避免成功后 close cleanup 误取消已提交 token）
  ok(/const res = await importCommit\(fileSession\.value\.token[\s\S]*?fileSession\.value = null/.test(txt), 'file commit detaches session')
  ok(/const res = await sqliteCommit\(dbSession\.value\.token[\s\S]*?dbSession\.value = null/.test(txt), 'sqlite commit detaches session')
  ok(/const res = await importCommit\(clipSession\.value\.token[\s\S]*?clipSession\.value = null/.test(txt), 'clipboard commit detaches session')
})

// ---------- F 运行时：真实挂载 ImportDialog 测 base64 后续检查 / 关闭清理 / 不多发预览 ----------
function installDeferredFileReader() {
  const orig = globalThis.FileReader
  const readers = []
  globalThis.FileReader = class {
    readAsDataURL(file) {
      this.file = file
      this.result = 'data:text/csv;base64,QUJD' // "ABC"
      readers.push(this)
    }
  }
  return {
    readers,
    flush() { const r = readers.shift(); ok(!!r, 'a FileReader read is pending'); if (r.onload) r.onload() },
    restore() { globalThis.FileReader = orig }
  }
}
const dialogFileInput = (ctx) => {
  const inputs = ctx.tagNodes('input')
  const inp = inputs.find((n) => String(n.props.accept || '').includes('.csv'))
  ok(!!inp && typeof inp.props.onChange === 'function', 'csv file input rendered with onChange')
  return inp
}

await test('F2 [运行时] ImportDialog：await toBase64 期间关闭弹窗 → 恢复后不再调用 importUpload / 不泄漏会话', async () => {
  resetNet(); setActivePinia(createPinia())
  const fr = installDeferredFileReader()
  try {
    const Comp = (await compileSFC('components/ImportDialog.vue')).default
    const ctx = mountSFC(Comp, { modelValue: true })
    await ctx.flush()
    eq(ctx.errors.length, 0, 'ImportDialog mounted without runtime error')
    eq(pending.filter((r) => r.url === '/api/import/upload').length, 0, 'no upload before file picked')
    const p = dialogFileInput(ctx).props.onChange({ target: { files: [{ name: 'slow.csv', size: 10 }], value: '' } })
    await ctx.flush(0)
    eq(fr.readers.length, 1, 'toBase64 read started (deferred)')
    eq(pending.filter((r) => r.url === '/api/import/upload').length, 0, 'upload waits for base64')
    // 模拟用户点取消/关弹窗：v-model:modelValue=false → watch cleanup 提升 seq
    ctx.state.modelValue = false
    await ctx.flush()
    fr.flush() // base64 现在才完成
    await p.catch(() => {})
    await ctx.flush(20)
    eq(pending.filter((r) => r.url === '/api/import/upload').length, 0, 'closed during base64: importUpload NOT called after await')
    eq(pending.length, 0, 'no orphan upload/request')
    ctx.app.unmount()
  } finally { fr.restore() }
})

await test('F3 [运行时] ImportDialog：新选文件只请求一次预览（无 debounce 第二次）；关闭清理取消会话且不再挂起预览；上传中关闭取消新建会话', async () => {
  resetNet(); setActivePinia(createPinia())
  const fr = installDeferredFileReader()
  try {
    const Comp = (await compileSFC('components/ImportDialog.vue')).default
    const ctx = mountSFC(Comp, { modelValue: true })
    await ctx.flush()
    const pPick = dialogFileInput(ctx).props.onChange({ target: { files: [{ name: 'new.csv', size: 10 }], value: '' } })
    await ctx.flush(0)
    eq(fr.readers.length, 1, 'base64 read pending')
    fr.flush()
    await ctx.flush(5)
    const reqUp = take('/api/import/upload')
    eq(reqUp.body.name, 'new.csv', 'upload called after base64')
    reqUp.resolve({ ok: true, source: { type: 'user', name: 'u9' }, columns: [], session: { token: 'tok-new' } }
      , 200)
    // 注意 importUpload 期望 {ok:true, session:{token}}；mock 直接 response JSON
    await ctx.flush(10)
    const reqPv = take('/api/import/preview')
    eq(reqPv.body.token, 'tok-new', 'explicit preview uses new session')
    reqPv.resolve({ ok: true, preview: { columns: [{ name: 'a', type: 'numeric' }], rows: [{ a: 1 }], previewRows: 1 } })
    await pPick.catch(() => {})
    await ctx.flush(10)
    eq(pending.length, 0, 'no extra pending preview after first load')
    eq(calls.filter((r) => r.url === '/api/import/preview').length, 1, 'exactly one preview request for newly chosen file (debounce suppressed)')
    // 超过防抖窗口后也不应再冒出第二次预览（程序化重置 fileColTypes 未重新挂起 timer）
    await tick(520); await ctx.flush()
    eq(calls.filter((r) => r.url === '/api/import/preview').length, 1, 'still one preview after debounce window')
    eq(pending.length, 0, 'no debounce timer fired preview request')
    eq(ctx.errors.length, 0, 'no runtime errors in normal new-file flow')
    // 关闭弹窗：清理取消当前会话，且清空 fileColTypes 不再挂起 debounce
    ctx.state.modelValue = false
    await ctx.flush()
    const reqCancel = take('/api/import/cancel')
    eq(JSON.stringify(reqCancel.body), JSON.stringify({ token: 'tok-new' }), 'cleanup cancels live session token')
    const callsAfterCleanup = calls.length
    reqCancel.resolve({ ok: true })
    await tick(520); await ctx.flush()
    eq(calls.slice(callsAfterCleanup).filter((r) => r.url === '/api/import/preview').length, 0, 'cleanup clearing fileColTypes did not schedule extra preview')
    eq(pending.length, 0, 'cleanup left no pending timer/request')
    ctx.app.unmount()

    // 上传中关闭：迟到上传结果创建的新会话必须被取消，且不进入预览
    resetNet()
    const ctx2 = mountSFC(Comp, { modelValue: true })
    await ctx2.flush()
    const p2 = dialogFileInput(ctx2).props.onChange({ target: { files: [{ name: 'close-mid-upload.csv', size: 10 }], value: '' } })
    await ctx2.flush(0)
    fr.flush()
    await ctx2.flush(5)
    const up2 = take('/api/import/upload')
    ctx2.state.modelValue = false
    await ctx2.flush()
    up2.resolve({ ok: true, session: { token: 'tok-orphan' } })
    await p2.catch(() => {})
    await ctx2.flush(10)
    const cancel2 = take('/api/import/cancel')
    eq(JSON.stringify(cancel2.body), JSON.stringify({ token: 'tok-orphan' }), 'late upload after close cancels newly created session')
    cancel2.resolve({ ok: true })
    await ctx2.flush(10)
    eq(calls.filter((r) => r.url === '/api/import/preview').length, 0, 'closed upload does not enter preview flow')
    eq(ctx2.errors.length, 0, 'no runtime errors in close-mid-upload flow')
    ctx2.app.unmount()
  } finally { fr.restore() }
})

// 清理测试临时目录（编译后的 SFC / element-plus 桩）
try { rmSync(TMP, { recursive: true, force: true }) } catch { /* Windows 仍被 ESM 缓存占用时忽略 */ }

// ---------- 汇总 ----------
console.log(`\nSummary: ${pass} passed, ${fail} failed`)
process.exit(fail ? 1 : 0)
