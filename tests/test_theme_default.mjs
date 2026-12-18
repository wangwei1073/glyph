// 主题默认值回归测试：确保「新建 / 清空 / 载入旧项目」都不会丢失默认 Prism 主题
// 运行: node tests/test_theme_default.mjs
//
// 行为用例直接 import 前端真实的 stores/spec.js 中的纯函数
// （buildDefaultTheme / mergeThemeDefaults），不再在测试里复刻一份合并逻辑。
// spec.js 内部使用 Vite 的无扩展名相对导入；Node 直接加载时用 resolve hook
// 为相对说明符补上 .js（只对无扩展名的相对路径生效）。
import { register } from 'node:module'
import { readFileSync } from 'node:fs'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { dirname, join } from 'node:path'

const __dirname = dirname(fileURLToPath(import.meta.url))
const specPath = join(__dirname, '..', 'frontend', 'src', 'stores', 'spec.js')
const src = readFileSync(specPath, 'utf8')

register('data:text/javascript,' + encodeURIComponent(`
export async function resolve(specifier, context, nextResolve) {
  try {
    return await nextResolve(specifier, context)
  } catch (e) {
    if (specifier.startsWith('.') && !/\\.[a-z0-9]+$/i.test(specifier)) {
      return nextResolve(specifier + '.js', context)
    }
    throw e
  }
}
`), import.meta.url)

let product
try {
  product = await import(pathToFileURL(specPath).href)
} catch (e) {
  console.error('[FAIL] 无法导入真实前端模块 stores/spec.js:', e && e.message)
  process.exit(1)
}

let pass = 0
let fail = 0
function chk(label, cond) {
  if (cond) { console.log(`[OK] ${label}`); pass++ }
  else { console.log(`[FAIL] ${label}`); fail++ }
}

const { buildDefaultTheme, mergeThemeDefaults } = product
chk('产品模块导出 buildDefaultTheme', typeof buildDefaultTheme === 'function')
chk('产品模块导出 mergeThemeDefaults', typeof mergeThemeDefaults === 'function')
chk('产品模块导出 useSpecStore', typeof product.useSpecStore === 'function')
if (typeof buildDefaultTheme !== 'function' || typeof mergeThemeDefaults !== 'function') {
  console.log(`\n===== 主题默认值: ${pass} 通过 / ${fail + 2} 失败 =====`)
  process.exit(1)
}

// ---------- 接线检查：默认 spec / 载入项目必须调用这两个真实函数 ----------
chk('defaultSpec 使用 buildDefaultTheme(ud)', /theme:\s*buildDefaultTheme\(ud\)/.test(src))
chk('ensureDefaultTheme 检查 meta.loaded', /if\s*\(!meta\.loaded/.test(src))
chk('ensureDefaultTheme 保留 prism 判断', /themeByName\['prism'\]/.test(src))
chk('loadProject 调用 mergeThemeDefaults(base.theme, otheme)',
  /mergeThemeDefaults\(base\.theme,\s*otheme\)/.test(src))

// ---------- 行为测试：调用产品导出函数（不再本地重写逻辑） ----------
const DEFAULT_THEME = { base: 'prism', args: { palette: 'black_and_white', base_size: 12 }, elements: {} }

// 1) 全新项目（无用户默认）→ 应为 prism
const t1 = buildDefaultTheme(undefined)
chk('全新项目：得到 prism', t1.base === 'prism')
chk('全新项目：带 palette / base_size', t1.args.palette === 'black_and_white' && t1.args.base_size === 12)
chk('全新项目：elements 为空对象', t1.elements && Object.keys(t1.elements).length === 0)

// 2) 用户存过「我的默认」→ 使用其主题并合并缺省参数
const tUser = buildDefaultTheme({
  theme: { base: 'minimal', args: { base_size: 10 }, elements: { 'panel.grid': { blank: true } } }
})
chk('用户默认主题：保留 base', tUser.base === 'minimal')
chk('用户默认主题：缺省 palette 仍补齐', tUser.args.palette === 'black_and_white')
chk('用户默认主题：用户 base_size 覆盖默认', tUser.args.base_size === 10)
chk('用户默认主题：保留自定义元素', !!(tUser.elements && tUser.elements['panel.grid']))

const fresh = buildDefaultTheme(null)

// 3) 旧草稿带空主题 → 应回落默认（这是本次修复的 bug）
const t2 = mergeThemeDefaults(fresh, { base: '', args: {}, elements: {} })
chk('旧草稿空主题：回落 prism', t2.base === 'prism')
chk('旧草稿空主题：带默认参数', t2.args.base_size === 12 && t2.args.palette === 'black_and_white')
chk('旧草稿空主题：返回副本而非共享引用', t2 !== fresh && t2.args !== fresh.args)
chk('无 incoming 主题：回落默认', mergeThemeDefaults(fresh, undefined).base === 'prism')

// 4) 用户明确选了 minimal → 必须保留
const t3 = mergeThemeDefaults(fresh, { base: 'minimal', args: { base_size: 10 }, elements: {} })
chk('用户选 minimal：保留', t3.base === 'minimal')
chk('用户选 minimal：保留参数', t3.args.base_size === 10)

// 5) 用户没选基础主题但改了元素 → 必须保留元素、且不应强塞 prism 覆盖
const t4 = mergeThemeDefaults(fresh, { base: '', args: {}, elements: { 'panel.grid': { blank: true } } })
chk('仅改元素：保留元素', !!(t4.elements && t4.elements['panel.grid']))

// 6) 用户显式清空主题（base:''）但同时改过 args → 保留用户意图
const t5 = mergeThemeDefaults(fresh, { base: '', args: { base_size: 14 }, elements: {} })
chk('仅改参数：保留参数', t5.args.base_size === 14)

console.log(`\n===== 主题默认值: ${pass} 通过 / ${fail} 失败 =====`)
process.exit(fail > 0 ? 1 : 0)
