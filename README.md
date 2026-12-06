# opshub

本地 Kubernetes 多集群实验环境（Kind + ArgoCD + 可观测栈）+ DevOps 平台设计文档。

> **主干为 `master`。`main` 已废弃**，其内容已合并进本分支。
>
> 本仓库曾长期存在两条**无共同祖先**的历史：`main` 是设计文档快照，`master` 是实际运行环境。
> 两条历史已于 2026-12-06 合并，合并方式、遗留问题与本轮修复记录见
> [`docs/评审测试报告.md`](docs/评审测试报告.md) 与 [`docs/评审问题清单.md`](docs/评审问题清单.md)。

## 仓库结构

```
opshub/
├── demo-app/                  # 示例应用（Python）+ GitOps 清单
├── ops-portal/                # 运维 Portal（Node.js 实现，当前在用）
├── monitoring/                # Prometheus / Loki / metrics-server 声明式配置
├── logging/                   # Alloy 日志采集配置
├── docs/                      # 架构图 + 评审测试报告 + 评审问题清单
├── devops-design/             # 平台设计文档与实施骨架
│   ├── INDEX.md               #   设计文档总入口
│   ├── 01-research/           #   调研报告
│   ├── 02-design/             #   架构设计 / 安全模型 / 容灾方案 / ADR
│   ├── 03-implementation/     #   实施骨架（kind/argocd/observability/iam/iac/...）
│   ├── 04-封版报告.md
│   └── 05-本地实施问题与解决记录.md
├── kind-env/ops-portal/        # Python 版 Portal 原型（历史参考，非可部署内容）
├── 使用手册.md                 # 运维手册
├── 可观测性与指标链路使用指南.md # 指标接入 / 验证 / 排障 / 告警规则（Prometheus · ServiceMonitor · Adapter · HPA · PrometheusRule）
├── 故障场景与响应手册.md        # 故障演练与响应手册
├── tools/verify/               # 仓库自检脚本（指标链路 / SLO 规则一致性）
├── tools/e2e/                  # 端到端截图与故障注入脚本
└── *.sh / *.ps1 / *.py        # 环境搭建、排障、文档生成脚本
```

### 已知冗余（已清理）

`kind-env/` 曾是 `main` 分支的环境快照目录，合并后与顶层扁平布局**重复**。
2026-12-06 已按评审清单 D1 的建议清理完毕：

- **删除**：11 个与顶层同名的重复文件（`deploy-helm.sh`、`kind-biz-prod.yaml`、
  `kind-env-start.bat`、`kind-ops-mgmt.yaml`、`proxy.py`、`README.md`、
  `reg_docker_svc.ps1`、`start-proxy.bat`、`values-gitlab-runner.yaml`、
  `values-prometheus.yaml`、`wsl_proxy.py`）+ 整份重复的 `kind-env/demo-app/`。
- **保留**：`kind-env/ops-portal/`（Python 版 Portal 原型，Node.js 版的前身，
  保留作为历史参考）。

> 清理时有一处需要留意：`kind-env/` 下的 `values-prometheus.yaml`、
> `kind-env-start.bat`、`start-proxy.bat` 三份副本**比顶层版本更新**——它们带有
> 「凭据已从仓库历史中清除，请自行获取」的说明（来自 `main` 分支的凭据清理提交），
> 而顶层版本在合并时丢了这段注释。这三段说明**已回填到顶层文件**后才删除副本，
> 避免丢失取用指引。

`kind-env/` 现在只剩 `ops-portal/` 一个子目录，是**历史参考**，不是可部署内容。

## 一键启动

```batch
双击 kind-env-start.bat
```

或管理员 CMD：

```cmd
.\kind-env-start.bat
```

### 启动流程

1. 检查 Docker Desktop daemon 是否就绪
2. 启动/注册 `com.docker.service`（如需）
3. 启动 Docker Desktop GUI（如未运行）
4. 检查 3 个 Kind 集群是否存在，不存在则创建
5. 合并所有集群 kubeconfig，切换到 ops-mgmt

> 注意：当前 `kind-env-start.bat` **只做 port-forward 与代理转发**，不创建集群、不安装组件。
> 集群创建与组件安装由顶层 `create-clusters.sh` / `deploy-*.sh` 等脚本承担。

## 集群信息

