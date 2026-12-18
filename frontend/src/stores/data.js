// Glyph - 数据源 store
import { defineStore } from 'pinia'
import { getSources, getColumns, uploadData, pasteData, deleteData, previewData } from '../api'
import { useSpecStore } from './spec'

// ---- prep 构造唯一入口 ----
// spec.spec.data → 后端 data_prepare 的参数。列面板/预览/统计/导出统一从这里取，
// 新增加工字段只改这里（此前 7 处手抄曾漏掉 text 字段，导致文本变换后统计/预览不同步）
export function buildPrep(sd = {}) {
  return {
    filter: sd.filter || '', mutate: sd.mutate || [],
    sample: sd.sample, seed: sd.seed,
    filterDisabled: !!sd.filterDisabled, sampleDisabled: !!sd.sampleDisabled,
    types: sd.types || [], text: sd.text || [], outliers: sd.outliers || [],
    fillna: sd.fillna || [], dropnaCols: sd.dropnaCols || [],
    dropnaHow: sd.dropnaHow || 'any', dropnaDisabled: !!sd.dropnaDisabled,
    dedupCols: sd.dedupCols || [], dedupEnabled: !!sd.dedupEnabled
  }
}

// 后端 sources 条目 → spec.data.source（user 用 id，dataset 用 name）
function toSpecSource(source) {
  if (!source) return { type: 'none' }
  if (source.type === 'user') return { type: 'user', id: source.name }
  if (source.type === 'dataset') return { type: 'dataset', name: source.name }
  return { type: 'none' }
}

