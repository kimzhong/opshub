#!/usr/bin/env node
/**
 * P0-8 指标链路修复的取证截图
 *
 * 采集三张真实运行态的截图：
 *   21-checkout-api-metric-chain  Grafana 仪表盘：checkout-api 的抓取状态与指标
 *   22-prometheus-checkout-targets Prometheus targets 页：checkout-api job 的 5 个目标
 *   23-prometheus-scrape-config   Prometheus config 页：checkout-api 的 scrape_config
 *
 * 用法：
 *   GRAFANA_PASSWORD=... node tools/e2e/capture-metric-chain.mjs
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

const GRAFANA = process.env.GRAFANA_URL || 'http://127.0.0.1:30300';
const PROM = process.env.PROM_URL || 'http://127.0.0.1:30090';
const USER = 'admin';
const PASS = process.env.GRAFANA_PASSWORD;
const filter = process.argv[2] || '';

mkdirSync(OUT, { recursive: true });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const results = [];
async function shoot(page, name, url, { before, wait, settle = 1500, fullPage = true } = {}) {
  if (filter && !name.includes(filter)) return;
  const t0 = Date.now();
  try {
    await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 45000 });
    if (before) await before(page);
    if (wait) {
      const deadline = Date.now() + 40000;
      while (Date.now() < deadline) {
        const ok = await page.evaluate((sel) => {
          const el = document.querySelector(sel);
          if (!el) return false;
          return (el.innerText || '').trim().length > 0;
        }, wait.sel);
        if (ok) break;
        await sleep(500);
      }
    }
    await sleep(settle);
    const file = resolve(OUT, `${name}.png`);
    await page.screenshot({ path: file, fullPage });
    const { size } = await (await import('node:fs')).promises.stat(file);
    results.push({ name, ok: true, size });
    console.log(`  OK   ${name.padEnd(34)} ${String(size).padStart(8)} bytes  ${Date.now() - t0}ms`);
  } catch (e) {
    results.push({ name, ok: false, error: String(e.message || e) });
    console.log(`  FAIL ${name.padEnd(34)} ${e.message || e}`);
  }
}

// 通过 Grafana HTTP API 用 basic auth 建仪表盘
async function createDashboard(auth) {
  const dsRes = await fetch(`${GRAFANA}/api/datasources`, { headers: { Authorization: auth } });
  const dss = await dsRes.json();
  const ds = dss.find((d) => d.type === 'prometheus') || dss[0];
  if (!ds) throw new Error('no prometheus datasource found');
  console.log(`  datasource: ${ds.name} (uid=${ds.uid})`);

  const dashboard = {
    uid: 'opshub-metric-chain',
    title: 'OpsHub 指标链路验证 (P0-8)',
    timezone: 'browser',
    schemaVersion: 39,
    version: 1,
    refresh: '10s',
    time: { from: 'now-30m', to: 'now' },
    panels: [
      {
        type: 'stat', title: 'checkout-api 抓取目标 (up)',
        datasource: { type: 'prometheus', uid: ds.uid },
        targets: [{ expr: 'up{job="checkout-api"}', refId: 'A', instant: true }],
        fieldConfig: { defaults: { mappings: [{ type: 'value', options: { '1': { text: 'UP', color: 'green' }, '0': { text: 'DOWN', color: 'red' } } }] } },
        options: { reduceOptions: { calcs: ['lastNotNull'] }, colorMode: 'background', graphMode: 'none' },
        gridPos: { h: 6, w: 8, x: 0, y: 0 },
      },
      {
        type: 'stat', title: 'checkout-api 副本数 (scrape)',
        datasource: { type: 'prometheus', uid: ds.uid },
        targets: [{ expr: 'count(up{job="checkout-api"})', refId: 'A', instant: true }],
        options: { reduceOptions: { calcs: ['lastNotNull'] }, colorMode: 'value', graphMode: 'none' },
        gridPos: { h: 6, w: 8, x: 8, y: 0 },
      },
      {
        type: 'stat', title: 'HPA 自定义指标 http_requests_in_flight',
        datasource: { type: 'prometheus', uid: ds.uid },
        targets: [{ expr: 'sum(http_requests_in_flight{job="checkout-api"})', refId: 'A', instant: true }],
        options: { reduceOptions: { calcs: ['lastNotNull'] }, colorMode: 'value', graphMode: 'none' },
        gridPos: { h: 6, w: 8, x: 16, y: 0 },
      },
      {
        type: 'stat', title: '请求速率 (reqps)',
        datasource: { type: 'prometheus', uid: ds.uid },
        targets: [{ expr: 'sum(rate(http_requests_total{job="checkout-api"}[5m]))', refId: 'A', instant: true }],
        fieldConfig: { defaults: { unit: 'reqps', decimals: 2 } },
        options: { reduceOptions: { calcs: ['lastNotNull'] }, colorMode: 'value', graphMode: 'none' },
        gridPos: { h: 7, w: 8, x: 0, y: 6 },
      },
      {
        type: 'stat', title: '累计请求数 (http_requests_total)',
        datasource: { type: 'prometheus', uid: ds.uid },
        targets: [{ expr: 'sum(http_requests_total{job="checkout-api"})', refId: 'A', instant: true }],
        fieldConfig: { defaults: { decimals: 0 } },
        options: { reduceOptions: { calcs: ['lastNotNull'] }, colorMode: 'value', graphMode: 'none' },
        gridPos: { h: 7, w: 8, x: 8, y: 6 },
      },
      {
        type: 'stat', title: '平均抓取耗时 (scrape_duration_seconds)',
        datasource: { type: 'prometheus', uid: ds.uid },
        targets: [{ expr: 'avg(scrape_duration_seconds{job="checkout-api"})', refId: 'A', instant: true }],
        fieldConfig: { defaults: { unit: 's', decimals: 3 } },
        options: { reduceOptions: { calcs: ['lastNotNull'] }, colorMode: 'value', graphMode: 'none' },
        gridPos: { h: 7, w: 8, x: 16, y: 6 },
      },
    ],
  };

  const res = await fetch(`${GRAFANA}/api/dashboards/db`, {
    method: 'POST',
    headers: { Authorization: auth, 'Content-Type': 'application/json' },
    body: JSON.stringify({ dashboard, overwrite: true, message: 'P0-8 metric chain verification' }),
  });
  const body = await res.json();
  if (!res.ok) throw new Error(`create dashboard failed: ${JSON.stringify(body)}`);
  console.log(`  dashboard uid=${body.uid} url=${body.url}`);
  return body.uid;
}

const browser = await puppeteer.launch({
  executablePath: CHROME,
  headless: 'new',
  ignoreHTTPSErrors: true,
  // 注意：不要加 --disable-gpu。
  // Grafana 13 的时序面板用 canvas 绘制，带上该参数时无头 Chrome 里
  // 曲线不落盘（stat 面板是 DOM 渲染，不受影响），截图会拍到一片空白。
  args: ['--no-sandbox', '--disable-dev-shm-usage', '--hide-scrollbars'],
});

try {
  if (!PASS) {
    console.log('  ! 未设置 GRAFANA_PASSWORD，跳过 Grafana 仪表盘截图');
  } else {
    const auth = 'Basic ' + Buffer.from(`${USER}:${PASS}`).toString('base64');
    const uid = await createDashboard(auth);

    const page = await browser.newPage();
    // 视口要足够高，让所有面板都落在视口内（Grafana 对视口外面板懒渲染）
    await page.setViewport({ width: 1600, height: 2200, deviceScaleFactor: 1 });
    page.setDefaultTimeout(45000);

    await shoot(page, '21-checkout-api-metric-chain', `${GRAFANA}/d/${uid}/?orgId=1&kiosk=0`, {
      before: async (p) => {
        // 未登录时会被重定向到 /login，先走一遍登录
        await sleep(2000);
        const needsLogin = p.url().includes('/login');
        if (needsLogin) {
          await p.type('input[name="user"]', USER);
          await p.type('input[name="password"]', PASS);
          await Promise.all([
            p.waitForNavigation({ waitUntil: 'domcontentloaded', timeout: 45000 }),
            p.click('button[aria-label="Login button"], button[type="submit"]'),
          ]);
          await sleep(1500);
          await p.goto(`${GRAFANA}/d/${uid}/?orgId=1`, { waitUntil: 'domcontentloaded', timeout: 45000 });
        }
        // Grafana 13 对视口外的面板是懒渲染的：直接整页截图会拍到一片空白。
        // 必须先逐屏滚到底再滚回顶，让所有面板都真正渲染出来。
        await p.evaluate(async () => {
          const h = document.body.scrollHeight;
          for (let y = 0; y < h; y += 600) {
            window.scrollTo(0, y);
            await new Promise((r) => setTimeout(r, 250));
          }
          window.scrollTo(0, h);
          await new Promise((r) => setTimeout(r, 800));
          window.scrollTo(0, 0);
          await new Promise((r) => setTimeout(r, 800));
        });
        // 等面板真正把数据画出来：至少一个面板出现非空内容（数值 / UP / 图例）
        const deadline = Date.now() + 60000;
        while (Date.now() < deadline) {
          const ready = await p.evaluate(() => {
            const panels = [...document.querySelectorAll('[data-testid="data-testid Panel header"], .panel-content, [aria-label="Panel content"]')];
            if (!panels.length) return false;
            return panels.some((el) => {
              const t = (el.innerText || '').trim();
              return t.length > 0 && !/No data/i.test(t);
            });
          });
          if (ready) { await sleep(3000); break; }
          await sleep(1000);
        }
      },
      wait: { sel: '[data-testid="data-testid Panel header"], .panel-title, [aria-label="Panel header"]' },
      settle: 4000,
    });

    // Prometheus targets 页：按 job 过滤
    await shoot(page, '22-prometheus-checkout-targets', `${PROM}/targets?search=checkout-api`, {
      wait: { sel: 'body' },
      settle: 2500,
    });

    // Prometheus targets 页上该 target pool 的 "Show config" 弹窗：
    // 里面就是 checkout-api 的 scrape_config（metrics_path / port / relabel）
    await shoot(page, '23-prometheus-checkout-scrape-config', `${PROM}/targets?search=checkout-api`, {
      before: async (p) => {
        await sleep(2000);
        const hit = await p.evaluate(() => {
          const links = [...document.querySelectorAll('a, button')];
          const el = links.find((n) => (n.textContent || '').trim() === 'Show config');
          if (!el) return false;
          el.click();
          return true;
        });
        if (!hit) console.warn('  ! 未找到 Show config 链接');
        await sleep(2500);
      },
      wait: { sel: 'body' },
      settle: 2000,
      fullPage: false,
    });
  }
} finally {
  await browser.close();
}

const failed = results.filter((r) => !r.ok);
console.log(`\n完成：${results.length - failed.length}/${results.length} 成功`);
if (failed.length) process.exit(1);
