// 统计抽屉各页签共用的格式化与小工具（轻拆时从 StatsPanel 抽出）
import { ElMessage } from 'element-plus'

// 数值格式化：整数原样，小数最多 4 位并去掉尾零；无穷大统一显示 Inf/-Inf
// （Fisher 2×2 零格的条件最大似然优势比在 R 里是 Inf，不能被空白/NaN 吞掉）
export function num(v) {
  if (v === null || v === undefined) return ''
  if (typeof v === 'string') {
    const s = v.trim()
    if (/^(?:inf(?:inity)?|∞)$/i.test(s)) return 'Inf'
    if (/^-(?:inf(?:inity)?|∞)$/i.test(s)) return '-Inf'
  }
  const n = Number(v)
  if (Number.isNaN(n)) return ''
  if (n === Infinity) return 'Inf'
  if (n === -Infinity) return '-Inf'
  return Number.isInteger(n) ? String(n) : n.toFixed(4).replace(/0+$/, '').replace(/\.$/, '')
}

// 统计检验主效应量显示：优先后端给出的 estimateText（如 Fisher 无穷优势比 "Inf"/"∞"），
// 旧/精简响应回退 extra.infiniteOddsRatio → Inf，其余用 num(estimate)。
export function formatEstimate(result) {
  if (!result) return ''
  const txt = result.estimateText
  if (txt !== null && txt !== undefined && String(txt).trim() !== '') return String(txt).trim()
  if (result.extra && result.extra.infiniteOddsRatio) return 'Inf'
  return num(result.estimate)
}

export function pval(p) {
  if (p === null || p === undefined || Number.isNaN(p)) return ''
  const n = Number(p)
  if (n < 0.0001) return '< 0.0001'
  return n.toFixed(4)
}

export function stars(p) {
  if (p === null || p === undefined || Number.isNaN(p)) return ''
  const n = Number(p)
  if (n < 0.001) return '***'
  if (n < 0.01) return '**'
  if (n < 0.05) return '*'
  return 'n.s.'
}

export function copyText(text, okMsg) {
  if (!text) return
  navigator.clipboard.writeText(text)
    .then(() => ElMessage.success(okMsg))
    .catch(() => ElMessage.warning('复制失败，请手动选择'))
}
