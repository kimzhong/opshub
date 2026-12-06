#!/usr/bin/env node
/**
 * 端到端测试截图采集
 *
 * 用本机已安装的 Chrome（headless）渲染真实运行中的各组件 UI，
 * 等待数据真正加载完成后整页截图，输出到 docs/screenshots/。
 *
 * 用法：
 *   GRAFANA_PASSWORD=... ARGOCD_PASSWORD=... node tools/e2e/capture-screenshots.mjs [前缀过滤]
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

const PORTAL = process.env.PORTAL_URL || 'http://127.0.0.1:8099';
const GRAFANA = process.env.GRAFANA_URL || 'http://127.0.0.1:30300';
const PROM = process.env.PROM_URL || 'http://127.0.0.1:30090';
const ALERTMGR = process.env.ALERTMGR_URL || 'http://127.0.0.1:30093';
const LOKI = process.env.LOKI_URL || 'http://127.0.0.1:30212';
const DEMO = process.env.DEMO_URL || 'http://127.0.0.1:31080';
const ARGOCD = process.env.ARGOCD_URL || 'https://127.0.0.1:31773';

const filter = process.argv[2] || '';

mkdirSync(OUT, { recursive: true });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** 等待目标容器里出现真实内容（排除 “加载中/请选择” 之类的占位） */
async function waitForData(page, selector, { timeout = 25000, min = 1, label = '' } = {}) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeout) {
    const ok = await page.evaluate((sel, m) => {
      const el = document.querySelector(sel);
      if (!el) return false;
      const txt = (el.innerText || '').trim();
      if (!txt || /^加载中/.test(txt) || /^选择/.test(txt)) return false;
      // 内容可能是直接子元素，也可能包在更深一层；用文本长度兜底
      const kids = el.querySelectorAll('*').length;
      return kids >= m;
    }, selector, min);
    if (ok) {
      await sleep(1200); // 等动画/布局稳定
      return true;
    }
    await sleep(400);
  }
  console.warn(`  ! 等待超时 ${label || selector}`);
  const errs = await page.evaluate(() => (window.__e2eErrors || []).slice(0, 8));
  if (errs.length) console.warn(`  ! 页面 JS 错误: ${JSON.stringify(errs)}`);
  const dbg = await page.evaluate((sel) => {
    const el = document.querySelector(sel);
    return el ? { text: (el.innerText || '').slice(0, 200), html: (el.innerHTML || '').slice(0, 400) } : null;
  }, selector);
  if (dbg) console.warn(`  ! 目标容器实际内容: ${JSON.stringify(dbg)}`);
  return false;
}

const results = [];

async function shoot(page, name, url, opts = {}) {
  if (filter && !name.includes(filter)) return;
  const t0 = Date.now();
  try {
    await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 30000 });
    if (opts.before) await opts.before(page);
    if (opts.wait) await waitForData(page, opts.wait.sel, opts.wait);
    await sleep(opts.settle ?? 1200);
    const file = resolve(OUT, `${name}.png`);
    await page.screenshot({ path: file, fullPage: opts.fullPage !== false });
    const { size } = await (await import('node:fs')).promises.stat(file);
    results.push({ name, url, ok: true, ms: Date.now() - t0, size });
    console.log(`  OK   ${name.padEnd(30)} ${String(size).padStart(8)} bytes  ${Date.now() - t0}ms`);
  } catch (e) {
    results.push({ name, url, ok: false, error: String(e.message || e) });
    console.log(`  FAIL ${name.padEnd(30)} ${e.message || e}`);
  }
}

const browser = await puppeteer.launch({
  executablePath: CHROME,
  headless: 'new',
  ignoreHTTPSErrors: true,
  args: [
    '--no-sandbox',
    '--disable-dev-shm-usage',
    '--disable-gpu',
    '--hide-scrollbars',
    // ArgoCD 用自签证书，puppeteer 的 ignoreHTTPSErrors 拦不住自签 CA 链
    '--ignore-certificate-errors',
  ],
});

