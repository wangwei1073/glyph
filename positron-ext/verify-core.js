// 独立验证脚本：不依赖 IDE，验证扩展的核心逻辑是否可行
// 1) 定位项目目录  2) 挑空闲端口  3) 起 R 子进程  4) 等就绪  5) /api/meta  6) 首页  7) 清理  8) 确认无残留
// 退出码：所有检查通过 0，任一检查 FAIL 或异常 1。清理在 finally 中执行（Windows 杀进程树；POSIX 杀进程组）。
const cp = require('child_process');
const fs = require('fs');
const net = require('net');
const path = require('path');
const http = require('http');

// 项目根：默认取本脚本所在目录的上一级（verify-core.js 在 positron-ext/ 内），
// 或用环境变量 GLYPH_ROOT 覆盖
const ROOT = process.env.GLYPH_ROOT || path.resolve(__dirname, '..');
const IS_WIN = process.platform === 'win32';
const START_TIMEOUT_MS = Number(process.env.GLYPH_VERIFY_TIMEOUT_MS) || 60000;
const HEARTBEAT_TIMEOUT_SEC = 120;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let failures = 0;
function check(label, ok, detail) {
  if (!ok) failures += 1;
  console.log(`${label} ${ok ? 'PASS' : 'FAIL'}${detail === undefined ? '' : ' ' + detail}`);
}

function findFreePort(start = 4330) {
  return new Promise((resolve, reject) => {
    let port = start;
    const tryPort = () => {
      const srv = net.createServer();
      srv.once('error', () => {
        if (port >= start + 200) return reject(new Error('no free port'));
        port += 1;
        setTimeout(tryPort, 0);
      });
      srv.once('listening', () => srv.close(() => resolve(port)));
      srv.listen(port, '127.0.0.1');
    };
    tryPort();
  });
}

function httpGet(port, urlPath, timeoutMs = 5000) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (v) => { if (!done) { done = true; resolve(v); } };
    const req = http.get({ host: '127.0.0.1', port, path: urlPath }, (res) => {
      let body = '';
      res.on('data', (c) => { body += c; });
      res.on('end', () => finish({ code: res.statusCode || 0, body, error: null }));
      res.on('error', (e) => finish({ code: 0, body: '', error: e }));
    });
    req.on('error', (e) => finish({ code: 0, body: '', error: e }));
    req.setTimeout(timeoutMs, () => { req.destroy(new Error('timeout')); });
  });
}

function waitForServer(port, timeoutMs, shouldAbort) {
  const deadline = Date.now() + timeoutMs;
  return new Promise((resolve) => {
    let done = false;
    const finish = (v) => { if (!done) { done = true; resolve(v); } };
    const tick = () => {
      if (done) return;
      if (shouldAbort && shouldAbort()) return finish(false);
      if (Date.now() > deadline) return finish(false);
      let settled = false;
      const next = () => {
        if (settled) return;
        settled = true;
        if (!done) setTimeout(tick, 500);
      };
      const req = http.get({ host: '127.0.0.1', port, path: '/api/meta' }, (res) => {
        res.resume();
        if (res.statusCode === 200) return finish(true);
        next();
      });
      req.on('error', next);
      req.setTimeout(2000, () => { req.destroy(); next(); });
    };
    tick();
  });
}

function pidAlive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return !!(e && e.code === 'EPERM'); }
}

function groupAlive(pid) {
  try { process.kill(-pid, 0); return true; } catch (e) { return !!(e && e.code === 'EPERM'); }
}

/** 检查我们启动的 PID（Windows）或进程组（POSIX）是否仍有残留；不统计系统里无关的 Rscript。 */
function residualCount(pid) {
  if (!pid) return 0;
  if (IS_WIN) {
    try {
      const r = cp.spawnSync('tasklist', ['/FI', `PID eq ${pid}`, '/NH'], { encoding: 'utf8', windowsHide: true });
      const out = String(r.stdout || '') + String(r.stderr || '');
      return new RegExp(`\\b${pid}\\b`).test(out) ? 1 : 0;
    } catch {
      return pidAlive(pid) ? 1 : 0;
    }
  }
  return groupAlive(pid) ? 1 : 0;
}

async function waitUntilGone(pid, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (residualCount(pid) === 0) return true;
    await sleep(150);
  }
  return residualCount(pid) === 0;
}

let proc = null;
let procExited = false;
let spawnError = null;
const logs = [];

