// 统计计算（描述/检验/回归/基线表）的请求门卫：序号 epoch + 输入指纹。
// 用法：
//   const gate = createRequestGate(() => JSON.stringify([source, prep, 选项...]))
//   实际计算开始：const ticket = gate.begin()
//   输入变化（watch）：gate.cancel(); running.value = false; result.value = null
//   响应回来：成功/失败只在该票据仍是最新且指纹一致（gate.isCurrent(ticket)）时写 result/tabError；
//             loading 只在它仍是最新序号（gate.isLatest(ticket)）时收起。
// 纯 JS（不依赖 Vue/DOM），可直接在 Node 测试里验证过期响应行为。
export function createRequestGate(getKey = () => '') {
  let seq = 0
  const keyNow = () => {
    try { return String(getKey()) } catch { return '' }
  }
  return {
    // 领取一张新票据：序号自增并冻结此刻的输入指纹
    begin() {
      return { seq: ++seq, key: keyNow() }
    },
    // 序号仍是最新（用于收 loading：被新请求取代时不碰新请求的 loading）
    isLatest(ticket) {
      return !!ticket && ticket.seq === seq
    },
    // 序号最新且输入指纹未变（用于写 result/tabError：过期响应一律丢弃）
    isCurrent(ticket) {
      return !!ticket && ticket.seq === seq && ticket.key === keyNow()
    },
    // 输入变化时作废所有在飞请求
    cancel() {
      seq++
      return seq
    }
  }
}
