/**
 * 全局配置
 */
export const CONFIG = {
  // HTTP API 端口
  httpPort: Number(process.env.OPS_PORT || 8099),
  // WebSocket 终端端口
  wsPort: Number(process.env.OPS_WS_PORT || 8098),

  // 监听地址：默认只绑 127.0.0.1，不暴露到局域网/公网。
  // 需要对外提供服务时显式设置 OPS_HOST=0.0.0.0（务必同时配置 OPS_TOKEN）。
  host: process.env.OPS_HOST || '127.0.0.1',

  // 允许的跨源 Origin 白名单（逗号分隔）。默认空 = 不允许任何跨源调用。
  // 同源访问（浏览器直接打开本服务）不受此限制。
  allowedOrigins: (process.env.OPS_ALLOWED_ORIGINS || '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean),

  // 交互式终端开关：等价于「在任意 Pod 里拿到 root shell」，默认关闭。
  // 需要时用 OPS_ENABLE_TERMINAL=1 开启。
  enableTerminal: process.env.OPS_ENABLE_TERMINAL === '1',

  // WSL 发行版名
  wslDistro: process.env.WSL_DISTRO || 'Ubuntu',

  // 目标集群 context
  clusters: {
    ops: 'kind-ops-mgmt',
    regionA: 'kind-biz-prod-regiona',
    regionB: 'kind-biz-prod-regionb',
  },

  // 集群内部服务 → 宿主机 NodePort 直连地址
  // 全部走 NodePort，不再依赖 kubectl port-forward
  endpoints: {
    prometheus: process.env.PROM_URL || 'http://localhost:30090',
    loki: process.env.LOKI_URL || 'http://localhost:30212',
    alertmanager: process.env.ALERTMANAGER_URL || 'http://localhost:30093',
    grafana: process.env.GRAFANA_URL || 'http://localhost:30300',
    argocd: process.env.ARGOCD_URL || 'http://localhost:31773',
  },

  // 常用命名空间
  commonNamespaces: [
    'default',
    'monitoring',
    'argocd',
    'demo-app',
    'gitlab-runner',
    'kube-system',
  ],

  // 单条命令超时（毫秒）
  cmdTimeout: Number(process.env.CMD_TIMEOUT || 30000),
};

/** 集群 context 列表（顺序与前端展示一致） */
export const CLUSTER_LIST = [
  { key: 'ops', name: 'ops-mgmt', role: '管理集群', context: CONFIG.clusters.ops },
  { key: 'regionA', name: 'biz-prod-regiona', role: '生产集群 A', context: CONFIG.clusters.regionA },
  { key: 'regionB', name: 'biz-prod-regionb', role: '生产集群 B', context: CONFIG.clusters.regionB },
];
