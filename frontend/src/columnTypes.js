// 数据列类型 → 类型徽标的配色类（样式见 styles.css 的 .gg-tp.*）。
//
// 后端有两套类型词表，必须都认：
//   - /api/columns、/api/data/preview → 长名 numeric / character / factor / logical / date / datetime
//   - 导入向导的文件预览（import.R）    → 缩写 num / chr / fct / lgl / date / dttm
const CLASS_OF = {
  numeric: 'num', character: 'chr', factor: 'fct', logical: 'lgl', date: 'date', datetime: 'date',
  num: 'num', chr: 'chr', fct: 'fct', lgl: 'lgl', dttm: 'date'
}

// 长名 -> 列名旁灰字用的简称（datetime 用 dttm，避免与 date 混）
export const TYPE_ABBR = {
  numeric: 'num',
  character: 'chr',
  factor: 'fct',
  logical: 'lgl',
  date: 'date',
  datetime: 'dttm'
}

// datetime 与 date 同色；未知类型按字符型显示
export function typeClass(type) {
  return CLASS_OF[String(type || '')] || 'chr'
}
