#!/usr/bin/env node
/**
 * 《可观测性与指标链路使用指南》配图采集
 *
 * 两类图：
 *   A. 浏览器 UI 截图 —— Prometheus targets / graph(表格视图)
 *   B. 终端风格截图 —— 把 kubectl / curl 的真实输出渲染成图
 *
 * B 类是刻意设计的：指南里每一步都有"应该看到什么"，把期望输出直接画出来，
 * 读者不用自己在集群上跑一遍才能确认"我是不是漏了什么"。
 *
 * 用法：
 *   node tools/e2e/capture-guide-shots.mjs
 *
 * 前置：
 *   - kind 集群 ops-mgmt 在跑，monitoring / app-checkout 有 Pod
 *   - kubectl 在 PATH
 *   - 端口转发 30090（Prometheus）在跑
 *   脚本自己会临时起一个 checkout-api 的 port-forward 并打流量，跑完自动清理。
 */
import puppeteer from 'puppeteer-core';
import { execFileSync, spawn } from 'node:child_process';
import { mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(__dirname, '../..');
const OUT = resolve(REPO, 'docs/screenshots');
const CHROME = process.env.CHROME_PATH
  || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const PROM = process.env.PROM_URL || 'http://127.0.0.1:30090';
const KUBECTL = process.env.KUBECTL || 'kubectl';
const CONTEXT = process.env.KUBE_CONTEXT || 'kind-ops-mgmt';
const NS_APP = 'app-checkout';
const PF_PORT = 18099;      // 业务端口 8080
const PF_METRICS_PORT = 19090; // 指标端口 9090
const only = process.argv[2] || '';
const want = (name) => !only || name.includes(only);

mkdirSync(OUT, { recursive: true });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const results = [];
function ok(name, extra) {
  results.push({ name, ok: true });
  console.log(`  OK   ${name.padEnd(36)} ${extra || ''}`);
}
function fail(name, err) {
  results.push({ name, ok: false, error: String(err.message || err) });
  console.log(`  FAIL ${name.padEnd(36)} ${err.message || err}`);
}

/* ---------------------------------------------------------------- 命令执行 */

function kubectl(args) {
  try {
    return execFileSync(KUBECTL, ['--context', CONTEXT, ...args], {
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
      windowsHide: true,
    });
  } catch (e) {
    const out = (e.stdout || '') + (e.stderr || '');
    if (!out.trim()) throw new Error(`kubectl ${args.join(' ')} failed: ${e.message}`);
    return out;
  }
}

function kubectlRaw(path) {
  return kubectl(['get', '--raw', path]);
}

async function promApi(path) {
  const res = await fetch(`${PROM}${path}`);
  const body = await res.json();
  if (!res.ok || body.status !== 'success') {
    throw new Error(`prometheus ${path} -> ${res.status} ${JSON.stringify(body).slice(0, 200)}`);
  }
  return body.data;
}

/* ------------------------------------------------------- 终端风格 HTML 渲染 */

const esc = (s) => String(s)
  .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

function colorize(text) {
  return esc(text).split('\n').map((line) => {
    if (/^(Error|error:|error\s|FATAL|panic:)/i.test(line.trim())) {
      return `<span class="err">${line}</span>`;
    }
    // YAML / JSON 的 key 用青色，其余用默认色
    const m = line.match(/^(\s*(?:-\s*)?)([A-Za-z0-9_.\-\/]+)(:)(.*)$/);
    if (m) {
      return `${m[1]}<span class="key">${m[2]}</span>${m[3]}${m[4]}`;
    }
    return line;
  }).join('\n');
}

/**
 * blocks: [{ cmd, out }]
 */
function terminalHtml(blocks, { width = 1480 } = {}) {
  const body = blocks.map((b) => {
    const head = b.cmd
      ? `<div class="cmd"><span class="prompt">PS&gt;</span> <span class="cmdtext">${esc(b.cmd)}</span></div>`
      : '';
    return `${head}<pre>${colorize(b.out || '')}</pre>`;
  }).join('\n');

  return `<!doctype html>
<html><head><meta charset="utf-8"><style>
  * { box-sizing: border-box; }
  body {
    margin: 0; padding: 26px; background: #010409;
    font-family: "Cascadia Mono", "JetBrains Mono", Consolas, "Courier New", monospace;
  }
  .win {
    width: ${width}px;
    background: #0d1117;
    border: 1px solid #30363d;
    border-radius: 10px;
    overflow: hidden;
    box-shadow: 0 12px 40px rgba(0,0,0,.6);
  }
  .bar {
    display: flex; align-items: center; gap: 8px;
    padding: 10px 14px; background: #161b22;
    border-bottom: 1px solid #30363d;
  }
  .dot { width: 11px; height: 11px; border-radius: 50%; display: inline-block; }
  .dot.r { background: #ff5f57; } .dot.y { background: #febc2e; } .dot.g { background: #28c840; }
  .title { margin-left: 10px; color: #7d8590; font-size: 13px; }
  .cmd {
    padding: 12px 20px 2px 20px; color: #e6edf3; font-size: 14px; line-height: 1.5;
  }
  .prompt { color: #3fb950; font-weight: 700; }
  .cmdtext { color: #e6edf3; }
  pre {
    margin: 0; padding: 6px 20px 18px 20px;
    color: #c9d1d9; font-size: 13.5px; line-height: 1.55;
    /* 长行折行而不是被裁掉：kubectl 输出的 last-applied-configuration
       这类单行 JSON 很长，裁掉会看不清 */
    white-space: pre-wrap; overflow-wrap: anywhere;
  }
  .key { color: #79c0ff; }
  .err  { color: #ff7b72; }
</style></head>
<body>
  <div class="win">
    <div class="bar">
      <span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
      <span class="title">kubectl --context ${esc(CONTEXT)}</span>
    </div>
    ${body}
  </div>
</body></html>`;
}

/**
 * kubectl -o yaml 会带上 last-applied-configuration 注解，
 * 里面是整个对象的 JSON，单行几千字符，把图撑爆也没有阅读价值 —— 去掉。
 */
function stripManagedAnnotation(text) {
  const lines = String(text).split('\n');
  const out = [];
  let skipping = false;
  let baseIndent = 0;
  for (const line of lines) {
    const m = line.match(/^(\s*)/);
    const indent = m ? m[1].length : 0;
    if (!skipping) {
      if (/last-applied-configuration:/.test(line)) {
        skipping = true;
        baseIndent = indent;
        continue;
      }
      out.push(line);
      continue;
    }
    // 块标量的内容缩进更深，遇到同级或更浅的 key 就结束跳过
    if (line.trim() !== '' && indent <= baseIndent) {
      skipping = false;
      out.push(line);
    }
  }
  return out.join('\n');
}

/* --------------------------------------------------------------- 截图动作 */

async function shootTerminal(page, name, blocks) {
  if (!want(name)) return;
  const t0 = Date.now();
  try {
    const html = terminalHtml(blocks);
    await page.setViewport({ width: 1540, height: 900, deviceScaleFactor: 1 });
    await page.setContent(html, { waitUntil: 'domcontentloaded' });
    await sleep(400);
    const el = await page.$('.win');
    const file = resolve(OUT, `${name}.png`);
    await el.screenshot({ path: file });
    const { size } = await (await import('node:fs')).promises.stat(file);
    ok(name, `${String(size).padStart(7)} bytes  ${Date.now() - t0}ms`);
  } catch (e) {
    fail(name, e);
  }
}

async function clickByText(page, text) {
  return page.evaluate((t) => {
    const nodes = [...document.querySelectorAll('button, a, [role="tab"], li, div')];
    const hit = nodes.find((n) => (n.textContent || '').trim() === t);
    if (!hit) return false;
    hit.click();
    return true;
  }, text);
}

/* ------------------------------------------------------------------ 主流程 */

const browser = await puppeteer.launch({
  executablePath: CHROME,
  headless: 'new',
  ignoreHTTPSErrors: true,
  args: ['--no-sandbox', '--disable-dev-shm-usage', '--hide-scrollbars'],
});

let pf = null;
try {
  const page = await browser.newPage();
  await page.setViewport({ width: 1600, height: 1100, deviceScaleFactor: 1 });
  page.setDefaultTimeout(45000);

  /* ---------- 1. 确认指标链路是活的（顺带打流量） ---------- */
  console.log('\n[1/3] 检查指标链路并产生流量');

  const targets = await promApi('/api/v1/targets?state=active');
  const up = targets.activeTargets.filter((t) => t.health === 'up');
  const checkout = targets.activeTargets.filter((t) => t.labels.job === 'checkout-api');
  console.log(`      active targets: ${targets.activeTargets.length}, up: ${up.length}, checkout-api: ${checkout.length}`);
  if (checkout.length === 0) throw new Error('checkout-api 没有 active target，先确认指标链路是通的');

  // 临时 port-forward：业务端口(8080) 用来打流量，指标端口(9090) 用来抓 /metrics
  // 注意 /metrics 只在 9090 上，8080 是业务端口（那里 /metrics 返回 404）
  pf = spawn(KUBECTL, [
    '--context', CONTEXT, 'port-forward', '-n', NS_APP,
    'svc/checkout-api', `${PF_PORT}:8080`, `${PF_METRICS_PORT}:9090`,
  ], { stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });

  const pfReady = await new Promise((resolve) => {
    let buf = '';
    const to = setTimeout(() => resolve(false), 20000);
    pf.stdout.on('data', (d) => {
      buf += d.toString();
      if (buf.includes('Forwarding from')) { clearTimeout(to); resolve(true); }
    });
    pf.on('error', () => { clearTimeout(to); resolve(false); });
  });
  if (!pfReady) throw new Error('port-forward 起不来');
  console.log(`      port-forward 就绪: 127.0.0.1:${PF_PORT}(业务) / ${PF_METRICS_PORT}(指标)`);

  let hits = 0;
  for (let i = 0; i < 30; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${PF_PORT}/checkout/${9000 + i}`);
      if (r.ok) hits++;
      await r.text();
    } catch { /* 忽略单次失败 */ }
    await sleep(120);
  }
  console.log(`      打流量: ${hits}/30 次成功`);
  await sleep(20000); // 等 Prometheus 按 15s 间隔抓一轮

  /* ---------- 2. 终端风格截图（真实命令输出） ---------- */
  console.log('\n[2/3] 终端风格截图');

  await shootTerminal(page, '26-terminal-servicemonitor', [{
    cmd: 'kubectl -n monitoring get servicemonitor',
    out: kubectl(['get', 'servicemonitor', '-n', 'monitoring']),
  }]);

  await shootTerminal(page, '27-terminal-networkpolicy', [{
    cmd: 'kubectl -n app-checkout get networkpolicy allow-ingress -o yaml',
    out: stripManagedAnnotation(kubectl(['get', 'networkpolicy', 'allow-ingress', '-n', NS_APP, '-o', 'yaml'])),
  }]);

  const apiList = JSON.parse(kubectlRaw('/apis/custom.metrics.k8s.io/'));
  const podMetrics = JSON.parse(
    kubectlRaw(`/apis/custom.metrics.k8s.io/v1beta1/namespaces/${NS_APP}/pods/*/http_requests_in_flight`),
  );
  await shootTerminal(page, '28-terminal-custom-metrics-api', [
    {
      cmd: 'kubectl get --raw "/apis/custom.metrics.k8s.io/"',
      out: JSON.stringify(apiList, null, 2),
    },
    {
      cmd: 'kubectl get --raw "/apis/custom.metrics.k8s.io/v1beta1/namespaces/app-checkout/pods/*/http_requests_in_flight"',
      out: JSON.stringify(podMetrics, null, 2),
    },
  ]);

  await shootTerminal(page, '29-terminal-hpa-status', [
    {
      cmd: 'kubectl -n app-checkout get hpa',
      out: kubectl(['get', 'hpa', '-n', NS_APP]),
    },
    {
      cmd: 'kubectl -n app-checkout describe hpa checkout-api',
      out: kubectl(['describe', 'hpa', 'checkout-api', '-n', NS_APP]),
    },
  ]);

  // 应用 /metrics 原文：证明"没访问过就没有这个指标"
  // /metrics 只在指标端口 9090 上（8080 是业务端口，那里请求 /metrics 返回 404）
  const metricsRaw = await fetch(`http://127.0.0.1:${PF_METRICS_PORT}/metrics`).catch(() => null);
  const metricsText = metricsRaw && metricsRaw.ok
    ? await metricsRaw.text()
    : `(无法读取 /metrics，HTTP ${metricsRaw ? metricsRaw.status : '连接失败'})`;
  const metricLines = metricsText
    .split('\n')
    .filter((l) => /^# (HELP|TYPE) http_requests|^http_requests/.test(l))
    .join('\n');
  await shootTerminal(page, '30-terminal-metrics-endpoint', [{
    cmd: 'curl -s http://127.0.0.1:9090/metrics | grep http_requests',
    out: metricLines || '(没有 http_requests_* 指标 —— 应用还没被访问过)',
  }]);

  /* ---------- 3. 浏览器 UI 截图 ---------- */
  console.log('\n[3/3] 浏览器 UI 截图');

  // 24: Prometheus 全量 targets（证明所有 job 都是 ServiceMonitor 形态）
  if (want('24-prometheus-targets-all')) try {
    const t0 = Date.now();
    await page.setViewport({ width: 1540, height: 1900, deviceScaleFactor: 1 });
    await page.goto(`${PROM}/targets?state=active`, { waitUntil: 'domcontentloaded', timeout: 45000 });
    await sleep(6000);
    const file = resolve(OUT, '24-prometheus-targets-all.png');
    // 只截前 1900px：全页有 6500+px，全放进文档没法看
    await page.screenshot({
      path: file,
      clip: { x: 0, y: 0, width: 1540, height: 1900 },
      captureBeyondViewport: true,
    });
    const { size } = await (await import('node:fs')).promises.stat(file);
    ok('24-prometheus-targets-all', `${String(size).padStart(7)} bytes  ${Date.now() - t0}ms`);
  } catch (e) {
    fail('24-prometheus-targets-all', e);
  }

  // 25: Prometheus graph 的表格视图（DOM 渲染，比 canvas 曲线稳定）
  if (want('25-prometheus-table-http-requests')) try {
    const t0 = Date.now();
    const expr = 'http_requests_total{job="checkout-api"}';
    await page.setViewport({ width: 1540, height: 420, deviceScaleFactor: 1 });
    await page.goto(`${PROM}/graph?g0.expr=${encodeURIComponent(expr)}&g0.tab=1`,
      { waitUntil: 'domcontentloaded', timeout: 45000 });
    await sleep(3500);
    const clicked = await clickByText(page, 'Table');
    if (!clicked) console.warn('      ! 没找到 Table 标签，保留默认视图');
    await sleep(3500);
    const file = resolve(OUT, '25-prometheus-table-http-requests.png');
    await page.screenshot({ path: file, fullPage: false });
    const { size } = await (await import('node:fs')).promises.stat(file);
    ok('25-prometheus-table-http-requests', `${String(size).padStart(7)} bytes  ${Date.now() - t0}ms`);
  } catch (e) {
    fail('25-prometheus-table-http-requests', e);
  }
} catch (e) {
  console.error('\n致命错误:', e.message || e);
  results.push({ name: 'harness', ok: false, error: String(e.message || e) });
} finally {
  if (pf) { try { pf.kill(); } catch { /* ignore */ } }
  await browser.close();
}

const failed = results.filter((r) => !r.ok);
console.log(`\n完成：${results.length - failed.length}/${results.length} 成功`);
if (failed.length) {
  for (const f of failed) console.log(`  - ${f.name}: ${f.error}`);
  process.exit(1);
}
