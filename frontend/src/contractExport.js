// 结果契约（ResultSchema）导出：把「当前最后渲染图 PNG」与契约 JSON 作为同名文件成对交付。
// - 文件基名统一为 glyph-result-<ts>，PNG: .png，JSON: .json；payload.files = [实际 PNG 文件名]。
// - 先取图 blob：取不到图就报错，不生成引用不存在文件的 JSON。
// - 代码图（原始 R 代码渲染）不发送无关的 spec.spec（它属于背后的规格画布，并非当前代码图的元数据），
//   改用 notes 明示这是代码图；spec 模式才发送 spec，让契约的 spec 表/字段与图一致。
// 纯逻辑 + 依赖注入（exportContract API / download），可直接 Node 测试。

export const CODE_PLOT_CONTRACT_NOTES = Object.freeze([
  '当前交付为代码图：图形由原始 R 代码直接渲染，不由 Glyph 绘图规格（spec）绘制，因此未包含规格图层/标度/主题元数据。',
  'extras.code 为该代码图实际绘制的 R 代码；随附 PNG 为同一最后渲染结果。'
])

export function buildContractPayload({ mode = 'spec', title = '', files = [], code = '', spec = null, notes = [] } = {}) {
  const isCode = mode === 'code'
  const payload = {
    title: String(title || '').trim() || 'Glyph figure',
    files: Array.isArray(files) ? files.filter(Boolean).map(String) : [String(files)],
    code: code == null ? '' : String(code)
  }
  if (!isCode) {
    // spec 模式：只有真实绘图规格才发送；缺失按空规格对象处理
    payload.spec = (spec && typeof spec === 'object' && !Array.isArray(spec)) ? spec : {}
  }
  const nt = (Array.isArray(notes) ? notes : [notes]).map((x) => String(x || '').trim()).filter(Boolean)
  if (nt.length) payload.notes = nt
  return payload
}

function base64ToBytes(b64) {
  if (typeof atob !== 'function') throw new Error('当前环境不支持解码内嵌预览图')
  const bin = atob(String(b64))
  const bytes = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i)
  return bytes
}

export async function fetchRenderedFigureBlob(last, fetchImpl = (...a) => fetch(...a)) {
  if (!last) throw new Error('还没有可交付的渲染图，请先渲染一张图')
  const url = last.pngUrl ? String(last.pngUrl) : ''
  if (url) {
    let r
    try { r = await fetchImpl(url) } catch (e) {
      throw new Error('读取当前渲染图失败：' + ((e && e.message) || e))
    }
    if (!r || !r.ok) throw new Error(`读取当前渲染图失败：HTTP ${(r && r.status) || '?'}`)
    let blob
    try { blob = await r.blob() } catch (e) {
      throw new Error('读取当前渲染图失败：' + ((e && e.message) || e))
    }
    if (!blob || (typeof blob.size === 'number' && blob.size === 0)) {
      throw new Error('当前渲染图为空，无法导出结果契约')
    }
    return blob
  }
  if (last.png && typeof last.png === 'string') {
    let bytes
    try { bytes = base64ToBytes(last.png) } catch (e) {
      throw new Error('当前渲染图数据无法读取：' + ((e && e.message) || e))
    }
    if (!bytes.length) throw new Error('当前渲染图为空，无法导出结果契约')
    return new Blob([bytes], { type: 'image/png' })
  }
  throw new Error('还没有可交付的渲染图，请先渲染一张图')
}

export async function deliverContract({
  mode = 'spec', title = '', code = '', spec = null, last = null,
  exportContract, download, now = Date.now,
  fetchImpl = (...a) => fetch(...a)
} = {}) {
  // 1) 先拿到真实图片内容：失败则直接抛错（不调用契约、不下载任何 JSON）
  const figureBlob = await fetchRenderedFigureBlob(last, fetchImpl)
  // 2) 统一 basename；PNG 文件名同时写入契约 files，与实际下载的 PNG 完全一致
  const stamp = typeof now === 'function' ? now() : now
  const base = `glyph-result-${stamp}`
  const pngName = `${base}.png`
  const jsonName = `${base}.json`
  const payload = buildContractPayload({
    mode, title, files: [pngName], code, spec,
    notes: mode === 'code' ? [...CODE_PLOT_CONTRACT_NOTES] : []
  })
  // 3) 调用后端生成契约；失败不下载任何文件，避免留下引用缺失 PNG 的 JSON
  if (typeof exportContract !== 'function') throw new Error('缺少契约生成接口')
  const res = await exportContract(payload)
  if (!res || !res.ok) throw new Error((res && res.error) || '生成结果契约失败')
  if (!res.result || typeof res.result !== 'object') throw new Error('后端未返回有效的结果契约 result')
  const issues = Array.isArray(res.issues) ? res.issues : []
  // 4) 成对下载：先 PNG 后同名 JSON（files 引用即 pngName）
  if (typeof download !== 'function') throw new Error('缺少下载能力')
  download(figureBlob, pngName)
  download(new Blob([JSON.stringify(res.result, null, 2)], { type: 'application/json' }), jsonName)
  return { pngName, jsonName, payload, issues, result: res.result }
}