| 集群名 | 节点数 | 用途 | API Server |
|--------|--------|------|------------|
| ops-mgmt | 1 cp + 3 infra workers | 运维管理（ArgoCD） | localhost:6443 |
| biz-prod-regiona | 1 cp + 2 workers | 业务集群 A | localhost:6443 |
| biz-prod-regionb | 1 cp + 2 workers | 业务集群 B | localhost:6443 |

## kubectl 上下文切换

```bash
wsl -d Ubuntu kubectl config use-context kind-ops-mgmt
wsl -d Ubuntu kubectl config use-context kind-biz-prod-regiona
wsl -d Ubuntu kubectl config use-context kind-biz-prod-regionb

# 查看所有上下文
wsl -d Ubuntu kubectl config get-contexts
```

## 服务访问地址

| 服务 | 地址 | 凭证 |
|------|------|------|
| Grafana | http://localhost:30300 | admin / 见下方「凭据」 |
| ArgoCD | https://localhost:30080 | admin / 见下方「凭据」 |
| Prometheus | port-forward 到 `svc/prometheus-prometheus:9090` | — |
| Loki | port-forward 到 `svc/loki-gateway:3100` | — |

## 凭据

**本仓库历史中的明文密码已全部清除**，配置与脚本中统一替换为占位符
（`<ARGOCD_ADMIN_PASSWORD>`、`<GRAFANA_ADMIN_PASSWORD>`、`<GRAFANA_OAUTH_CLIENT_SECRET>`、
`<HARBOR_ADMIN_PASSWORD>`、`<PAGERDUTY_ROUTING_KEY>`、`<MINIO_ACCESS_KEY>`、`<MINIO_SECRET_KEY>`）。

获取方式：

```bash
# ArgoCD 初始 admin 密码
wsl -d Ubuntu kubectl --context kind-ops-mgmt -n argocd \
  get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

```powershell
# Grafana：安装时注入，不要写回 values 文件
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack `
  --namespace monitoring --create-namespace `
  --values values-prometheus.yaml `
  --set grafana.adminPassword='<你的密码>'
```

由于这些密码曾以明文提交并推送到 GitHub，**请视为已泄露并全部轮换**；
历史清除只解决仓库内的残留，不影响已泄露事实。

## 环境已安装组件

- **kube-prometheus-stack**（Prometheus + Alertmanager + Grafana）
- **prometheus-adapter**（提供 `custom.metrics.k8s.io`，HPA 的 `type: Pods` 自定义指标靠它；kube-prometheus-stack 自 v57.0.0 起不再内置）
- **Loki**（日志聚合）
- **Sealed Secrets**（密码管理）
- **ArgoCD**（已在 argocd namespace）
- **metrics-server**（HPA / ArgoCD 健康状态依赖）

## 工具版本

版本信息**分散且不一致**，本表不再给出单一结论，请以实际配置为准：

- 顶层 `kind-*.yaml` **未固定节点镜像**，实际 K8s 版本取决于本机 kind 的默认值。
- `devops-design/03-implementation/kind/clusters/*.yaml` 固定 `kindest/node:v1.30.0`。
- `devops-design/05-本地实施问题与解决记录.md` 记录曾验证通过的是 K8s v1.30.0 + kind v0.24.0 + helm v3.16.4。
- 历史提交 `07eac16` 的说明中写的是 K8s v1.31.0。

差异原因与待办见 `docs/评审问题清单.md`。

## 重建单个集群

```bash
# 删除
wsl -d Ubuntu kind delete cluster --name ops-mgmt

# 重建（使用配置）
wsl -d Ubuntu kind create cluster --name ops-mgmt --config kind-ops-mgmt.yaml
```

## 重建 ArgoCD

```bash
wsl -d Ubuntu kubectl delete namespace argocd --grace-period=0
wsl -d Ubuntu kubectl create namespace argocd
wsl -d Ubuntu kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
wsl -d Ubuntu kubectl patch svc argocd-server -n argocd --type=merge -p '{"spec":{"type":"NodePort"}}'
```

## 设计文档

设计文档总入口：[`devops-design/INDEX.md`](devops-design/INDEX.md)

> `devops-design/INDEX.md` 中列出的部分路径与实际文件不符（合并前已存在），
> 修正清单见 `docs/评审问题清单.md`。