try {
  const page = await browser.newPage();
  await page.setViewport({ width: 1600, height: 1100, deviceScaleFactor: 1 });
  page.setDefaultTimeout(30000);

  // 收集页面 JS 错误，等待条件超时时用于定位渲染失败原因
  await page.evaluateOnNewDocument(() => {
    window.__e2eErrors = [];
    window.addEventListener('error', (e) => window.__e2eErrors.push(String(e.message || e.error)));
    window.addEventListener('unhandledrejection', (e) => window.__e2eErrors.push('unhandled: ' + String(e.reason)));
  });

  /* ── ops-portal 八个功能页 ───────────────────────────── */
  await shoot(page, '01-ops-portal-overview', `${PORTAL}/`, {
    wait: { sel: '#cluster-cards', min: 1, label: '概览-集群卡片' },
  });
  await shoot(page, '02-ops-portal-clusters', `${PORTAL}/#clusters`, {
    wait: { sel: '#cluster-nodes', min: 1, label: '集群-节点列表' },
  });
  await shoot(page, '03-ops-portal-pods', `${PORTAL}/#pods`, {
    wait: { sel: '#pods-list', min: 1, label: 'Pods-列表' },
  });
  await shoot(page, '04-ops-portal-gitops', `${PORTAL}/#gitops`, {
    wait: { sel: '#gitops-apps', min: 1, label: 'GitOps-应用列表' },
  });
  await shoot(page, '05-ops-portal-logs', `${PORTAL}/#logs`, {
    wait: { sel: '#loki-output', min: 1, label: '日志-输出' },
  });
  await shoot(page, '06-ops-portal-alerts', `${PORTAL}/#alerts`, {
    wait: { sel: '#alerts-firing', min: 1, label: '告警-firing 列表' },
  });
  await shoot(page, '07-ops-portal-terminal', `${PORTAL}/#terminal`, {
    wait: { sel: '#page-terminal', min: 1, label: '终端' },
  });
  await shoot(page, '08-ops-portal-tools', `${PORTAL}/#tools`, {
    wait: { sel: '#links-grid', min: 1, label: '工具-入口卡片' },
  });

  /* ── Prometheus ──────────────────────────────────────── */
  await shoot(page, '09-prometheus-status', `${PROM}/status`, {
    wait: { sel: 'body', min: 1, label: 'prometheus' },
  });
  await shoot(page, '17-prometheus-alerts', `${PROM}/alerts`, {
    wait: { sel: 'body', min: 1, label: 'prometheus alerts' },
  });

  /* ── Alertmanager ────────────────────────────────────── */
  await shoot(page, '10-alertmanager-alerts', `${ALERTMGR}/#/alerts`, {
    before: async (p) => {
      await sleep(2500);
      // 展开 demo-app 告警组，让注入的告警详情可见
      await p.evaluate(() => {
        const nodes = [...document.querySelectorAll('div,span,a')];
        const hit = nodes.find((n) => (n.textContent || '').trim() === 'namespace="demo-app"');
        if (!hit) return;
        const label = hit.closest('.alert-group-label') || hit.parentElement || hit;
        label.click();
      });
      await sleep(1500);
    },
    wait: { sel: 'body', min: 1, label: 'alertmanager' },
    settle: 2500,
  });

  /* ── Loki ────────────────────────────────────────────── */
  await shoot(page, '11-loki-labels', `${LOKI}/loki/api/v1/labels`, {
    wait: { sel: 'body', min: 1, label: 'loki' },
    fullPage: false,
  });

  /* ── demo-app ────────────────────────────────────────── */
  await shoot(page, '12-demo-app', `${DEMO}/`, {
    wait: { sel: 'body', min: 1, label: 'demo-app' },
    fullPage: false,
  });

  /* ── Grafana（需登录）────────────────────────────────── */
  const grafanaPass = process.env.GRAFANA_PASSWORD;
  if (grafanaPass) {
    await shoot(page, '13-grafana-login', `${GRAFANA}/login`, {
      wait: { sel: 'body', min: 1, label: 'grafana login' },
      fullPage: false,
    });
    // Grafana 首页只显示“最近查看”，新会话必然为空；真正有信息量的是仪表盘列表
    await shoot(page, '14-grafana-dashboards', `${GRAFANA}/dashboards`, {
      before: async (p) => {
        await p.waitForSelector('input[name="user"]', { timeout: 20000 });
        await p.type('input[name="user"]', 'admin');
        await p.type('input[name="password"]', grafanaPass);
        await Promise.all([
          p.waitForNavigation({ waitUntil: 'networkidle2', timeout: 30000 }),
          p.click('button[type="submit"], [aria-label="Login button"]'),
        ]);
        await sleep(4000);
      },
      wait: { sel: 'body', min: 1, label: 'grafana dashboards' },
      settle: 4000,
    });
    await shoot(page, '14b-grafana-dashboard-detail', `${GRAFANA}/d/alertmanager-overview/alertmanager-overview`, {
      settle: 6000,
    });
  }

  /* ── ArgoCD（需登录，HTTPS 自签证书）────────────────── */
  const argocdPass = process.env.ARGOCD_PASSWORD;
  if (argocdPass) {
    await shoot(page, '15-argocd-login', `${ARGOCD}/`, {
      wait: { sel: 'body', min: 1, label: 'argocd login' },
      fullPage: false,
    });
    await shoot(page, '16-argocd-applications', `${ARGOCD}/applications`, {
      before: async (p) => {
        await p.waitForSelector('input[placeholder*="username" i], input[name="username"]', { timeout: 25000 });
        await p.type('input[placeholder*="username" i], input[name="username"]', 'admin');
        await p.type('input[placeholder*="password" i], input[name="password"]', argocdPass);
        await Promise.all([
          p.waitForNavigation({ waitUntil: 'networkidle2', timeout: 40000 }),
          p.click('button[type="submit"]'),
        ]);
        await sleep(4000);
        await p.goto(`${ARGOCD}/applications`, { waitUntil: 'networkidle2', timeout: 40000 });
        await sleep(4000);
      },
      settle: 3000,
    });
  }
} finally {
  await browser.close();
}

const ok = results.filter((r) => r.ok).length;
console.log(`\n结果: ${ok}/${results.length} 张截图成功 -> ${OUT}`);
if (ok !== results.length) process.exitCode = 1;