export const useDataStore = defineStore('data', {
  state: () => ({
    sources: [],
    srcKey: 'none',          // 'dataset:mpg' | 'user:u1' | 'none'
    columns: [],             // [{name,type,nUnique,preview...}]
    preview: { rows: [], nrow: 0, ncol: 0 },
    _refreshSeq: 0,          // refresh 请求序号：慢请求晚归时丢弃过期结果
    _previewSeq: 0           // refreshPreview 请求序号：同上
  }),
  getters: {
    current(state) {
      return state.sources.find(s => `${s.type}:${s.name}` === state.srcKey) || null
    },
    colNames(state) { return state.columns.map(c => c.name) },
    srcSpec() {
      const c = this.current
      if (!c || c.type === 'none') return { type: 'none' }
      if (c.type === 'dataset') return { type: 'dataset', name: c.name }
      return { type: 'user', id: c.name }
    },
    columnOptions(state) {
      return state.columns.map(c => ({
        value: c.name,
        label: c.name,
        type: c.type,
        nUnique: c.nUnique
      }))
    }
  },
  actions: {
    async load() {
      const { sources } = await getSources()
      this.sources = sources
      // 先判断当前选中的源是否还在；不在就立刻清掉 srcKey / 列 / 预览
      // （必须在 setSource 之前清，否则 guessAes 会拿旧列去猜新映射）
      const hadCurrent = !!this.current
      if (!hadCurrent) {
        this.srcKey = 'none'
        this.columns = []
        this.preview = { rows: [], nrow: 0, ncol: 0 }
        this._refreshSeq++
        this._previewSeq++
      }
      // 当前选中的用户数据集可能已被删除（本页删除或其他标签页）：
      // 同步清掉 spec 里对它的引用（记录历史 + 清旧 prep），不能只改 srcKey。
      try {
        const sp = useSpecStore()
        const src = sp.spec.data && sp.spec.data.source
        if (src && src.type === 'user' &&
            !sources.some(s => s.type === 'user' && String(s.name) === String(src.id))) {
          sp.setSource({ type: 'none' })
        }
      } catch { /* 循环依赖兜底 */ }
      if (hadCurrent) await this.refresh()
    },
    async select(key) {
      this.srcKey = key
      await this.refresh()
    },
    async refresh() {
      const c = this.current
      if (!c || c.type === 'none') {
        this.columns = []
        this.preview = { rows: [], nrow: 0, ncol: 0 }
        return
      }
      // 请求序号：没有 abort 机制，慢请求（如非法加工表达式）晚归时会覆盖新数据源的列
      // —— 用序号丢弃过期结果（含错误回退路径发出的第二次请求）
      const token = ++this._refreshSeq
      // 只有真正拿到列（prep 成功，或失败后回退到原始列成功）才允许 pruneMappings；
      // prep 暂时出错时的原始列回退不能删掉「新增列」等派生列映射（P2-19）。
      // canPrune 只在 prep 成功时置 true；出错回退到原始列的结果不能 prune（P2-19）
      let canPrune = false
      try {
        const sd = useSpecStore().spec.data
        const prep = buildPrep(sd)
        const { columns } = await getColumns(this.srcSpec, prep)
        if (token !== this._refreshSeq) return
        // 换源继承：先记下旧列名（赋值前），改绑仍存在的映射（大小写不敏感唯一匹配），
        // 再由 pruneMappings 清掉新数据里没有的
        const oldCols = this.colNames.slice()
        this.columns = columns
        canPrune = true
        if (oldCols.length) {
          try { useSpecStore().remapMappings(oldCols, this.colNames) } catch { /* 循环依赖兜底 */ }
        }
      } catch {
        // 加工表达式暂时不合法时回退到原始列，避免列面板突然清空
        try {
          const { columns } = await getColumns(this.srcSpec)
          if (token !== this._refreshSeq) return
          const oldCols2 = this.colNames.slice()
          this.columns = columns
          if (oldCols2.length) {
            try { useSpecStore().remapMappings(oldCols2, this.colNames) } catch { /* 循环依赖兜底 */ }
          }
        } catch {
          if (token !== this._refreshSeq) return
          this.columns = []
        }
      }
      if (token !== this._refreshSeq) return
      await this.refreshPreview()
      if (token !== this._refreshSeq) return
      // 换了数据源后，清掉指向旧列的 aes 映射，避免渲染报「找不到对象」。
      // 仅当列是真实结果（不是 prep 出错时的原始列回退）才 prune。
      if (canPrune && this.columns.length) {
        try {
          const sp = useSpecStore()
          sp.pruneMappings(this.colNames)
          // 换源后（setSource 先于 select）空 aes 图层按新列补猜映射 + 同步默认配色
          sp.guessPending()
        } catch { /* 循环依赖兜底 */ }
      }
    },
    async refreshPreview() {
      if (!this.current || this.current.type === 'none') return
      const token = ++this._previewSeq
      try {
        // 数据加工参数以 spec.data 为准（单一事实来源）
        const sd = useSpecStore().spec.data
        const prep = buildPrep(sd)
        const res = await previewData(this.srcSpec, prep)
        if (token !== this._previewSeq) return
        this.preview = res
      } catch (e) {
        if (token !== this._previewSeq) return
        this.preview = { rows: [], nrow: 0, ncol: 0, error: e.message }
      }
    },
    // sheet：Excel 工作表（1 起始下标）；多 sheet 快速上传时由 DataPanel 弹窗选择后传入
    async upload(file, sheet) {
      const res = await uploadData(file, sheet)
      if (res && res.needSheet) return res
      const { source } = res
      await this.load()
      // 先切换 spec 的数据源（记录历史 + 清掉旧数据源绑定的 prep），再按新源刷新列
      try { useSpecStore().setSource(toSpecSource(source)) } catch { /* 循环依赖兜底 */ }
      await this.select(`${source.type}:${source.name}`)
      return res
    },
    async paste(text) {
      const { source } = await pasteData(text)
      await this.load()
      try { useSpecStore().setSource(toSpecSource(source)) } catch { /* 循环依赖兜底 */ }
      await this.select(`${source.type}:${source.name}`)
    },
    async remove(id) {
      const key = `user:${id}`
      const wasActive = this.srcKey === key
      await deleteData(id)
      // 删除的是当前数据源：spec 引用/列/预览一起回退。
      // 不能只靠调用方（DataPanel）处理；任何调用 data.remove 的地方都要一致。
      try {
        const sp = useSpecStore()
        const src = sp.spec.data && sp.spec.data.source
        if (src && src.type === 'user' && String(src.id) === String(id)) {
          sp.setSource({ type: 'none' })     // 记录历史（可撤销）+ 清旧 prep
        }
      } catch { /* 循环依赖兜底 */ }
      if (wasActive) {
        this.srcKey = 'none'
        this.columns = []
        this.preview = { rows: [], nrow: 0, ncol: 0 }
        this._refreshSeq++
        this._previewSeq++
      }
      await this.load()
    }
  }
})
