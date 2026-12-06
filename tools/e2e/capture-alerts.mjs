#!/usr/bin/env node
/**
 * P0-9 SLO 告警取证截图
 *
 * 采集三张：
 *   31-prometheus-alerts-firing   Prometheus /alerts 页：firing 的告警
 *   32-prometheus-rules-groups    Prometheus /rules 页：三组规则的加载状态
 *   33-terminal-alert-state       终端风格：告警状态 + 错误率 / P95 实际取值
 *
 * 用法：
 *   node tools/e2e/capture-alerts.mjs
 * （需要故障注入正在进行中，否则 /alerts 页上没有 firing 的告警）
 */
import puppeteer from 'puppeteer-core';
import { mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(__dirname, '../..');
const OUT = resolve(REPO, 'docs/screenshots');
const CHROME = process.env.CHROME_PATH
  || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const PROM = process.env.PROM_URL || 'http://127.0.0.1:30090';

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

const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

function terminalHtml(title, blocks) {
  const body = blocks.map((b) => {
    const head = b.cmd
      ? `<div class="cmd"><span class="prompt">PS&gt;</span> <span class="cmdtext">${esc(b.cmd)}</span></div>`
      : '';
    return `${head}<pre>${esc(b.out || '')}</pre>`;
  }).join('\n');
  return `<!doctype html>
<html><head><meta charset="utf-8"><style>
  * { box-sizing: border-box; }
  body { margin: 0; padding: 26px; background: #010409;
    font-family: "Cascadia Mono", "JetBrains Mono", Consolas, "Courier New", monospace; }
  .win { width: 1480px; background: #0d1117; border: 1px solid #30363d; border-radius: 10px;
    overflow: hidden; box-shadow: 0 12px 40px rgba(0,0,0,.6); }
  .bar { display: flex; align-items: center; gap: 8px; padding: 10px 14px;
    background: #161b22; border-bottom: 1px solid #30363d; }
  .dot { width: 11px; height: 11px; border-radius: 50%; display: inline-block; }
  .dot.r { background: #ff5f57; } .dot.y { background: #febc2e; } .dot.g { background: #28c840; }
  .title { margin-left: 10px; color: #7d8590; font-size: 13px; }
  .cmd { padding: 12px 20px 2px 20px; color: #e6edf3; font-size: 14px; line-height: 1.5; }
  .prompt { color: #3fb950; font-weight: 700; }
  pre { margin: 0; padding: 6px 20px 18px 20px; color: #c9d1d9;
    font-size: 13.5px; line-height: 1.55; white-space: pre-wrap; overflow-wrap: anywhere; }
</style></head>
<body><div class="win">
  <div class="bar"><span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
    <span class="title">${esc(title)}</span></div>
  ${body}
</div></body></html>`;
}

async function shoot(page, name, url, { settle = 3000, fullPage = true, height = 1400 } = {}) {
  const t0 = Date.now();
  try {
    await page.setViewport({ width: 1540, height, deviceScaleFactor: 1 });
    await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 45000 });
    await sleep(settle);
    const file = resolve(OUT, `${name}.png`);
    await page.screenshot({ path: file, fullPage });
    const { size } = await (await import('node:fs')).promises.stat(file);
    ok(name, `${String(size).padStart(7)} bytes  ${Date.now() - t0}ms`);
  } catch (e) {
    fail(name, e);
  }
}

async function promQuery(q) {
  const res = await fetch(`${PROM}/api/v1/query?query=${encodeURIComponent(q)}`);
  const body = await res.json();
  return (body.data && body.data.result) || [];
}

async function promRules() {
  const res = await fetch(`${PROM}/api/v1/rules`);
  const body = await res.json();
  return (body.data && body.data.groups) || [];
}

const browser = await puppeteer.launch({
  executablePath: CHROME,
  headless: 'new',
  ignoreHTTPSErrors: true,
  args: ['--no-sandbox', '--disable-dev-shm-usage', '--hide-scrollbars'],
});

