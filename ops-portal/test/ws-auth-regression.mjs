/**
 * WebSocket 终端鉴权回归测试
 *
 * 验证：
 *   1. 无 token 握手 → 被拒
 *   2. 错误 token 握手 → 被拒
 *   3. 正确 token 握手 → 成功
 *   4. 终端关闭时，即使 token 正确也拒绝
 *
 * 运行：node ops-portal/test/ws-auth-regression.mjs
 */
import { WebSocket } from 'ws';

const BASE = process.env.OPS_BASE || 'http://127.0.0.1:8099';
const TOKEN = process.env.OPS_TOKEN || 'test-token-1234567890';
const WS_URL = BASE.replace(/^http/, 'ws') + '/ws/term';

let pass = 0, fail = 0;
const results = [];

function check(name, cond, detail = '') {
  if (cond) { pass++; results.push(`  PASS  ${name}`); }
  else { fail++; results.push(`  FAIL  ${name}${detail ? '  → ' + detail : ''}`); }
}

/**
 * 尝试握手，返回 { ok, status, reason }
 */
function tryHandshake(query = '') {
  return new Promise((resolve) => {
    const ws = new WebSocket(`${WS_URL}${query}`);
    const timer = setTimeout(() => {
      try { ws.terminate(); } catch { /* noop */ }
      resolve({ ok: false, status: 0, reason: 'timeout' });
    }, 5000);

    ws.on('open', () => {
      clearTimeout(timer);
      ws.close();
      resolve({ ok: true, status: 101, reason: '' });
    });
    ws.on('unexpected-response', (_req, res) => {
      clearTimeout(timer);
      ws.terminate();
      resolve({ ok: false, status: res.statusCode, reason: res.statusMessage || '' });
    });
    ws.on('error', (e) => {
      clearTimeout(timer);
      resolve({ ok: false, status: 0, reason: e.message });
    });
  });
}

console.log(`\n=== WebSocket 终端鉴权回归测试 (${WS_URL}) ===\n`);

const terminalOn = process.env.OPS_ENABLE_TERMINAL === '1';
console.log(`终端开关: ${terminalOn ? '开启' : '关闭'}\n`);

// 1) 无 token
const noTok = await tryHandshake('');
check('无 token 握手被拒', !noTok.ok, `status=${noTok.status}`);

// 2) 错误 token
const badTok = await tryHandshake('?token=wrong-token');
check('错误 token 握手被拒', !badTok.ok, `status=${badTok.status}`);

// 3) 正确 token
const goodTok = await tryHandshake(`?token=${encodeURIComponent(TOKEN)}`);
if (terminalOn) {
  check('正确 token 握手成功', goodTok.ok, `status=${goodTok.status} ${goodTok.reason}`);
} else {
  check('终端关闭时正确 token 也被拒（403）',
    !goodTok.ok && goodTok.status === 403,
    `status=${goodTok.status}`);
}

console.log('\n────────────────────────────────────────');
console.log(results.join('\n'));
console.log('────────────────────────────────────────');
console.log(`\n通过 ${pass} / 失败 ${fail}（共 ${pass + fail} 项）\n`);

process.exit(fail === 0 ? 0 : 1);
