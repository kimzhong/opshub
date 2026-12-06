/**
 * 前端令牌流程验证
 *
 * 验证：
 *   1. 打开首页 → 弹出令牌输入框（后端要求鉴权）
 *   2. 输错令牌 → 显示错误，不放行
 *   3. 输对令牌 → 关闭输入框，数据正常加载
 *   4. 刷新页面 → 令牌仍有效（sessionStorage），不再弹框
 *   5. 截图存档
 *
 * 运行：node ops-portal/test/frontend-auth-check.mjs
 */
// puppeteer-core 装在 tools/e2e/ 下（该目录已有 package.json），这里用相对路径引入
import puppeteer from '../../tools/e2e/node_modules/puppeteer-core/lib/puppeteer/puppeteer-core.js';
import { mkdirSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(__dirname, '../..');
const OUT = resolve(REPO, 'docs/screenshots');
const CHROME = process.env.CHROME_PATH
  || 'C:/Program Files/Google/Chrome/Application/chrome.exe';
const PORTAL = process.env.PORTAL_URL || 'http://127.0.0.1:8099';
const TOKEN = process.env.OPS_TOKEN || 'test-token-1234567890';

mkdirSync(OUT, { recursive: true });

let pass = 0, fail = 0;
const results = [];
function check(name, cond, detail = '') {
  if (cond) { pass++; results.push(`  PASS  ${name}`); }
  else { fail++; results.push(`  FAIL  ${name}${detail ? '  → ' + detail : ''}`); }
}

const browser = await puppeteer.launch({
  executablePath: CHROME,
  headless: 'new',
  args: ['--no-sandbox', '--disable-dev-shm-usage', '--disable-gpu', '--hide-scrollbars'],
});
const page = await browser.newPage();
await page.setViewport({ width: 1600, height: 1000 });

console.log(`\n=== 前端令牌流程验证 (${PORTAL}) ===\n`);

// 1) 打开首页 → 应弹令牌框
await page.goto(PORTAL, { waitUntil: 'networkidle2', timeout: 30000 });
await new Promise((r) => setTimeout(r, 1500));

const maskOpen = await page.$eval('#token-mask', (el) => el.classList.contains('open'));
check('首次访问弹出令牌输入框', maskOpen);

await page.screenshot({ path: resolve(OUT, '18-ops-portal-token-required.png') });

// 2) 输错令牌 → 显示错误
await page.type('#token-input', 'wrong-token');
await page.click('#token-submit');
await new Promise((r) => setTimeout(r, 1500));

const errText = await page.$eval('#token-error', (el) => el.textContent.trim());
const stillOpen = await page.$eval('#token-mask', (el) => el.classList.contains('open'));
check('错误令牌被拒绝并显示错误信息', errText.length > 0, `err="${errText}"`);
check('错误令牌时输入框保持打开', stillOpen);

await page.screenshot({ path: resolve(OUT, '19-ops-portal-token-rejected.png') });

// 3) 输对令牌 → 关闭弹框，数据加载
await page.$eval('#token-input', (el) => { el.value = ''; });
await page.type('#token-input', TOKEN);
await page.click('#token-submit');
await new Promise((r) => setTimeout(r, 3000));

const closedAfterOk = await page.$eval('#token-mask', (el) => !el.classList.contains('open'));
check('正确令牌后输入框关闭', closedAfterOk);

const badge = await page.$eval('#proxy-text', (el) => el.textContent.trim());
check('后端状态显示在线', badge === '后端在线', `badge="${badge}"`);

const nodeMetric = await page.$eval('#m-nodes', (el) => el.textContent.trim());
check('概览页加载出节点数', nodeMetric !== '—' && nodeMetric !== '', `m-nodes="${nodeMetric}"`);

await page.screenshot({ path: resolve(OUT, '20-ops-portal-token-accepted.png') });

// 4) 刷新 → 令牌仍在（sessionStorage），不再弹框
await page.reload({ waitUntil: 'networkidle2', timeout: 30000 });
await new Promise((r) => setTimeout(r, 2500));

const maskAfterReload = await page.$eval('#token-mask', (el) => el.classList.contains('open'));
check('刷新后不再弹令牌框（sessionStorage 保留）', !maskAfterReload);

const badge2 = await page.$eval('#proxy-text', (el) => el.textContent.trim());
check('刷新后后端仍在线', badge2 === '后端在线', `badge="${badge2}"`);

await browser.close();

console.log('────────────────────────────────────────');
console.log(results.join('\n'));
console.log('────────────────────────────────────────');
console.log(`\n通过 ${pass} / 失败 ${fail}（共 ${pass + fail} 项）\n`);

process.exit(fail === 0 ? 0 : 1);