try {
  const page = await browser.newPage();
  page.setDefaultTimeout(45000);

  await shoot(page, '31-prometheus-alerts-firing', `${PROM}/alerts`, { settle: 4000 });
  await shoot(page, '32-prometheus-rules-groups', `${PROM}/rules`, { settle: 4000 });

  /* ---------- 终端风格：告警状态 + 关键取值 ---------- */
  const groups = await promRules();
  const wanted = new Set([
    'demo-app', 'checkout-api.slo', 'platform.slo',
  ]);
  const lines = [];
  for (const g of groups) {
    if (!wanted.has(g.name)) continue;
    lines.push(`[group] ${g.name}`);
    for (const r of g.rules) {
      lines.push(`  ${(r.name || '').padEnd(42)} state=${r.state || '-'}  health=${r.health || '-'}`);
    }
    lines.push('');
  }

  const alertsRes = await fetch(`${PROM}/api/v1/alerts`);
  const alertsBody = await alertsRes.json();
  const alertLines = ['[ALERTS] 当前告警'];
  for (const a of (alertsBody.data && alertsBody.data.alerts) || []) {
    const n = (a.labels && a.labels.alertname) || '';
    if (!/DemoApp|CheckoutAPI|ArgoCD/.test(n)) continue;
    alertLines.push(`  ${n.padEnd(38)} state=${a.state.padEnd(9)} value=${a.value}`);
  }
  if (alertLines.length === 1) alertLines.push('  （无）');

  const errRate = await promQuery(
    'sum(rate(http_requests_total{job="demo-app",status=~"5.."}[5m])) / sum(rate(http_requests_total{job="demo-app"}[5m]))',
  );
  const p95 = await promQuery(
    'histogram_quantile(0.95, sum(rate(http_request_duration_seconds_bucket{job="demo-app"}[5m])) by (le))',
  );
  const burn5 = await promQuery(
    'sum(rate(http_requests_total{job="checkout-api",status=~"5.."}[5m])) / sum(rate(http_requests_total{job="checkout-api"}[5m]))',
  );
  const burn30 = await promQuery(
    'sum(rate(http_requests_total{job="checkout-api",status=~"5.."}[30m])) / sum(rate(http_requests_total{job="checkout-api"}[30m]))',
  );
  const fmt = (rows) => {
    if (!rows.length) return '无样本';
    const v = Number(rows[0].value[1]);
    return Number.isNaN(v) ? '无样本' : String(v);
  };
  const metricLines = [
    '[关键取值]',
    `  demo-app  错误率 (DemoAppHighErrorRate 的条件) = ${fmt(errRate)}`,
    `  demo-app  P95    (DemoAppHighLatency 的条件)   = ${fmt(p95)}`,
    `  checkout-api 错误率 5m 窗口 (BurnRateFast 的条件) = ${fmt(burn5)}`,
    `  checkout-api 错误率 30m 窗口 (BurnRateFast 的确认窗口) = ${fmt(burn30)}`,
    '  （阈值：BurnRateFast = 14.4x burn = 错误率 > 7.2%，两个窗口都要超）',
  ];

  await page.setViewport({ width: 1540, height: 900, deviceScaleFactor: 1 });
  await page.setContent(terminalHtml('kubectl -n demo-app get prometheusrule', [
    { cmd: 'curl -s http://127.0.0.1:30090/api/v1/rules', out: lines.join('\n') },
    { cmd: 'curl -s http://127.0.0.1:30090/api/v1/alerts', out: alertLines.join('\n') },
    { cmd: "curl -s 'http://127.0.0.1:30090/api/v1/query?query=...'", out: metricLines.join('\n') },
  ]), { waitUntil: 'domcontentloaded' });
  await sleep(500);
  const el = await page.$('.win');
  const file = resolve(OUT, '33-terminal-alert-state.png');
  await el.screenshot({ path: file });
  const { size } = await (await import('node:fs')).promises.stat(file);
  ok('33-terminal-alert-state', `${String(size).padStart(7)} bytes`);
} catch (e) {
  console.error('致命错误:', e.message || e);
  results.push({ name: 'harness', ok: false, error: String(e.message || e) });
} finally {
  await browser.close();
}

const failed = results.filter((r) => !r.ok);
console.log(`\n完成：${results.length - failed.length}/${results.length} 成功`);
if (failed.length) process.exit(1);
