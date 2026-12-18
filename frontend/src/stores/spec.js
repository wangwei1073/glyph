// Glyph - 绘图规格 store：spec 是唯一的绘图事实来源
import { defineStore } from 'pinia'
import { renderPlot, rawRender } from '../api'
import { useDataStore } from './data'

// 用户自定义默认风格：主题面板「存为我的默认」写入，新建/清空画布时自动套用。
// 只存本机（localStorage），不随项目文件走——项目文件自带完整 spec。
const USER_DEFAULT_KEY = 'Glyph-user-default-v1'
function loadUserDefault() {
  try {
    const o = JSON.parse(localStorage.getItem(USER_DEFAULT_KEY) || 'null')
    return (o && typeof o === 'object') ? o : null
  } catch { return null }
}
export function saveUserDefault(o) {
  try { localStorage.setItem(USER_DEFAULT_KEY, JSON.stringify(o || {})) } catch { /* 忽略 */ }
}
export function clearUserDefault() {
  try { localStorage.removeItem(USER_DEFAULT_KEY) } catch { /* 忽略 */ }
}

// 纯函数：构造默认主题（测试可直接调用）。ud = 用户「我的默认」存储对象。
export function buildDefaultTheme(ud) {
  const udTheme = (ud && ud.theme && ud.theme.base) ? ud.theme : null
  return {
    base: udTheme ? udTheme.base : 'prism',
    args: { palette: 'black_and_white', base_size: 12, ...(udTheme ? (udTheme.args || {}) : {}) },
    elements: { ...(udTheme ? (udTheme.elements || {}) : {}) }
  }
}
// 纯函数：载入项目时合并主题。旧草稿的空主题（base/args/elements 全空）回落默认，
// 只要用户表达过任何主题意图（选了基础主题 / 改过参数或元素）就保留。
export function mergeThemeDefaults(baseTheme, incomingTheme) {
  const o = incomingTheme || {}
  const noBase = !o.base
  const noArgs = !o.args || !Object.keys(o.args).length
  const noEls = !o.elements || !Object.keys(o.elements).length
  if (noBase && noArgs && noEls) return JSON.parse(JSON.stringify(baseTheme))
  return { ...baseTheme, ...o }
}

function blankLast() {
  return {
    pngUrl: null, png: null, code: '', warnings: [], messages: [], error: null,
    elapsed: 0, ok: false, renderedFromCode: false
  }
}
function specHasContent(sp) {
  if (!sp) return false
  const cb = sp.combine
  return !!(Array.isArray(sp.layers) && sp.layers.length) ||
    !!(cb && cb.active && Array.isArray(cb.slots) && cb.slots.length)
}
function draftValid(d) {
  return !!(d && d.spec && typeof d.spec === 'object' && specHasContent(d.spec))
}
function sameSource(a, b) {
  const x = a || { type: 'none' }
  const y = b || { type: 'none' }
  const tx = x.type || 'none'
  const ty = y.type || 'none'
  if (tx !== ty) return false
  if (tx === 'dataset') return x.name === y.name
  if (tx === 'user') return String(x.id) === String(y.id)
  return true
}

function defaultSpec() {
  // 默认出图风格：Prism 期刊风（未装 ggprism 时启动后会回退到 minimal）；
  // 用户存过「我的默认」则覆盖主题（base/args/elements 逐层合并，缺字段回退内置值）
  const ud = loadUserDefault()
  return {
    data: { source: { type: 'none' }, filter: '', mutate: [], sample: null, seed: null, filterDisabled: false, sampleDisabled: false, types: [], text: [], outliers: [], fillna: [], dropnaCols: [], dropnaHow: 'any', dropnaDisabled: false, dedupCols: [], dedupEnabled: false },
    layers: [],
    scales: [],
    coord: { type: '', params: {}, flip: false },
    facet: null,
    labs: {},
    guides: {},
    annotations: [],
    // 图上显著性标注（L3）：[{kind:'bracket'|'text', group1, group2, label, yPos?}]
    sigMarks: [],
    theme: buildDefaultTheme(ud),
    combine: { active: false, slots: [], layout: {}, annotation: {} }
  }
}

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v))

// 项目标识：图库按项目隔离；持久化到 localStorage，刷新后仍是同一个项目
const PROJECT_ID_KEY = 'Glyph-project-id'
function newProjectId() {
  try {
    if (typeof crypto !== 'undefined' && crypto.randomUUID) return crypto.randomUUID()
  } catch { /* 忽略 */ }
  return 'p-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8)
}
function currentProjectId() {
  try {
    const saved = localStorage.getItem(PROJECT_ID_KEY)
    if (saved && saved.trim()) return saved.trim()
  } catch { /* 忽略 */ }
  const id = newProjectId()
  try { localStorage.setItem(PROJECT_ID_KEY, id) } catch { /* 忽略 */ }
  return id
}
// 工作区存在时，projectId 由目录派生（见 R/workspace.R 的 id_of），
// 这样「一个目录 = 一个项目」，换浏览器或换机器打开同一目录看到的是同一份图库。
// 没有工作区时退回 localStorage 里的随机 UUID（与旧版行为一致）。

// 未保存草稿（崩溃/误关恢复）：只存 spec，数据本身由服务端 userdata/ 持久化
const DRAFT_KEY = 'Glyph-draft-v1'
// 「待恢复」草稿快照：启动时发现草稿后另存一份，直到用户点 恢复/丢弃。
// 之后的新编辑只写 DRAFT_KEY，不会覆盖 / 清掉这里提供的恢复机会。
const DRAFT_OFFER_KEY = 'Glyph-draft-offer-v1'

