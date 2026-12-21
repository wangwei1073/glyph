// Table 1 页签默认变量选择：自动全选时排除日期/时间列（后端 Table 1 不接受 Date/POSIXt 作为汇总变量）；
// 用户仍可显式在「汇总变量」下拉里选择它们并由后端给出校验提示。
// 纯函数（无 Vue/store 依赖），可在 Node 测试里直接验证。
const TEMPORAL_TYPES = new Set([
  'date', 'datetime', 'posixct', 'posixt', 'dttm'
])

export function isTemporalColumnType(type) {
  return TEMPORAL_TYPES.has(String(type || '').trim().toLowerCase())
}

export function table1DefaultVars({ all = [], by = '', columns = [] } = {}) {
  const temporal = new Set()
  for (const c of columns || []) {
    if (c && c.name && isTemporalColumnType(c.type)) temporal.add(String(c.name))
  }
  return (all || []).filter(v => v !== by && !temporal.has(String(v)))
}
