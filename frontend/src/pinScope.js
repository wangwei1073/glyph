// 判断「导出完整脚本」是否能绑定当前代码图的图库数据快照 pinId：
// 仅当最后渲染结果确实是代码图、存在该 pin 作用域，且编辑器文本仍与这份已渲染代码完全一致时。
// 未点「载入编辑器」的空编辑器/编辑后尚未重新运行的文本都不能错误绑定旧 pin。
export function scriptExportPinId(last, codePinId, editorCode) {
  if (!last || !last.renderedFromCode) return ''
  if (!codePinId) return ''
  return String(editorCode == null ? '' : editorCode) === String(last.code || '') ? String(codePinId) : ''
}
