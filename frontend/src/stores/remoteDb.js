// 远程数据库会话 store：关闭弹层后连接与表/预览状态保留
import { defineStore } from 'pinia'
import { ElMessage } from 'element-plus'
import {
  getDbDrivers, dbTest, dbConnect, dbTables, dbPreview, dbImport, dbDisconnect,
  installExtension, getInstallStatus
} from '../api'

// 预览只有在仍对应「当前连接 + 当前选择（表或 SQL）」时才有效。
// 用内部 _preview 存结果，preview getter 负责失效，编辑 SQL 后立即不可见/不可导入。
function resolvedPreview(state) {
  const p = state._preview
  const k = state._previewFor
  if (!p || !k || k.connId !== state.connId) return null
  if (k.kind === 'sql') {
    if (!state.sqlMode || state.sql !== k.sql) return null
    return p
  }
  if (state.sqlMode) return null
  const sel = state.tableSel
  if (!sel || sel.name !== k.table || (sel.schema || '') !== k.schema) return null
  return p
}

export const useRemoteDbStore = defineStore('remoteDb', {
  state: () => ({
    drivers: [],
    driver: 'postgres',
    form: {
      host: '127.0.0.1', port: 5432, dbname: '', user: '', password: '',
      sslmode: 'prefer', dsn: '', driverName: ''
    },
    connId: '',
    connInfo: null,
    tables: [],
    tableSel: null,
    _preview: null,
    _previewFor: null,
    _previewSeq: 0,
    sqlMode: false,
    sql: '',
    label: '',
    search: '',
    error: '',
    testMsg: '',
    testing: false,
    connecting: false,
    loading: false,
    importing: false,
    installing: ''
  }),
  getters: {
    preview(state) { return resolvedPreview(state) },
    driverDef(state) { return state.drivers.find(d => d.id === state.driver) },
    installed(state) { return !!state.drivers.find(d => d.id === state.driver)?.installed },
    schemas(state) {
      const map = {}
      for (const t of state.tables) {
        const k = t.schema || ''
        if (!map[k]) map[k] = []
        map[k].push(t)
      }
      return Object.entries(map).map(([name, tables]) => ({ name, tables }))
    },
    filteredSchemas(state) {
      const q = state.search.trim().toLowerCase()
      if (!q) return this.schemas
      return this.schemas
        .map(s => ({ ...s, tables: s.tables.filter(t => t.name.toLowerCase().includes(q)) }))
        .filter(s => s.tables.length)
    },
    importCount(state) {
      if (!state.sqlMode && state.tableSel?.rows != null) return Number(state.tableSel.rows)
      return resolvedPreview(state)?.previewRows ?? null
    }
  },
  actions: {
    async loadDrivers() {
      try {
        const res = await getDbDrivers()
        this.drivers = res.drivers || []
        const pg = this.drivers.find(d => d.id === 'postgres' && d.installed)
        if (pg && !this.connId) this.driver = 'postgres'
      } catch { /* 忽略 */ }
    },
    setDriver(id) {
      if (this.connId) this.disconnect()
      this.driver = id
      this.form.port = this.drivers.find(d => d.id === id)?.port || this.form.port
      this.error = ''
      this.testMsg = ''
    },
    async test() {
      this.testing = true
      this.error = ''
      this.testMsg = ''
      try {
        const res = await dbTest({ driver: this.driver, ...this.form })
        if (!res.ok) throw new Error(res.error || '连接失败')
        this.testMsg = `连接成功 · ${res.result.version || ''} · ${res.result.elapsedMs}ms`
      } catch (e) {
        this.error = e.message
      } finally {
        this.testing = false
      }
    },
    async connect() {
      this.connecting = true
      this.error = ''
      try {
        const res = await dbConnect({ driver: this.driver, ...this.form })
        if (!res.ok) throw new Error(res.error || '连接失败')
        this._previewSeq++
        this._preview = null
        this._previewFor = null
        this.connId = res.connection.connId
        this.connInfo = res.connection
        this.testMsg = `已连接 · ${res.connection.version || ''}`
        await this.loadTables()
      } catch (e) {
        this.error = e.message
      } finally {
        this.connecting = false
      }
    },
    async loadTables() {
      if (!this.connId) return
      const connId = this.connId
      this.loading = true
      try {
        const res = await dbTables(connId)
        if (this.connId !== connId) return
        if (!res.ok) throw new Error(res.error || '读取表失败')
        this.tables = res.tables || []
        this._preview = null
        this._previewFor = null
        const first = this.tables[0]
        if (first) {
          this.tableSel = first
          this.label = first.name
          await this.previewTable()
        } else {
          this._previewSeq++
          this.tableSel = null
          this.label = ''
        }
      } catch (e) {
        if (this.connId === connId) this.error = e.message
      } finally {
        if (this.connId === connId) this.loading = false
      }
    },
    async previewTable() {
      if (!this.connId || !this.tableSel) return
      const connId = this.connId
      const schema = this.tableSel.schema || ''
      const table = this.tableSel.name
      const token = ++this._previewSeq
      this.loading = true
      this.error = ''
      this._preview = null
      this._previewFor = null
      try {
        const res = await dbPreview({
          conn: connId,
          schema,
          table,
          limit: 100
        })
        if (token !== this._previewSeq) return
        if (this.connId !== connId || this.sqlMode) return
        if (!this.tableSel || this.tableSel.name !== table || (this.tableSel.schema || '') !== schema) return
        if (!res.ok) throw new Error(res.error || '预览失败')
        this._preview = res.preview
        this._previewFor = { kind: 'table', connId, schema, table }
      } catch (e) {
        if (token !== this._previewSeq) return
        this.error = e.message
        this._preview = null
        this._previewFor = null
      } finally {
        if (token === this._previewSeq) this.loading = false
      }
    },
    async selectTable(t) {
      this.tableSel = t
      this.label = t.name
      this.sqlMode = false
      this.sql = ''
      this._preview = null
      this._previewFor = null
      return this.previewTable()
    },
    enterSql() {
      // 先取预览里保存的 SQL 再清 preview（原顺序永远读到空串）
      this.sql = this.preview?.sql || ''
      this.sqlMode = true
      this._previewSeq++
      this.loading = false
      this._preview = null
      this._previewFor = null
      this.error = ''
    },
    async runSql() {
      if (!this.connId || !this.sql.trim()) return
      const connId = this.connId
      const sql = this.sql
      const token = ++this._previewSeq
      this.loading = true
      this.error = ''
      this._preview = null
      this._previewFor = null
      try {
        const res = await dbPreview({ conn: connId, sql, limit: 100 })
        if (token !== this._previewSeq) return
        if (this.connId !== connId || !this.sqlMode || this.sql !== sql) return
        if (!res.ok) throw new Error(res.error || '查询失败')
        this._preview = res.preview
        this._previewFor = { kind: 'sql', connId, sql }
      } catch (e) {
        if (token !== this._previewSeq) return
        this.error = e.message
        this._preview = null
        this._previewFor = null
      } finally {
        if (token === this._previewSeq) this.loading = false
      }
    },
    async importData() {
      const valid = resolvedPreview(this.$state)
      const target = this._previewFor
      if (!this.connId || !valid || !target) return null
      // 导入参数取自与当前预览匹配的描述，避免响应返回后选择已变时导错表
      const isSql = target.kind === 'sql'
      const payload = {
        conn: target.connId,
        schema: isSql ? '' : target.schema,
        table: isSql ? '' : target.table,
        sql: isSql ? target.sql : '',
        label: this.label || (isSql ? '查询结果' : (target.table || '数据库表'))
      }
      this.importing = true
      try {
        const res = await dbImport(payload)
        if (!res.ok) throw new Error(res.error || '导入失败')
        return res.source
      } catch (e) {
        this.error = e.message
        return null
      } finally {
        this.importing = false
      }
    },
    async disconnect() {
      this._previewSeq++
      const connId = this.connId
      try { await dbDisconnect(connId) } catch { /* 忽略 */ }
      this._preview = null
      this._previewFor = null
      this.loading = false
      this.connId = ''
      this.connInfo = null
      this.tables = []
      this.tableSel = null
      this.sqlMode = false
      this.sql = ''
      this.error = ''
      this.testMsg = ''
    },
    async installDriver() {
      const pkg = this.driverDef?.pkg
      if (!pkg || this.installing) return
      this.installing = pkg
      try {
        await installExtension(pkg)
        const poll = async () => {
          const st = await getInstallStatus()
          if (st.job?.status === 'running') return setTimeout(poll, 1200)
          this.installing = ''
          if (st.job?.status === 'done') {
            ElMessage.success(`${pkg} 安装完成`)
            await this.loadDrivers()
          } else {
            ElMessage.error('安装失败：' + (st.job?.log || '未知错误'))
          }
        }
        poll()
      } catch (e) {
        this.installing = ''
        ElMessage.error('安装失败：' + e.message)
      }
    }
  }
})
