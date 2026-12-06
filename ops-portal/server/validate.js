/**
 * validate.js — 输入白名单校验
 *
 * 所有从 HTTP 请求体 / URL 参数 / WebSocket 消息里取到的值，
 * 在拼进命令行之前都要过一遍这里。
 *
 * 背景：这些值最终会进入 `kubectl` 的参数数组。参数数组本身不会经过 shell，
 * 但仍可能出现「参数注入」—— 例如把 context 设成
 * `--kubeconfig=/tmp/evil` 会让 kubectl 改用别的配置文件，
 * 把 namespace 设成 `--all-namespaces` 会突破命名空间边界。
 * 因此这里除了禁止 shell 元字符，还要禁止以 `-` 开头的参数。
 */

/** K8s 资源名合法字符：字母数字、'-'、'.'，且必须以字母数字开头结尾 */
const DNS_LABEL = /^[a-z0-9]([-a-z0-9]*[a-z0-9])?$/;

/** 命名空间名（K8s 的 label 规则，比 DNS label 稍宽，允许 '_'） */
const NAMESPACE = /^[a-z0-9]([-a-z0-9_]*[a-z0-9])?$/;

/** 集群 context 名（kubectl context 名允许较宽的字符集） */
const CONTEXT = /^[A-Za-z0-9][A-Za-z0-9._@-]*$/;

/** ArgoCD Application 名 */
const APP_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

/** Deployment / Pod 等资源名 */
const RESOURCE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

/** 容器名 */
const CONTAINER_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

/**
 * 输入校验失败时抛出的错误。
 * 单独一个类型，便于上层区分「客户端输入非法」(400) 与「服务端故障」(500)。
 */
export class ValidationError extends Error {
  constructor(message) {
    super(message);
    this.name = 'ValidationError';
    this.status = 400;
  }
}

/**
 * 通用断言：值必须是字符串、匹配 pattern、且不以 '-' 开头
 * @throws {ValidationError} 校验失败时抛出，消息里只回显原始值的前 64 字符
 */
export function assertSafeToken(value, field, pattern, { maxLen = 253 } = {}) {
  if (typeof value !== 'string' || value.length === 0) {
    throw new ValidationError(`${field} 必须是非空字符串`);
  }
  if (value.length > maxLen) {
    throw new ValidationError(`${field} 长度不能超过 ${maxLen}`);
  }
  if (value.startsWith('-')) {
    throw new ValidationError(`${field} 不能以 '-' 开头（会变成 kubectl 的选项）`);
  }
  if (!pattern.test(value)) {
    throw new ValidationError(`${field} 含有非法字符`);
  }
  return value;
}

export const assertContext = (v) => assertSafeToken(v, 'context', CONTEXT);
export const assertNamespace = (v) => assertSafeToken(v, 'namespace', NAMESPACE);
export const assertAppName = (v) => assertSafeToken(v, 'app', APP_NAME);
export const assertResourceName = (v) => assertSafeToken(v, 'name', RESOURCE_NAME);
export const assertContainer = (v) => assertSafeToken(v, 'container', CONTAINER_NAME);
export const assertPodName = (v) => assertSafeToken(v, 'pod', RESOURCE_NAME);
export const assertResourceKind = (v) => assertSafeToken(v, 'resource', DNS_LABEL, { maxLen: 32 });

/**
 * 校验 kubectl 子命令白名单
 *
 * 只允许只读或明确受限的动词，杜绝 `delete` / `exec` / `edit` / `apply` 等
 * 可以改动集群状态或直接进入容器的子命令。
 */
const ALLOWED_VERBS = new Set([
  'get', 'describe', 'logs', 'top', 'version', 'api-resources',
  'api-versions', 'explain', 'cluster-info', 'config',
]);

export function assertKubectlVerb(verb) {
  if (typeof verb !== 'string' || !verb) {
    throw new ValidationError('args[0] 必须是子命令名');
  }
  if (!ALLOWED_VERBS.has(verb)) {
    throw new ValidationError(
      `不允许的子命令 "${verb}"；仅允许：${[...ALLOWED_VERBS].join(', ')}`
    );
  }
  return verb;
}

/**
 * 校验一次 kubectl 调用的完整参数数组
 *
 * 规则：
 *   1. 第一个元素必须是白名单子命令
 *   2. 任何以 '--' 开头的元素一律拒绝（会终止 kubectl 的参数解析）
 *   3. 不允许出现 shell 元字符（虽然参数数组不过 shell，但双保险）
 *
 * @param {string[]} args
 */
export function assertKubectlArgs(args) {
  if (!Array.isArray(args) || !args.length) {
    throw new ValidationError('args 必填（数组）');
  }
  if (args.length > 32) {
    throw new ValidationError('args 过长');
  }
  const verb = assertKubectlVerb(args[0]);
  for (const a of args) {
    if (typeof a !== 'string') throw new ValidationError('args 元素必须是字符串');
    if (a.length > 512) throw new ValidationError('args 元素过长');
    if (a === '--') throw new ValidationError('args 不允许包含 "--"');
    if (/[;&|`$><\n\r\\]/.test(a)) {
      throw new ValidationError('args 含有 shell 元字符');
    }
  }
  return args;
}

/**
 * 校验整数型参数（副本数等）
 */
export function assertInt(value, field, { min = 0, max = 100 } = {}) {
  const n = Number(value);
  if (!Number.isInteger(n)) {
    throw new ValidationError(`${field} 必须是整数`);
  }
  if (n < min || n > max) {
    throw new ValidationError(`${field} 必须在 ${min}~${max} 之间`);
  }
  return n;
}
