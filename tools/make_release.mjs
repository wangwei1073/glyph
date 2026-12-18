// Glyph 发布打包：git archive（干净源码树）+ dist 构建产物 → releases/glyph-<版本>.zip
//
// 用法（仓库根目录）:
//   node tools/make_release.mjs                  # 检查干净工作区 → npm run build → 打包
//   node tools/make_release.mjs --skip-build     # dist 已是最新时直接打包（仍校验未过期）
//   node tools/make_release.mjs --allow-dirty    # 显式跳过工作区干净检查（不推荐；见下）
//
// 说明：dist/ 已不入库，所以 R-only 用户拿到的是发布包而不是克隆。
// 步骤：0) 检查 git status --porcelain 为空（默认拒绝脏工作区）；1) frontend 构建出 dist
// 并校验 dist 存在且不早于前端源码；2) git archive HEAD 导出干净源码；
// 3) 拷入 dist；4) 校验包内不含用户数据/本机 token；5) 平台原生 zip 压缩到 releases/。
//
// --allow-dirty 只跳过工作区检查：归档源码仍来自 HEAD，dist 则来自当前（可能脏的）工作区；
// 未提交的源码改动不会进入包，因此仅用于明确知情的本地调试，不应发布该产物。

import { spawnSync } from 'node:child_process'
import {
  cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync,
  readFileSync, rmSync, statSync
} from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { dirname, join, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const SKIP_BUILD = process.argv.includes('--skip-build')
const ALLOW_DIRTY = process.argv.includes('--allow-dirty')

function run(cmd, args, opts = {}) {
  // 默认不走 shell：参数由 Node 精确转义（路径含空格也安全）；npm.cmd 这类批处理才需要 shell
  const r = spawnSync(cmd, args, { cwd: ROOT, stdio: 'inherit', ...opts })
  if (r.error) throw new Error(`${cmd} 启动失败：${r.error.message}`)
  if (r.status !== 0) throw new Error(`${cmd} ${args.join(' ')} 失败（exit ${r.status}）`)
}

function git(args) {
  const r = spawnSync('git', args, { cwd: ROOT, encoding: 'utf8' })
  if (r.error) throw new Error(`git ${args.join(' ')} 启动失败：${r.error.message}`)
  return r
}

// ---- 0) 工作区必须是干净的：git archive HEAD 不会包含未提交/未跟踪改动 ----
function assertCleanWorktree(label) {
  const r = git(['status', '--porcelain'])
  if (r.status !== 0) throw new Error(`git status 失败：${(r.stderr || '').trim() || `exit ${r.status}`}`)
  const changes = (r.stdout || '').split(/\r?\n/).filter(Boolean)
  if (!changes.length) return
  const preview = changes.slice(0, 20).map((s) => '  ' + s).join('\n')
    + (changes.length > 20 ? `\n  …共 ${changes.length} 项` : '')
  if (ALLOW_DIRTY) {
    console.warn(`[警告] 工作区不干净（${changes.length} 项，已指定 --allow-dirty，${label}）：\n${preview}\n` +
      '  注意：发布包源码来自 HEAD（未提交的源码改动不会入包），dist 来自当前工作区，可能与其不一致。')
    return
  }
  throw new Error(`工作区不干净（${changes.length} 项未提交改动），拒绝打包（${label}）：\n${preview}\n` +
    '  请先提交或清理工作区；如只是本地调试且明确知情，可显式加 --allow-dirty。')
}

// ---- dist 完整性与新鲜度 ----
function newestFrontendSourceMtime() {
  let newest = 0
  const visit = (p) => {
    if (!existsSync(p)) return
    const st = statSync(p)
    if (st.isDirectory()) {
      for (const name of readdirSync(p)) visit(join(p, name))
    } else if (st.isFile() && st.mtimeMs > newest) {
      newest = st.mtimeMs
    }
  }
  for (const rel of [
    'frontend/src', 'frontend/public', 'frontend/index.html', 'frontend/package.json',
    'frontend/vite.config.js', 'frontend/vite.config.mjs', 'frontend/vite.config.ts', 'frontend/vite.config.mts'
  ]) visit(join(ROOT, rel))
  return newest
}

function assertDistReady(distDir) {
  const index = join(distDir, 'index.html')
  if (!existsSync(index)) {
    throw new Error('dist/index.html 不存在 —— 先构建（node tools/make_release.mjs，不带 --skip-build）')
  }
  const st = statSync(index)
  if (!st.isFile() || st.size === 0) throw new Error('dist/index.html 为空或不是普通文件')
  const srcMtime = newestFrontendSourceMtime()
  if (srcMtime > st.mtimeMs) {
    throw new Error('dist 可能已过期：前端源码的修改时间晚于 dist/index.html —— 请去掉 --skip-build 重新构建')
  }
  const html = readFileSync(index, 'utf8')
  if (!html.trim()) throw new Error('dist/index.html 为空')
  const missing = []
  let refs = 0
  for (const m of html.matchAll(/(?:src|href)="\/?(assets\/[^"]+)"/g)) {
    refs += 1
    if (!existsSync(join(distDir, m[1]))) missing.push(m[1])
  }
  if (missing.length) throw new Error(`dist/index.html 引用的资源不存在：${missing.join(', ')}`)
  console.log(`== dist 校验通过（index.html ${st.size} 字节，引用的 ${refs} 个 assets 均存在）==`)
}

