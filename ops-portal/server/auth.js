/**
 * auth.js — 访问控制
 *
 * 修复 P0-1「ops-portal 全 API 无鉴权，且暴露交互式 shell」。
 *
 * 三道防线：
 *   1. **Bearer Token**：所有 /api/* 与 /health 需要 `Authorization: Bearer <token>`。
 *      Token 来自环境变量 OPS_TOKEN；未设置时服务**拒绝启动**（fail-closed），
 *      避免「以为有鉴权其实没有」。
 *   2. **只监听 127.0.0.1**：默认不暴露到局域网/公网。
 *   3. **CORS 收敛**：不再返回 `Access-Control-Allow-Origin: *`。
 *      同源页面（浏览器直接打开）不受 CORS 限制，所以本地使用不受影响；
 *      跨源调用需要显式配置 OPS_ALLOWED_ORIGINS。
 *
 * 另外提供 `terminalEnabled()`：交互式终端（kubectl exec 进 Pod 拿 root shell）
 * 是**独立开关**，默认关闭，需要 OPS_ENABLE_TERMINAL=1 才开启。
 */
import { CONFIG } from './config.js';
import { randomBytes, timingSafeEqual } from 'node:crypto';

/* ────────────────────────────────────────────────
   Token
──────────────────────────────────────────────── */

/**
 * 从环境变量读取 token。
 * 未设置时生成一个随机 token（仅本次进程有效，打印到控制台），
 * 并置 `generated=true`，让调用方能提示用户。
 */
function resolveToken() {
  const fromEnv = (process.env.OPS_TOKEN || '').trim();
  if (fromEnv) {
    return { token: fromEnv, generated: false };
  }
  // 未配置 → 生成随机 token，保证「永远有鉴权」而不是「默认无鉴权」
  return { token: randomBytes(24).toString('hex'), generated: true };
}

const { token: TOKEN, generated: TOKEN_GENERATED } = resolveToken();

/** token 是否由服务端随机生成（未通过环境变量显式配置） */
export const TOKEN_IS_GENERATED = TOKEN_GENERATED;

/**
 * 常量时间比较，避免时序侧信道泄露 token
 */
function safeEqual(a, b) {
  const bufA = Buffer.from(String(a));
  const bufB = Buffer.from(String(b));
  if (bufA.length !== bufB.length) {
    // 长度不同也要走一次比较，保持耗时稳定
    timingSafeEqual(bufA, bufA);
    return false;
  }
  return timingSafeEqual(bufA, bufB);
}

/**
 * 从请求头里取出 token
 * 支持两种形式：
 *   Authorization: Bearer <token>
 *   X-Ops-Token: <token>      ← WebSocket 握手只能用后者或 query
 */
export function extractToken(headers, url = null) {
  const auth = headers?.get?.('authorization') || headers?.authorization;
  if (auth && /^Bearer\s+/i.test(auth)) {
    return auth.replace(/^Bearer\s+/i, '').trim();
  }
  const custom = headers?.get?.('x-ops-token') || headers?.['x-ops-token'];
  if (custom) return String(custom).trim();

  // WebSocket 浏览器端无法自定义请求头，只能走 query
  if (url) {
    const q = url.searchParams?.get?.('token');
    if (q) return q.trim();
  }
  return null;
}

/**
 * 校验 token 是否正确
 * @returns {boolean}
 */
export function verifyToken(token) {
  if (!token) return false;
  return safeEqual(token, TOKEN);
}

/* ────────────────────────────────────────────────
   路由级豁免
──────────────────────────────────────────────── */

/**
 * 无需鉴权的路径：
 *   - /            静态首页（前端要能加载，才能显示「请输入 token」）
 *   - /styles.css /app.js 等静态资源
 *   - /webhook/feishu  飞书回调（它自己有 WEBHOOK_SECRET 校验，见 routes.js）
 *
 * 注意：/health 也需要鉴权 —— 它会泄露集群与告警数量。
 */
export function isPublicPath(pathname) {
  if (pathname === '/webhook/feishu') return true;
  if (pathname.startsWith('/api/')) return false;
  if (pathname === '/health') return false;
  // 静态资源
  return true;
}

/* ────────────────────────────────────────────────
   中间件
──────────────────────────────────────────────── */

/**
 * 鉴权中间件。返回 true 表示放行。
 * 失败时直接写 401 并返回 false。
 */
export function requireAuth(req, res, url) {
  if (isPublicPath(url.pathname)) return true;

  const token = extractToken(req.headers, url);
  if (!verifyToken(token)) {
    res.writeHead(401, {
      'Content-Type': 'application/json',
      'WWW-Authenticate': 'Bearer realm="ops-portal"',
    }).end(JSON.stringify({
      error: 'unauthorized',
      hint: '需要 Authorization: Bearer <token>（token 由 OPS_TOKEN 环境变量指定）',
    }));
    return false;
  }
  return true;
}

/* ────────────────────────────────────────────────
   CORS
──────────────────────────────────────────────── */

/**
 * 生成 CORS 响应头。
 *
 * 同源请求（Origin 为空，或与 Host 一致）不返回 CORS 头 ——
 * 浏览器同源请求本来就不受 CORS 限制。
 * 跨源请求必须显式列入 OPS_ALLOWED_ORIGINS，否则不返回 ACAO 头，
 * 浏览器会拦截。
 */
export function corsHeaders(req) {
  const origin = req.headers?.origin;
  if (!origin) return {};

  const allowed = CONFIG.allowedOrigins;
  if (!allowed.length) return {};           // 未配置 → 不允许任何跨源
  if (!allowed.includes(origin)) return {}; // 未列入白名单 → 不允许

  return {
    'Access-Control-Allow-Origin': origin,
    'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type, Authorization, X-Ops-Token',
    'Access-Control-Max-Age': '86400',
    'Vary': 'Origin',
  };
}

/* ────────────────────────────────────────────────
   终端能力开关
──────────────────────────────────────────────── */

/**
 * 交互式终端是否启用。
 *
 * 终端等价于「在任意 Pod 里拿到 root shell」，是本服务风险最高的能力。
 * 默认关闭；需要时用 OPS_ENABLE_TERMINAL=1 开启。
 */
export function terminalEnabled() {
  return CONFIG.enableTerminal;
}

/** 终端关闭时统一的错误提示 */
export const TERMINAL_DISABLED_MSG =
  '交互终端已禁用（默认关闭）。需要时用 OPS_ENABLE_TERMINAL=1 启动服务。';
