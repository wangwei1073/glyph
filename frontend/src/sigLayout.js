// 显著性标注默认 y 位置计算的纯函数（StatsMarkTab.resetY 使用；可脱离 Vue 在 Node 测试）
export function plannedYPositions(marks, start = 0, step = 1) {
  return (marks || []).map((m, i) => Number((start + step * i).toFixed(3)))
}

// 与 setSigMark 的比较口径一致（JSON 值相等视为没变）
export function yPositionsChanged(marks, nextY) {
  const list = marks || []
  const next = nextY || []
  return next.some((y, i) => JSON.stringify(list[i] && list[i].yPos) !== JSON.stringify(y))
}