async function cleanup() {
  if (!proc || !proc.pid) return;
  const pid = proc.pid;
  if (IS_WIN) {
    // Windows：Rscript 会派生 x64 子进程，必须用 taskkill /T /F 整树杀；不用 PowerShell
    try {
      cp.execSync(`taskkill /PID ${pid} /T /F`, { stdio: 'ignore', windowsHide: true });
    } catch { /* 可能已退出 */ }
    if (!procExited) {
      try { proc.kill(); } catch { /* 忽略 */ }
    }
  } else {
    // POSIX：spawn 时 detached=true，子进程是进程组组长；杀整个组才能带走 R 子进程
    try { process.kill(-pid, 'SIGTERM'); } catch { try { proc.kill('SIGTERM'); } catch { /* 可能已退出 */ } }
    await waitUntilGone(pid, 3000);
    if (residualCount(pid) > 0) {
      try { process.kill(-pid, 'SIGKILL'); } catch { try { proc.kill('SIGKILL'); } catch { /* 忽略 */ } }
    }
  }
  await waitUntilGone(pid, 3000);
}

(async () => {
  let serverPort = 0;
  let started = false;
  let watchdog = null;
  try {
    const okRoot = fs.existsSync(path.join(ROOT, 'run.R')) && fs.existsSync(path.join(ROOT, 'dist'));
    check('STEP1 项目目录校验:', okRoot);
    if (!okRoot) throw new Error(`项目目录缺少 run.R 或 dist：${ROOT}`);

    serverPort = await findFreePort();
    console.log('STEP2 空闲端口:', serverPort);

    // Rscript 定位：环境变量 GLYPH_RSCRIPT > PATH 里的 Rscript
    const rscript = process.env.GLYPH_RSCRIPT || 'Rscript';
    // 与真实扩展一致：--heartbeat + --heartbeat-timeout；POSIX 用 detached 建立可整组清理的进程组
    proc = cp.spawn(
      rscript,
      ['run.R', '--port', String(serverPort), '--no-browser',
        '--heartbeat', '--heartbeat-timeout', String(HEARTBEAT_TIMEOUT_SEC)],
      { cwd: ROOT, windowsHide: true, detached: !IS_WIN, stdio: ['ignore', 'pipe', 'pipe'] }
    );
    started = true;
    proc.stdout.on('data', (d) => logs.push(d.toString()));
    proc.stderr.on('data', (d) => logs.push('[err] ' + d.toString()));
    proc.on('exit', () => { procExited = true; });
    proc.on('error', (e) => { spawnError = e; });
    console.log('STEP3 R 子进程 PID:', proc.pid || '(spawn 失败)');

    // 看门狗：即使子进程卡死也保证清理并非零退出
    watchdog = setTimeout(async () => {
      console.error(`VERIFY 超时（${START_TIMEOUT_MS + 60000}ms），清理后退出`);
      failures += 1;
      try { await cleanup(); } catch { /* 忽略 */ }
      process.exit(1);
    }, START_TIMEOUT_MS + 60000);

    const ready = await waitForServer(serverPort, START_TIMEOUT_MS, () => !!spawnError || procExited);
    check('STEP4 服务就绪:', ready, `(${'http://127.0.0.1:' + serverPort})`);
    if (spawnError) console.log('     启动失败:', spawnError.message);
    console.log('     启动日志尾:', logs.join('').trim().split('\n').slice(-2).join(' | '));

    // 验证业务接口（即使未就绪也跑，明确标 FAIL 而不是静默跳过）
    const meta = ready ? await httpGet(serverPort, '/api/meta') : { code: 0, body: '' };
    check('STEP5 /api/meta:', meta.code === 200, `gzip 前 ${meta.body.length} 字节`);

    // 验证首页可访问（webview 要加载的就是这个）
    const home = ready ? await httpGet(serverPort, '/') : { code: 0, body: '' };
    check('STEP6 首页可加载:', home.code === 200 && home.body.includes('id="app"'));
  } catch (e) {
    failures += 1;
    console.error('VERIFY 异常:', e && e.stack || e);
  } finally {
    if (watchdog) clearTimeout(watchdog);
    // 清理必须在 finally：启动失败、请求异常、断言失败都不能留下 R 进程
    try { await cleanup(); } catch (e) { failures += 1; console.error('清理异常:', e); }
    if (proc) {
      // 清理后再确认服务不可达 + 我们启动的子进程/进程组确实退出
      await sleep(300);
      const after = serverPort ? await httpGet(serverPort, '/api/meta', 2000) : { code: 0 };
      check('STEP7 清理后服务不可达:', after.code === 0, `HTTP ${after.code}`);
      const residual = residualCount(proc.pid);
      check('STEP8 启动的子进程/进程组已退出:', residual === 0, `残留数 ${residual}`);
    } else if (!started) {
      console.log('STEP7/8 跳过（未启动子进程）');
    }
  }
  console.log(failures === 0 ? '\nVERIFY 全部通过' : `\nVERIFY ${failures} 项失败`);
  process.exitCode = failures === 0 ? 0 : 1;
})();