function listFiles(dir, out = []) {
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, ent.name)
    if (ent.isDirectory()) listFiles(p, out)
    else if (ent.isFile()) out.push(p)
  }
  return out
}

function persistedPluginToken() {
  try {
    const cfg = JSON.parse(readFileSync(join(homedir(), '.dsh', 'glyph-plugin.json'), 'utf8'))
    return typeof cfg.token === 'string' && cfg.token.length >= 16 ? cfg.token : ''
  } catch { return '' }
}

// ---- 4) 发布内容不得包含运行期用户数据或本机 token ----
const PRIVATE_PATHS = [
  [/(^|\/)plugin\/lib\/client\.js$/, '含运行时 token 的生成物 client.js'],
  [/(^|\/)(pins\.json|edits\.json|extensions\.json|glyph\.json)$/, '运行期用户/工作区数据'],
  [/(^|\/)(pins|userdata|releases|\.dsh)\//, '运行期用户目录'],
  [/(^|\/)(glyph-plugin\.json|glyph-client\.log|glyph-workspace\.txt)$/, '含 token/工作区信息的本机配置或日志'],
  [/(^|\/)node_modules\//, '依赖目录'],
  [/\.rds$/i, 'RDS 用户数据或缓存']
]

function assertNoPrivateData(dir) {
  const problems = []
  const token = persistedPluginToken()
  const tokenBuf = token ? Buffer.from(token, 'utf8') : null
  for (const f of listFiles(dir)) {
    const rel = relative(dir, f).split(sep).join('/')
    for (const [re, why] of PRIVATE_PATHS) {
      if (re.test(rel)) problems.push(`${rel}（${why}）`)
    }
    if (tokenBuf) {
      try {
        if (statSync(f).size <= 20 * 1024 * 1024 && readFileSync(f).includes(tokenBuf)) {
          problems.push(`${rel}（包含本机已持久化的插件 token）`)
        }
      } catch { /* 读不了的文件由必需文件检查兜底 */ }
    }
  }
  for (const required of ['run.R', 'dist/index.html', 'R/api.R', 'plugin/lib/index.js']) {
    if (!existsSync(join(dir, required))) problems.push(`缺少发布必需文件：${required}`)
  }
  if (problems.length) {
    throw new Error('发布内容校验失败（疑似包含用户数据/token 或缺少必需文件）：\n' +
      problems.slice(0, 20).map((s) => '  ' + s).join('\n'))
  }
  console.log('== 发布内容校验通过：无用户数据/本机 token/依赖目录 ==')
}

// ---- 版本号：git describe（无 tag 时退回短 SHA）----
function version() {
  const r = git(['describe', '--tags', '--always', '--dirty'])
  return (r.stdout || 'dev').trim() || 'dev'
}

// ======================= 主流程 =======================
assertCleanWorktree('构建前')

// ---- 1) 构建前端 ----
if (!SKIP_BUILD) {
  console.log('== 构建前端（frontend → ../dist）==')
  // npm 在 Windows 上是 .cmd 批处理，必须经 shell 启动
  run(process.platform === 'win32' ? 'npm.cmd' : 'npm', ['run', 'build'],
      { cwd: join(ROOT, 'frontend'), shell: process.platform === 'win32' })
  // 构建不应产生/修改被跟踪的文件；若产生则说明构建过程污染了源码树
  if (!ALLOW_DIRTY) assertCleanWorktree('构建后/归档前')
} else {
  console.log('== --skip-build：跳过构建，校验现有 dist ==')
}
assertDistReady(join(ROOT, 'dist'))

// ---- 2) git archive 干净源码树 ----
const staging = mkdtempSync(join(tmpdir(), 'glyph-release-'))
try {
  console.log('== 导出干净源码树（git archive HEAD）==')
  const srcDir = join(staging, 'src')
  mkdirSync(srcDir)
  // 不用系统 tar 解 zip：Windows 上 PATH 里的 tar 常是 Git Bash 的 GNU tar（不支持 zip）。
  // win32 用 PowerShell Expand-Archive（Win10+ 自带），unix 用 tar 格式（原生 tar 即可）。
  if (process.platform === 'win32') {
    const archiveZip = join(staging, 'src.zip').replace(/\\/g, '/')
    run('git', ['archive', '--format=zip', '-o', archiveZip, 'HEAD'])
    run('powershell', ['-NoProfile', '-Command',
      `Expand-Archive -Path '${archiveZip.replace(/'/g, "''")}' -DestinationPath '${srcDir.replace(/\\/g, '/').replace(/'/g, "''")}'`])
  } else {
    const archiveTar = join(staging, 'src.tar')
    run('git', ['archive', '--format=tar', '-o', archiveTar, 'HEAD'])
    run('tar', ['-xf', archiveTar, '-C', srcDir])
  }

  // ---- 3) 拷入构建产物 ----
  console.log('== 拷入 dist/ ==')
  cpSync(join(ROOT, 'dist'), join(staging, 'src', 'dist'), { recursive: true })
  if (!existsSync(join(staging, 'src', 'dist', 'index.html'))) {
    throw new Error('staging 中缺少 dist/index.html')
  }

  // ---- 4) 内容安全校验（在压缩前检查最终要打包的整棵树）----
  assertNoPrivateData(join(staging, 'src'))

  // ---- 5) 压缩 ----
  const outDir = join(ROOT, 'releases')
  mkdirSync(outDir, { recursive: true })
  const out = join(outDir, `glyph-${version()}.zip`)
  console.log('== 压缩 →', out, '==')
  if (process.platform === 'win32') {
    run('powershell', ['-NoProfile', '-Command',
      `Compress-Archive -Path (Join-Path '${staging.replace(/'/g, "''")}' 'src\\*') -DestinationPath '${out.replace(/'/g, "''")}' -Force`])
  } else {
    // 从 staging 里打包 src 内容，使解压后直接得到仓库结构
    rmSync(join(staging, 'src.zip'), { force: true })
    run('zip', ['-r', '-q', out, '.'], { cwd: join(staging, 'src') })
  }
  if (!existsSync(out) || statSync(out).size === 0) throw new Error('发布压缩包未生成或为空：' + out)
  console.log('完成:', out, `(${statSync(out).size} 字节)`)
} finally {
  rmSync(staging, { recursive: true, force: true })
}