export const useSpecStore = defineStore('spec', {
  state: () => ({
    spec: defaultSpec(),
    selectedLayer: 0,
    projectId: currentProjectId(),
    autoRender: true,
    rendering: false,
    renderQueued: false,
    // pngUrl: /api/plot/xxx.png（后端落盘）；png: base64 备用
    last: blankLast(),
    pendingCode: '',
    // 外部推送的代码是否要在填入编辑器后立即运行（/api/code/push 的 run 标记）
    pendingCodeRun: false,
    // 画布内容来自哪个图库条目（打开 spec 图后记下）。
    // 用于「存入图库」时决定是覆盖更新那条、还是另存为新条目。
    sourcePinId: '',
    sourcePinLabel: '',
    renderOpts: (() => {
      const ud = loadUserDefault()
      return { width: 900, height: 560, dpi: 150, ...((ud && ud.renderOpts) || {}) }
    })(),
    dark: false,
    history: [],
    future: [],
    renderToken: 0,
    // 「画布想显示什么」的显式意图，不依赖 last 里的标志（避免旧结果残留/被旧响应覆盖）：
    //   'spec' → 按当前绘图规格渲染；'code' → 运行 codeSource 这段原始代码
    // codePinId 指向图库代码条目：后端据此用保存时的数据快照渲染（分清是哪个数据集）
    renderMode: 'spec',
    codeSource: '',
    codePinId: '',
    // 历史合并状态：连续编辑同一字段（打字/滑杆/拖色）合计为一步
    _lastEditKey: '',
    _lastEditAt: 0,
    _editGroup: 0,
    _pendingGuess: false,   // 换源后等新列到位再给空 aes 图层猜映射（见 guessPending）
    savedHash: '',      // 最近一次「保存项目 / 载入项目」时的 spec 指纹
    draftAt: 0          // 草稿最近写入时间
  }),
  getters: {
    curLayer(state) {
      return state.spec.layers[state.selectedLayer] || null
    },
    canUndo(state) {
      return state.history.length > 0
    },
    canRedo(state) {
      return state.future.length > 0
    },
    hasPlot(state) {
      return !!state.last.pngUrl || !!state.last.png
    },
    // 「画布上有没有东西可画」= 有图层或有拼图槽位。
    // 注意：不要在这里判断 last.pngUrl/png —— 原始代码模式渲染出的图也会写进 last，
    // 若把它算作「有内容」，空画布就会显示一张空白图、并吞掉首屏引导。
    // 需要「有没有渲染结果」时用 hasPlot。
    hasContent(state) {
      const cb = state.spec.combine
      return state.spec.layers.length > 0 ||
        !!(cb && cb.active && cb.slots && cb.slots.length)
    },
    composeActive(state) {
      const cb = state.spec.combine
      return !!(cb && cb.active && cb.slots && cb.slots.length)
    },
    // 显式渲染意图：代码模式（与 last 里最近一次结果无关）
    codeMode(state) {
      return state.renderMode === 'code'
    },
    imgSrc(state) {
      return state.last.pngUrl || (state.last.png ? `data:image/png;base64,${state.last.png}` : null)
    },
    // 有内容且与「已保存」指纹不同 → 未保存
    dirty(state) {
      if (!specHasContent(state.spec)) return false
      return state.savedHash !== JSON.stringify(state.spec)
    }
  },
  actions: {
    // setProjectId 只在下方「项目」区定义（对象字面量重复键会被后者静默覆盖，勿在此重复）
    // 清掉「当前画面 / 渲染意图」：载入或清空后旧代码图和旧结果都不能继续显示，
    // 在飞的渲染也由 renderToken 守卫作废。
    _resetRenderState() {
      this.renderToken++
      this.renderQueued = false
      this.renderMode = 'spec'
      this.codeSource = ''
      this.codePinId = ''
      this.last = blankLast()
      this._lastEditKey = ''
      this._lastEditAt = 0
      this._editGroup = 0
      this._pendingGuess = false
    },
    // keepHistory: 「清空画布」需要在清空后仍能 Ctrl+Z 撤销（App.vue 调用）
    reset(opts = {}) {
      const keepHistory = !!(opts && opts.keepHistory)
      if (!keepHistory) this.history = []
      this.future = []
      this.spec = defaultSpec()
      this.ensureDefaultTheme()
      this.selectedLayer = 0
      this.savedHash = ''
      this._resetRenderState()
    },

    // ---- 草稿：自动保存 / 崩溃恢复 -------------------------------------
    markSaved() {
      this.savedHash = JSON.stringify(this.spec)
      this.clearDraft()
    },
    saveDraft() {
      // 纯拼图（combine 有槽位、没有 layers）同样要自动存草稿；是否有内容统一看 hasContent
      if (!this.hasContent || !this.dirty) { this.clearDraft(); return false }
      try {
        localStorage.setItem(DRAFT_KEY, JSON.stringify({
          at: Date.now(), spec: this.spec, renderOpts: this.renderOpts
        }))
        this.draftAt = Date.now()
        return true
      } catch {
        return false
      }
    },
    readDraft() {
      try {
        // 有待决定的草稿快照时优先返回它（它代表「更早、尚未被处理」的那份）
        const raw = localStorage.getItem(DRAFT_OFFER_KEY) || localStorage.getItem(DRAFT_KEY)
        const d = JSON.parse(raw || 'null')
        return draftValid(d) ? d : null
      } catch {
        return null
      }
    },
    // 启动发现草稿后调用：另存一份「待决定」快照，之后的新编辑不会覆盖它
    holdDraft(d) {
      if (!draftValid(d)) return false
      try {
        localStorage.setItem(DRAFT_OFFER_KEY, JSON.stringify(d))
        return true
      } catch {
        return false
      }
    },
    clearDraft() {
      // 只清「当前自动草稿」，不动待恢复快照（见 discardDraft / restoreDraft）
      try { localStorage.removeItem(DRAFT_KEY) } catch { /* 忽略 */ }
      this.draftAt = 0
    },
    // 用户点了「丢弃」：移除待恢复快照；若自动草稿正是同一份内容也一并清掉，
    // 若 DRAFT_KEY 已是用户在新画布上的编辑则保留。
    discardDraft() {
      try {
        const offer = JSON.parse(localStorage.getItem(DRAFT_OFFER_KEY) || 'null')
        const cur = JSON.parse(localStorage.getItem(DRAFT_KEY) || 'null')
        localStorage.removeItem(DRAFT_OFFER_KEY)
        if (offer && (!cur || JSON.stringify(cur.spec) === JSON.stringify(offer.spec))) {
          localStorage.removeItem(DRAFT_KEY)
        }
      } catch { /* 忽略 */ }
      this.draftAt = 0
    },
    restoreDraft(draft) {
      if (!draft || !draft.spec) return
      this.loadProject(draft.spec)
      if (draft.renderOpts) this.renderOpts = { ...this.renderOpts, ...draft.renderOpts }
      this.savedHash = ''   // 恢复出来的内容仍算「未保存」，提醒用户另存
      // 用户已经选择恢复：待决定快照不再提示（当前内容随后的自动保存会写回 DRAFT_KEY）
      try { localStorage.removeItem(DRAFT_OFFER_KEY) } catch { /* 忽略 */ }
    },
    // ---- 历史 ----
    // 在修改 spec 之前记录当前状态。相同快照不重复入栈（组件先 pushHistory 再调
    // 本 store 的 action 不会双记）；beginHistoryGroup()/endHistoryGroup() 之间不记录。
    pushHistory() {
      if (this._editGroup > 0) return
      const cur = JSON.stringify(this.spec)
      if (this.history[this.history.length - 1] !== cur) {
        this.history.push(cur)
        if (this.history.length > 60) this.history.shift()
      }
      this.future = []
      this._lastEditKey = ''
      this._lastEditAt = 0
    },
    // 通用编辑入口：相同 key 且在 windowMs 内的连续编辑合并为一步（打字/滑杆/拖色）。
    // 结构性动作直接 pushHistory() 单独成步。
    recordEdit(key = '', windowMs = 900) {
      if (this._editGroup > 0) return
      const now = Date.now()
      if (key && this._lastEditKey === key && (now - this._lastEditAt) <= windowMs) {
        this._lastEditAt = now
        return
      }
      this.pushHistory()
      this._lastEditKey = key || ''
      this._lastEditAt = key ? now : 0
    },
    // 把一组连续修改（如一次循环设置多个字段）合并为一步撤销
    beginHistoryGroup() {
      if (this._editGroup === 0) this.pushHistory()
      this._editGroup++
    },
    endHistoryGroup() {
      if (this._editGroup > 0) this._editGroup--
      if (this._editGroup === 0) { this._lastEditKey = ''; this._lastEditAt = 0 }
    },
    // 作废所有在飞的渲染响应（下一次 renderNow 会重新读取显式意图）
    invalidateRender() {
      this.renderToken++
    },
    undo() {
      if (!this.history.length) return
      this.future.push(JSON.stringify(this.spec))
      this.spec = JSON.parse(this.history.pop())
      this.selectedLayer = clamp(this.selectedLayer, 0, Math.max(0, this.spec.layers.length - 1))
      this._lastEditKey = ''
      this._lastEditAt = 0
      this.invalidateRender()
    },
    redo() {
      if (!this.future.length) return
      this.history.push(JSON.stringify(this.spec))
      this.spec = JSON.parse(this.future.pop())
      this._lastEditKey = ''
      this._lastEditAt = 0
      this.invalidateRender()
    },

    // ---- 数据 ----
    // 清掉「列绑定」的数据准备步骤（换了数据源后旧列名/表达式不再有效）。
    // 保留与列无关的 sample / seed / sampleDisabled；返回是否真的改了东西。
    clearPrep({ record = true } = {}) {
      const sd = this.spec.data
      if (!sd) return false
      const dirty = !!(String(sd.filter || '').trim() ||
        (sd.mutate || []).length || (sd.types || []).length || (sd.text || []).length ||
        (sd.outliers || []).length || (sd.fillna || []).length || (sd.dropnaCols || []).length ||
        (sd.dedupCols || []).length || sd.filterDisabled || sd.dropnaDisabled || sd.dedupEnabled)
      if (!dirty) return false
      if (record) this.pushHistory()
      sd.filter = ''
      sd.filterDisabled = false
      sd.mutate = []
      sd.types = []
      sd.text = []
      sd.outliers = []
      sd.fillna = []
      sd.dropnaCols = []
      sd.dropnaDisabled = false
      sd.dedupCols = []
      sd.dedupEnabled = false
      return true
    },
    setSource(source) {
      // 同一个数据源重复设置（上传/粘贴后组件再同步一次）不应产生历史或清掉准备步骤
      if (sameSource(this.spec.data.source, source)) return
      this.pushHistory()
      this.spec.data.source = source || { type: 'none' }
      // 换源后旧的 filter/mutate/types… 都绑定旧数据列，必须清掉，否则新数据直接 400
      this.clearPrep({ record: false })
      // 给空图层猜 aes / 默认配色：新列要等 data.select → refresh 才到（调用方现在先
      // setSource 再 select），所以这里只挂起，列刷新成功后由 guessPending() 完成。
      // 不能拿旧的 data.columns（上一数据源）来猜新数据的映射。
      this._pendingGuess = true
    },
    // data store 成功拿到新列后调用：给仍无 aes 的图层按新列猜映射 + 同步默认配色
    guessPending() {
      if (!this._pendingGuess) return false
      const ds = useDataStore()
      if (!ds.colNames.length) return false
      this._pendingGuess = false
      let changed = false
      for (const l of this.spec.layers) {
        if (l.aes && !Object.keys(l.aes).length) {
          this.guessAes(l)
          if (Object.keys(l.aes).length) changed = true
        }
      }
      this.syncDefaultPalette('fill')
      this.syncDefaultPalette('colour')
      return changed
    },
    guessAes(layer) {
      const ds = useDataStore()
      const meta = useMetaStoreSafe()
      const g = meta.geomByName[layer.geom]
      const req = (g && g.aes.required) || ['x', 'y']
      const nums = ds.columns.filter(c => c.type === 'numeric').map(c => c.name)
      const others = ds.columns.filter(c => c.type !== 'numeric').map(c => c.name)
      const ordered = [...nums, ...others]
      if (!ordered.length) return
      let ci = 0
      for (const a of req) {
        if (a === 'group') continue
        if (ci < ordered.length && !layer.aes[a]) layer.aes[a] = { map: ordered[ci++] }
      }
    },

    // ---- 图层 ----
    addLayer(geomName) {
      this.pushHistory()
      const layer = { geom: geomName, stat: '', position: { type: '', params: {} }, aes: {}, params: {}, aesParams: {}, visible: true }
      this.guessAes(layer)
      this.spec.layers.push(layer)
      this.selectedLayer = this.spec.layers.length - 1
      this.syncDefaultPalette('fill')
      this.syncDefaultPalette('colour')
    },
    // 图层显隐：隐藏的层不参与出图，但仍保留在列表里（可随时恢复）
    toggleLayerVisible(i) {
      const layer = this.spec.layers[i]
      if (!layer) return
      this.pushHistory()
      layer.visible = layer.visible === false
      this.renderNow()
    },
    // 多重标度（ggnewscale）：在该层之前插入 new_scale_*()，
    // 让这一层及其后重新开始一套 fill/colour 标度
    toggleLayerResetScale(i, kind = 'fill') {
      const layer = this.spec.layers[i]
      if (!layer) return
      if (i === 0) return   // 第一层前面没有标度可重置
      this.pushHistory()
      const cur = Array.isArray(layer.resetScale)
        ? layer.resetScale.slice()
        : (layer.resetScale ? [layer.resetScale] : [])
      const idx = cur.indexOf(kind)
      if (idx >= 0) cur.splice(idx, 1)
      else cur.push(kind)
      if (cur.length) layer.resetScale = cur
      else delete layer.resetScale
      this.renderNow()
    },
    removeLayer(i) {
      this.pushHistory()
      this.spec.layers.splice(i, 1)
      this.selectedLayer = clamp(this.selectedLayer, 0, Math.max(0, this.spec.layers.length - 1))
    },
    dupLayer(i) {
      this.pushHistory()
      const copy = JSON.parse(JSON.stringify(this.spec.layers[i]))
      this.spec.layers.splice(i + 1, 0, copy)
      this.selectedLayer = i + 1
    },
    moveLayer(i, dir) {
      const j = i + dir
      if (j < 0 || j >= this.spec.layers.length) return
      this.pushHistory()
      const arr = this.spec.layers
      ;[arr[i], arr[j]] = [arr[j], arr[i]]
      this.selectedLayer = j
    },
    selectLayer(i) { this.selectedLayer = i },

    // ---- 图层细节 ----
    setLayerAes(i, aesName, value) {
      const layer = this.spec.layers[i]
      if (!layer) return
      const empty = value === null || value === undefined || value === ''
      const cur = layer.aes[aesName]
      if (empty ? cur === undefined : JSON.stringify(cur) === JSON.stringify(value)) return
      this.recordEdit(`layerAes:${i}:${aesName}`)
      if (empty) delete layer.aes[aesName]
      else layer.aes[aesName] = value
      if (aesName === 'fill' || aesName === 'colour') this.syncDefaultPalette(aesName)
    },
    // 图层开关（inherit.aes / show.legend）
    setLayerFlag(i, name, value) {
      const layer = this.spec.layers[i]
      if (!layer) return
      if (value === undefined) {
        if (!(name in layer)) return
        this.recordEdit(`layerFlag:${i}:${name}`)
        delete layer[name]
      } else {
        if (layer[name] === value) return
        this.recordEdit(`layerFlag:${i}:${name}`)
        layer[name] = value
      }
    },
    setLayerStat(i, stat) {
      const layer = this.spec.layers[i]
      if (!layer) return
      const v = stat || ''
      if ((layer.stat || '') === v) return
      this.recordEdit(`layerStat:${i}`)
      layer.stat = v
    },
    setLayerPosition(i, position) {
      const layer = this.spec.layers[i]
      if (!layer) return
      const next = position || { type: '', params: {} }
      if (JSON.stringify(layer.position || {}) === JSON.stringify(next)) return
      this.recordEdit(`layerPosition:${i}`)
      layer.position = next
    },
    setLayerPositionParam(i, name, v) {
      const layer = this.spec.layers[i]
      if (!layer) return
      if (!layer.position) layer.position = { type: '', params: {} }
      if (!layer.position.params) layer.position.params = {}
      const cur = layer.position.params[name]
      if (v === null || v === undefined) {
        if (cur === undefined) return
        this.recordEdit(`layerPositionParam:${i}:${name}`)
        delete layer.position.params[name]
      } else {
        if (JSON.stringify(cur) === JSON.stringify(v)) return
        this.recordEdit(`layerPositionParam:${i}:${name}`)
        layer.position.params[name] = v
      }
    },
    // 默认配色：离散 fill/colour 映射且用户没设过标度时，自动挂一个 Prism 配色
    // （标度面板可见、可改；取消映射会移除，改过类型则保留用户选择）
    syncDefaultPalette(aesName) {
      const meta = useMetaStoreSafe()
      if (!meta.ext || !meta.ext.ggprism) return
      const ds = useDataStore()
      const cols = new Set()
      for (const l of this.spec.layers) {
        const v = l.aes && l.aes[aesName]
        if (v && typeof v === 'object' && v.map) cols.add(String(v.map))
      }
      let want = cols.size > 0
      if (want) {
        want = [...cols].every((name) => {
          const c = (ds.columns || []).find(x => x.name === name)
          return c && ['factor', 'character', 'logical'].includes(c.type)
        })
      }
      const idx = this.spec.scales.findIndex(s => s.aes === aesName)
      const existing = idx >= 0 ? this.spec.scales[idx] : null
      if (want && (!existing || existing.auto)) {
        const next = {
          aes: aesName, type: 'prism', params: { palette: 'floral' },
          position: '', secAxis: null, auto: true
        }
        if (existing) this.spec.scales[idx] = next
        else this.spec.scales.push(next)
      } else if (!want && existing && existing.auto) {
        this.spec.scales.splice(idx, 1)
      }
    },
    // 启动后兜底：没装 ggprism 时把默认 Prism 主题换成 minimal
    ensureDefaultTheme() {
      if (this.spec.theme.base !== 'prism') return
      const meta = useMetaStoreSafe()
      // meta 尚未加载完成时不要下结论，否则会把 prism 误判成不可用而永久降级
      if (!meta.loaded || !meta.themeByName) return
      if (!meta.themeByName['prism']) {
        this.spec.theme.base = 'minimal'
        this.spec.theme.args = { base_size: 12 }
      }
    },
    // 更换图层类型：保留新 geom 接受的 aes 映射/常量与参数，其余清理
    // （ggplot2 的 layer() 遇到无法识别的参数会直接报错，故按 registry 交集过滤）
    changeGeom(i, newGeom) {
      const layer = this.spec.layers[i]
      if (!layer || layer.geom === newGeom) return
      this.pushHistory()
      const meta = useMetaStoreSafe()
      const allowedAes = new Set(meta.layerAes(newGeom))
      // 兼容三种形态：裸原始值（ParamPanel 直接写入）、{value}/{map}/{expr} 包装
      const okVal = (v) => v !== null && v !== undefined && v !== '' && (
        typeof v !== 'object' ||
        ('map' in v && String(v.map ?? '') !== '') ||
        ('expr' in v && String(v.expr || '').trim() !== '') ||
        'value' in v
      )
      const aes = {}
      for (const k of Object.keys(layer.aes || {})) {
        if (allowedAes.has(k) && okVal(layer.aes[k])) aes[k] = layer.aes[k]
      }
      layer.aes = aes
      const allowParams = new Set([
        ...meta.layerParams(newGeom).map(p => p.name),
        ...meta.layerStatParams(newGeom).map(p => p.name)
      ])
      const params = {}
      for (const k of Object.keys(layer.params || {})) if (allowParams.has(k)) params[k] = layer.params[k]
      layer.params = params
      const aesParams = {}
      for (const k of Object.keys(layer.aesParams || {})) {
        if (allowedAes.has(k) && okVal(layer.aesParams[k])) aesParams[k] = layer.aesParams[k]
      }
      layer.aesParams = aesParams
      layer.geom = newGeom
      this.syncDefaultPalette('fill')
      this.syncDefaultPalette('colour')
    },
    setLayerParam(i, name, value) {
      const layer = this.spec.layers[i]
      if (!layer) return
      const empty = value === null || value === undefined || value === ''
      const cur = layer.params[name]
      if (empty ? cur === undefined : JSON.stringify(cur) === JSON.stringify(value)) return
      this.recordEdit(`layerParam:${i}:${name}`)
      if (empty) delete layer.params[name]
      else layer.params[name] = value
    },

    // ---- 标度 ----
    addScale(aes) {
      this.pushHistory()
      const exists = this.spec.scales.find(s => s.aes === aes)
      if (!exists) this.spec.scales.push({ aes, type: '', params: {}, position: '', secAxis: null })
    },
    removeScale(i) {
      this.pushHistory()
      this.spec.scales.splice(i, 1)
    },
    // 修改标度的非参数字段（type / auto / position / secAxis 等）。
    // key 用于把连续编辑（如次轴公式打字）合并为一步撤销；结构性改动不传 key。
    setScale(i, patch, key = '') {
      const sc = this.spec.scales[i]
      if (!sc) return
      if (JSON.stringify({ ...sc, ...patch }) === JSON.stringify(sc)) return
      if (key) this.recordEdit(`scale:${i}:${key}`)
      else this.pushHistory()
      Object.assign(sc, patch)
    },
    setScaleParam(i, name, v) {
      const sc = this.spec.scales[i]
      if (!sc) return
      if (!sc.params) sc.params = {}
      const cur = sc.params[name]
      const empty = v === null || v === undefined
      if (empty ? (cur === undefined && sc.auto === false)
        : (JSON.stringify(cur) === JSON.stringify(v) && sc.auto === false)) return
      this.recordEdit(`scaleParam:${i}:${name}`)
      sc.auto = false
      if (empty) delete sc.params[name]
      else sc.params[name] = v
    },

    // ---- 其他组件 ----
    setCoord(patch, key = '') {
      if (key) this.recordEdit(`coord:${key}`)
      else this.pushHistory()
      Object.assign(this.spec.coord, patch)
      if (patch.type === '') this.spec.coord.params = {}
    },
    setFacet(f, key = '') {
      if (key) this.recordEdit(key)
      else this.pushHistory()
      this.spec.facet = f
    },
    setTheme(patch, key = '') {
      if (key) this.recordEdit(`theme:${key}`)
      else this.pushHistory()
      Object.assign(this.spec.theme, patch)
    },

    // ---- 图表标签 / 图例（LabsGuidePanel）----
    setLab(key, v) {
      const empty = !v || !String(v).trim()
      const cur = this.spec.labs[key]
      if (empty ? cur === undefined : cur === v) return
      this.recordEdit(`lab:${key}`)
      if (empty) delete this.spec.labs[key]
      else this.spec.labs[key] = v
    },
    setGuide(aes, value) {
      if (!this.spec.guides) this.spec.guides = {}
      const cur = this.spec.guides[aes]
      const next = (value === null || value === undefined || value === '') ? undefined : value
      if (JSON.stringify(cur) === JSON.stringify(next)) return
      this.recordEdit(`guide:${aes}`)
      if (next === undefined) delete this.spec.guides[aes]
      else this.spec.guides[aes] = next
    },
    setGuideParam(aes, name, v) {
      const g = this.spec.guides[aes]
      if (!g || typeof g === 'string') return
      if (!g.params) g.params = {}
      const cur = g.params[name]
      const empty = v === null || v === undefined
      if (empty ? cur === undefined : JSON.stringify(cur) === JSON.stringify(v)) return
      this.recordEdit(`guideParam:${aes}:${name}`)
      if (empty) delete g.params[name]
      else g.params[name] = v
    },

    // ---- 注释（AnnotatePanel）----
    addAnnotation(ann) {
      this.pushHistory()
      if (!Array.isArray(this.spec.annotations)) this.spec.annotations = []
      this.spec.annotations.push(ann)
      return this.spec.annotations.length - 1
    },
    removeAnnotation(i) {
      if (!this.spec.annotations || !this.spec.annotations[i]) return
      this.pushHistory()
      this.spec.annotations.splice(i, 1)
    },
    setAnnotationParam(i, name, v) {
      const a = this.spec.annotations && this.spec.annotations[i]
      if (!a) return
      if (!a.params) a.params = {}
      const cur = a.params[name]
      const empty = v === null || v === undefined
      if (empty ? cur === undefined : JSON.stringify(cur) === JSON.stringify(v)) return
      this.recordEdit(`annotationParam:${i}:${name}`)
      if (empty) delete a.params[name]
      else a.params[name] = v
    },
    setAnnotationGeom(i, geom) {
      const a = this.spec.annotations && this.spec.annotations[i]
      if (!a || a.geom === geom) return
      this.recordEdit(`annotationGeom:${i}`)
      a.geom = geom
    },

    // ---- 拼图（PinPanel）----
    setCombineActive(on) {
      if (!this.spec.combine) this.spec.combine = { active: false, slots: [], layout: {}, annotation: {} }
      if (!!this.spec.combine.active === !!on) return
      this.pushHistory()
      this.spec.combine.active = !!on
    },
    // section: 'layout' | 'annotation' | 'style'
    setCombineField(section, name, v) {
      const c = this.spec.combine
      if (!c) return
      let target
      if (section === 'style') {
        if (!c.annotation) c.annotation = {}
        if (!c.annotation.style) {
          // 没有样式对象时清除一个字段是空操作（不能为读默认样式而写 spec）
          if (v === null || v === undefined || v === '') return
          c.annotation.style = {}
        }
        target = c.annotation.style
      } else {
        if (!c[section]) c[section] = {}
        target = c[section]
      }
      const cur = target[name]
      const empty = v === null || v === undefined || v === ''
      if (empty ? cur === undefined : JSON.stringify(cur) === JSON.stringify(v)) return
      this.recordEdit(`combine:${section}:${name}`)
      if (empty) delete target[name]
      else target[name] = v
      if (section === 'style' && Object.keys(target).length === 0) delete c.annotation.style
    },
    resetCombineStyle() {
      const c = this.spec.combine
      if (!c || !c.annotation || !c.annotation.style) return
      this.pushHistory()
      delete c.annotation.style
    },
    setCombineSlotPin(i, pin) {
      const sl = this.spec.combine && this.spec.combine.slots && this.spec.combine.slots[i]
      if (!sl || sl.pin === pin) return
      this.recordEdit(`combine:slot:${i}:pin`)
      sl.pin = pin
    },
    setCombineSlotOp(i, op) {
      const sl = this.spec.combine && this.spec.combine.slots && this.spec.combine.slots[i]
      if (!sl || sl.op === op) return
      this.recordEdit(`combine:slot:${i}:op`)
      sl.op = op
    },

    // ---- 显著性标注（L3）----
    ensureSigMarks() {
      if (!Array.isArray(this.spec.sigMarks)) this.spec.sigMarks = []
      return this.spec.sigMarks
    },
    addSigMark(mark) {
      this.pushHistory()
      const arr = this.ensureSigMarks()
      arr.push({
        kind: mark.kind || 'bracket',
        group1: mark.group1 || '',
        group2: mark.group2 || '',
        label: mark.label || '*',
        yPos: mark.yPos ?? null
      })
      return arr.length - 1
    },
    setSigMark(i, patch) {
      const arr = this.ensureSigMarks()
      if (!arr[i]) return
      const keys = Object.keys(patch || {})
      if (!keys.some(k => JSON.stringify(arr[i][k]) !== JSON.stringify(patch[k]))) return
      // 同一条标注的同一批字段连续编辑合并为一步（单独改 yPos 与整体重排不会混在一起）
      this.recordEdit(`sigMark:${i}:${keys.slice().sort().join(',')}`)
      Object.assign(arr[i], patch)
    },
    removeSigMark(i) {
      this.pushHistory()
      const arr = this.ensureSigMarks()
      if (i >= 0 && i < arr.length) arr.splice(i, 1)
    },
    clearSigMarks() {
      this.pushHistory()
      this.spec.sigMarks = []
    },

    // ---- 项目 ----
    // 设置项目标识（工作区建立/切换时调用）。持久化到 localStorage，
    // 这样同一浏览器下次打开仍是同一个项目；换机器则由图库条目的 project 字段决定可见性。
    setProjectId(id) {
      const v = String(id || '').trim()
      if (!v || v === this.projectId) return
      this.projectId = v
      try { localStorage.setItem(PROJECT_ID_KEY, v) } catch { /* 忽略 */ }
    },
    loadProject(obj) {
      this.pushHistory()
      const base = defaultSpec()
      const merged = { ...base, ...(obj || {}) }
      // 逐层补齐默认值，避免旧版/手改的 JSON 缺字段后在组件里 undefined.push
      merged.data = { ...base.data, ...((obj && obj.data) || {}) }
      merged.coord = { ...base.coord, ...((obj && obj.coord) || {}) }
      merged.theme = { ...base.theme, ...((obj && obj.theme) || {}) }
      // 旧草稿/旧项目可能带着 theme: { base: '', args: {}, elements: {} }，
      // 直接浅合并会把默认的 Prism 主题覆盖成空 → 恢复后图变成 ggplot 原始样式。
      // 只有「用户确实表达过主题意图」（选了基础主题或改过元素）才保留，否则回落默认。
      const otheme = (obj && obj.theme) || {}
      const noBase = !otheme.base
      const noArgs = !otheme.args || !Object.keys(otheme.args).length
      const noEls = !otheme.elements || !Object.keys(otheme.elements).length
      if (noBase && noArgs && noEls) {
        merged.theme = JSON.parse(JSON.stringify(base.theme))
      } else {
        merged.theme = mergeThemeDefaults(base.theme, otheme)
      }
      merged.combine = { ...base.combine, ...((obj && obj.combine) || {}) }
      merged.layers = Array.isArray(obj && obj.layers) ? obj.layers : []
      merged.scales = Array.isArray(obj && obj.scales) ? obj.scales : []
      merged.annotations = Array.isArray(obj && obj.annotations) ? obj.annotations : []
      merged.labs = (obj && obj.labs) || {}
      merged.guides = (obj && obj.guides) || {}
      this.spec = merged
      this.ensureDefaultTheme()
      this.selectedLayer = 0
      // 通用载入入口（项目文件 / 草稿恢复 / 空项目）：不再对应任何图库条目。
      // 从图库打开 spec 图时，调用方会在这之后重新设上来源。
      this.sourcePinId = ''
      this.sourcePinLabel = ''
      // 载入的是 spec 模式项目：清掉旧代码图 / 旧结果 / 代码模式意图，并作废在飞渲染。
      // 载入代码项目时由调用方（App.vue）显式设置代码模式。
      this._resetRenderState()
    },
    // 数据源切换后，丢弃指向不存在列的映射（否则渲染报「找不到对象 'xxx'」）
    // 换数据源时按列名继承映射（同构数据批量出图）：
    // 旧映射列在新数据里找不到时，尝试大小写不敏感的唯一匹配改绑；仍无匹配留给 pruneMappings 清除
    remapMappings(oldNames, newNames) {
      const old = oldNames || []
      if (!old.length || !(newNames || []).length) return
      const lower = new Map()
      for (const n of newNames) {
        const k = n.toLowerCase()
        if (!lower.has(k)) lower.set(k, n)  // 重名歧义时取第一个，避免误绑
      }
      const remap = (v) => {
        if (!(v && typeof v === 'object' && 'map' in v && v.map)) return
        const name = String(v.map)
        if (newNames.includes(name)) return
        const hit = lower.get(name.toLowerCase())
        if (hit) v.map = hit
      }
      for (const l of this.spec.layers) {
        for (const k of Object.keys(l.aes || {})) remap(l.aes[k])
      }
    },
    pruneMappings(colNames) {
      const colSet = new Set(colNames || [])
      if (!colSet.size) return false
      let changed = false
      const stale = (v) => v && typeof v === 'object' && 'map' in v && !colSet.has(String(v.map))
      for (const l of this.spec.layers) {
        for (const k of Object.keys(l.aes || {})) {
          if (stale(l.aes[k])) { delete l.aes[k]; changed = true }
        }
        for (const k of Object.keys(l.aesParams || {})) {
          if (stale(l.aesParams[k])) { delete l.aesParams[k]; changed = true }
        }
      }
      const f = this.spec.facet
      if (f) {
        const keep = (arr) => (arr || []).filter(x => colSet.has(String(x)))
        const vars = keep(f.vars), rows = keep(f.rows), fcols = keep(f.cols)
        if (vars.length !== (f.vars || []).length || rows.length !== (f.rows || []).length ||
            fcols.length !== (f.cols || []).length) {
          f.vars = vars; f.rows = rows; f.cols = fcols; changed = true
        }
      }
      return changed
    },

    // 从「代码图」回到按当前 spec 渲染的图。
    // 代码图状态下 spec 改动不会自动重渲染（见 App.vue 的守卫），
    // 因此需要一个显式出口；画布顶栏与各设置面板都调这里。
    // 返回 true 表示已切换，false 表示画布上没有可渲染的内容。
    backToSpec() {
      if (!this.hasContent) return false
      // 显式切回 spec 意图并作废在飞的代码渲染；queued 渲染会按最新意图重跑
      this.renderToken++
      this.renderQueued = false
      this.renderMode = 'spec'
      this.codeSource = ''
      this.codePinId = ''
      if (this.last) this.last = { ...this.last, renderedFromCode: false }
      this.renderNow()
      return true
    },

    // ---- 渲染 ----
    // ---- 原始代码模式（所有外部写 last 的路径统一走这里）----
    // 打开图库「代码图」：先显示存档缩略图（立刻有反馈），渲染意图设为该代码 + 该图库条目
    // 的数据快照（codePinId 交给 /api/rawrender 的 pinId，避免用当前所选数据画错）。
    loadCodePin(pin) {
      const code = String((pin && pin.code) || '')
      this.renderToken++
      this.renderQueued = false
      this.renderMode = 'code'
      this.codeSource = code
      this.codePinId = String((pin && pin.id) || '')
      this.sourcePinId = ''
      this.sourcePinLabel = ''
      this.last = {
        ok: true, pngUrl: (pin && pin.pngUrl) || null, png: null, code,
        warnings: [], messages: [], error: null, elapsed: 0, renderedFromCode: true
      }
      return code.length > 0
    },
    // 打开代码图时恢复它保存的数据上下文（source + prep 元数据）。
    // 必须在 loadCodePin 之后调用：此时 renderMode='code'，spec 的变动不会触发 spec 渲染。
    applyCodePinData(data) {
      if (!data || !data.source) return false
      const src = data.source
      if (!src.type || src.type === 'none') return false
      const changedSource = !sameSource(this.spec.data.source, src)
      if (changedSource) this.setSource(src)      // 已记录历史 + 已清旧 prep
      const prep = data.prep
      if (!prep || typeof prep !== 'object') return changedSource
      const sd = this.spec.data
      const keys = ['filter', 'mutate', 'sample', 'seed', 'filterDisabled', 'sampleDisabled',
        'types', 'text', 'outliers', 'fillna', 'dropnaCols', 'dropnaHow', 'dropnaDisabled',
        'dedupCols', 'dedupEnabled']
      const has = (k) => Object.prototype.hasOwnProperty.call(prep, k)
      // 先判断是否有变化：source 没变时，记录「修改前」的完整快照（pushHistory 必须在写之前）
      const changed = keys.some(k => has(k) && JSON.stringify(sd[k]) !== JSON.stringify(prep[k]))
      if (changed && !changedSource) this.pushHistory()
      for (const k of keys) {
        if (has(k)) sd[k] = JSON.parse(JSON.stringify(prep[k]))
      }
      return changedSource || changed
    },
    // 运行原始代码：立即把渲染意图设为「代码 +（可选）图库数据快照」，作废旧的在飞响应，
    // 再调用 rawRender。成功写 last；失败恢复原渲染意图（last 里仍是上一张成功图）。
    async runCode(code, { pinId } = {}) {
      const src = String(code == null ? '' : code)
      const prev = { mode: this.renderMode, codeSource: this.codeSource, codePinId: this.codePinId }
      const pin = (pinId !== undefined && pinId !== null)
        ? String(pinId)
        : (this.renderMode === 'code' ? this.codePinId : '')
      this.renderMode = 'code'
      this.codeSource = src
      this.codePinId = pin
      const token = ++this.renderToken
      this.renderQueued = false
      try {
        const res = await rawRender(src, this.spec, this.renderOpts, pin)
        if (token !== this.renderToken) return res
        if (res && res.ok) {
          this.last = {
            ok: true, pngUrl: res.pngUrl || null, png: res.png || null, code: src,
            warnings: res.warnings || [], messages: res.messages || [], error: null,
            elapsed: res.elapsedMs || 0, renderedFromCode: true
          }
        } else {
          this.renderMode = prev.mode
          this.codeSource = prev.codeSource
          this.codePinId = prev.codePinId
          this.last = {
            ...this.last, ok: false, error: (res && res.error) || '渲染失败',
            warnings: (res && res.warnings) || []
          }
        }
        return res
      } catch (e) {
        if (token === this.renderToken) {
          this.renderMode = prev.mode
          this.codeSource = prev.codeSource
          this.codePinId = prev.codePinId
          this.last = { ...this.last, ok: false, error: e.message }
        }
        throw e
      }
    },

    // 串行化：同一时刻只发一个渲染请求（后端 httpuv 单线程，排队只会让所有请求一起变慢）；
    // 渲染期间的新请求合并成「结束后再来一次」。
    //
    // 关键：渲染分支只看显式意图 renderMode / codeSource，不看 last 里的旧标志。
    // 代码模式下按 codeSource 重渲染（尺寸变化、手动「渲染」都保持代码图），
    // 并且把 codePinId 传给后端按图库数据快照出图。
    // 这同时解决两个问题：
    //   1) 自适应/改画幅时，代码图能跟着重渲染，而不是被 spec 覆盖
    //   2) 项目里有自己图层映射时，拖窗口不会把代码图顶掉
    async renderNow() {
      if (this.rendering) { this.renderQueued = true; return }
      const token = ++this.renderToken
      this.rendering = true
      this.renderQueued = false
      // 在请求开始时读取意图快照；排队后重新调用会重新读取最新意图
      const asCode = this.renderMode === 'code' && !!this.codeSource
      const code = this.codeSource
      const pinId = this.codePinId
      try {
        const res = asCode
          ? await rawRender(code, this.spec, this.renderOpts, pinId)
          : await renderPlot(this.spec, this.renderOpts)
        if (token !== this.renderToken) return
        if (res.ok) {
          // 代码模式：代码来自 codeSource；spec 模式：用后端回传的生成代码
          this.last = asCode
            ? {
                ok: true, pngUrl: res.pngUrl || null, png: res.png || null, code,
                warnings: res.warnings || [], messages: res.messages || [],
                error: null, elapsed: res.elapsedMs || 0, renderedFromCode: true
              }
            : {
                ok: true, pngUrl: res.pngUrl || null, png: res.png || null,
                code: res.code || '', warnings: res.warnings || [],
                messages: res.messages || [], error: null,
                elapsed: res.elapsedMs || 0, renderedFromCode: false
              }
        } else {
          this.last = { ...this.last, ok: false, error: res.error, warnings: res.warnings || [] }
          if (!asCode && res.code) this.last.code = res.code
        }
      } catch (e) {
        if (token !== this.renderToken) return
        this.last = { ...this.last, ok: false, error: e.message }
      } finally {
        this.rendering = false
        if (this.renderQueued) {
          this.renderQueued = false
          this.renderNow()
        }
      }
    }
  }
})

// 惰性获取（避免循环依赖顶层引用）
import { useMetaStore } from './meta'
function useMetaStoreSafe() { return useMetaStore() }
