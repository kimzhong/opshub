# OpsHub 项目索引

> 完整目录结构 + 文件清单 + 用途说明
> 顶层入口，从这里可以快速跳到任意子模块

---

## ⚠️ 实施状态总览（2026-12-06）

`03-implementation/` 下的内容并非全部可用。评审后按清单 D4 的决定，
以下四块被**明确标注为「设计草案 · 未验证」**——它们各自的结构性错误见
[`docs/评审问题清单.md`](../docs/评审问题清单.md) 对应条目，**请勿直接部署**：

| 模块 | 状态 | 清单条目 |
|------|------|---------|
| `03-implementation/argocd/` | 🔵 设计草案 · 未验证 | P0-7 |
| `03-implementation/registry/kyverno/` | 🔵 设计草案 · 未验证 | P0-4 |
| `03-implementation/observability/alertmanager/` | 🔵 设计草案 · 未验证 | P0-5 |
| `03-implementation/iac/crossplane/` | 🔵 设计草案 · 未验证 | P0-6 |

每个模块的文件头部都带有同样的警示注释块。**仓库中实际运行并通过实测的**是：

| 模块 | 实测结论 |
|------|---------|
| `03-implementation/kind/` | ✅ 3 集群 10 节点全部 Ready |
| `03-implementation/app/checkout-api/` | ✅ overlay 构建通过（2/2）+ 渲染断言通过 |
| `03-implementation/observability/prometheus/` | ✅ demo-app / alloy 指标采集正常 |
| 顶层 `demo-app/` | ✅ 6 条告警规则加载成功，故障注入 → firing → 自动恢复全链路通过 |
| 顶层 `ops-portal/` | ✅ 8 个功能页 + 15 个 API 全部可用 |

实测证据（含 17 张真实 UI 截图）见 [`docs/端到端测试报告.md`](../docs/端到端测试报告.md)。

---

## 顶层目录

```
devops-design/
├── INDEX.md                     # 本文件
├── README.md                    # 项目总览（从这里开始）
├── 01-research/                 # 阶段 1：调研
├── 02-design/                   # 阶段 2：架构设计
├── 03-implementation/           # 阶段 3：实施代码
├── 04-封版报告.md                # 阶段 4：封版总结
└── 05-本地实施问题与解决记录.md     # 阶段 5：本地落地记录
```

> 评审相关的文档在仓库根目录的 `docs/` 下：
> [`docs/评审测试报告.md`](../docs/评审测试报告.md) · [`docs/评审问题清单.md`](../docs/评审问题清单.md)

---

## 阶段 1：调研（`01-research/`）

| 文件 | 用途 |
|---|---|
| `01-调研报告.md` | 11 个技术域选型 + 风险清单 |

11 个技术域：
1. 多集群管理
2. 容器镜像仓库
3. GitOps / CD
4. 可观测（Metrics/Logs/Traces）
5. 告警（SLO / Burn Rate）
6. IAM（OIDC / SSO）
7. 镜像签名 + 准入
8. 灾备（Velero / 跨区复制）
9. 混沌工程
10. IaC（Terraform / Crossplane）
11. 网络（Submariner / Service Mesh）

---

## 阶段 2：架构设计（`02-design/`）

| 文件 | 大小 | 用途 |
|---|---|---|
| `02-架构设计.md` | 25KB | 主架构 + 4 个 Mermaid 图（已转飞书画板 9 张）|
| `02-ADR.md` | 16KB | 11 个关键决策（含被否决方案）|
| `02-安全模型.md` | 14KB | 零信任 + IAM + RBAC + 加密 + 审计 |
| `02-容灾方案.md` | 16KB | 分层 RPO/RTO + 备份 + 复制 + 切换 + 演练 |

---

## 阶段 3：实施（`03-implementation/`）

### 3.1 kind 多集群（`kind/`）

| 文件 | 用途 |
|---|---|
| `clusters/ops-mgmt.yaml` | 1 control-plane + 2 worker，平台管理集群 |
| `clusters/biz-prod-regiona.yaml` | 业务集群 region A |
| `clusters/biz-prod-regionb.yaml` | 业务集群 region B |
| `create-clusters.ps1` | 一键创建（PS5.1 兼容）|
| `delete-clusters.ps1` | 一键销毁 |
| `README.md` | 多集群说明 |

### 3.2 ArgoCD（`argocd/`）

| 文件 | 用途 |
|---|---|
| `install-argocd.ps1` | 部署 ArgoCD + port-forward |
| `projects/platform.yaml` | AppProject（平台组件，多集群隔离） |
| `projects/biz-app.yaml` | AppProject（业务应用） |
| `apps/root-app.yaml` | App of Apps 入口 |
| `apps/platform-apps.yaml` | 平台组件 ApplicationSet（list generator） |
| `apps/biz-cluster-apps.yaml` | 业务应用 ApplicationSet |

> ⚠️ **本目录（`argocd/`）是设计草案 · 未验证**：`apps/root-app.yaml` 的 repoURL 指向
> **不存在的仓库**，path 也与实际路径不符；`apps/platform-apps.yaml` 给 11 个 Helm chart 配的
> `valueFiles` 无法引用 git 仓库文件；`projects/platform.yaml` 的 sourceRepos 缺 4 个 chart 仓库，
> 且 cluster/namespace 白名单全是 `*`，与「多集群隔离」的设计声称矛盾。
> 详见 [`docs/评审问题清单.md`](../docs/评审问题清单.md) P0-7。
> 仓库中**实际可用**的 ArgoCD 清单是顶层 `demo-app/argocd/app.yaml`（已实测 Healthy + Synced）。

### 3.3 可观测（`observability/`）

| 子目录 | 内容 |
|---|---|
| `prometheus/` | kube-prometheus-stack values + SLO 规则 |
| `prometheus-adapter/` | **prometheus-adapter 独立 Helm release**（提供 `custom.metrics.k8s.io`，HPA 的 `type: Pods` 依赖它）|
| `loki/` | Loki values + 标签路由 |
| `tempo/` | Tempo values + 接收配置 |
| `mimir/` | Mimir values（长期指标）|
| `otel-collector/` | OpenTelemetry Collector DaemonSet |
| `alertmanager/` | 路由配置 + Slack/PagerDuty 集成 |

> ✅ `prometheus-adapter/` 是**已实测可用**的模块。kube-prometheus-stack 从 v57.0.0 起不再内置
> prometheus-adapter 子 chart，本仓库用的 91.7.0 也没有 —— `custom.metrics.k8s.io` 必须独立部署。
> 详见 [`prometheus-adapter/README.md`](03-implementation/observability/prometheus-adapter/README.md)。

> ⚠️ `alertmanager/alertmanager.yaml` 是**设计草案 · 未验证**：它是裸 Alertmanager 配置
> （无 `apiVersion`/`kind`），`kubectl apply` 必然失败，且仓库里没有把它转成 Secret 的 wiring。
> 详见 [`docs/评审问题清单.md`](../docs/评审问题清单.md) P0-5。

### 3.4 IAM（`iam/`）

| 文件 | 用途 |
|---|---|
| `iam/keycloak/realm-k8s.json` | Keycloak 域导出（用户/组/客户端）|
| `iam/dex/values.yaml` | Dex OIDC 代理配置 |
| `iam/dex/k8s-apiserver-config.yaml` | K8s API Server OIDC 接入 |

### 3.5 镜像供应链（`registry/`）

| 子目录 | 内容 |
|---|---|
| `harbor/` | 自管 Harbor values |
| `cosign/setup-cosign.ps1` | Cosign 密钥生成 + K8s secret 部署 |
| `kyverno/` | verifyImage + disallowPrivileged 策略 |

> ⚠️ `kyverno/` 是**设计草案 · 未验证**：`verify-image-signature.yaml` 的公钥是非法 PEM
> （PEM 块里塞了注释），叠加 `Enforce` + `background: false` 会**拒绝所有非排除命名空间的新 Pod**；
> `disallow-privileged.yaml` 里的 Enforce 策略与仓库自有 demo-app 缺失 securityContext 的现状冲突。
> 详见 [`docs/评审问题清单.md`](../docs/评审问题清单.md) P0-4。

### 3.6 灾备（`backup/`）

| 文件 | 用途 |
|---|---|
| `velero/values.yaml` | Velero + S3 后端配置 |
| `velero/schedules.yaml` | 定时备份（每日 + 每周）|
| `velero/restore-script.sh` | 备份可恢复性自动验证 |

### 3.7 混沌（`chaos/`）

| 文件 | 用途 |
|---|---|
| `chaos-mesh/values.yaml` | Chaos Mesh Helm 配置 |
| `experiments/pod-kill.yaml` | Pod 失败实验 |
| `experiments/network-latency.yaml` | 网络分区实验 |

### 3.8 示范应用（`app/checkout-api/`）

| 路径 | 内容 |
|---|---|
| `cmd/main.go` | Go HTTP 服务 + OTel 埋点 |
| `internal/handlers/` | checkout API handler |
| `internal/observability/` | OTel tracer / meter 配置 |
| `deploy/base/` | Deployment + Service + ConfigMap + HPA + NetworkPolicy |
| `deploy/overlays/{staging,prod}/` | Kustomize 环境差异化（副本数/资源/故障注入 env）|

> ⚠️ `deploy/base/` 缺 `kustomization.yaml`，两个 overlay 目前构建失败，
> 详见 [`docs/评审问题清单.md`](../docs/评审问题清单.md) P0-3。

### 3.9 IaC（`iac/`）

```
iac/
├── README.md
├── terraform/
│   ├── main.tf                   # AWS + VPC + EKS + RDS + S3
│   ├── variables.tf              # 8 个变量
│   └── README.md
└── crossplane/
    ├── providers.yaml            # 7 个 Provider + AWS 凭据
    ├── compositions/
    │   ├── postgres.yaml         # XPostgresDatabase → RDS
    │   ├── redis.yaml            # XRedisCluster → ElastiCache
    │   ├── rabbitmq.yaml         # XRabbitMQCluster → Amazon MQ
    │   └── s3-bucket.yaml        # XBucket → S3 + KMS + 公开锁
    └── README.md
```

> ⚠️ **`crossplane/` 是设计草案 · 未验证**：4 个 Composition 都有结构性错误（内联 PatchSet、
> 不存在的 `spec.status`、字面量占位符不会替换、`BucketReplication` 缺 `destination`），
> 且**都没有 `providerConfigRef`** → 全部会因无凭据而失败。
> 详见 [`docs/评审问题清单.md`](../docs/评审问题清单.md) P0-6。

### 3.10 故障注入（`scripts/`）

| 脚本 | 用途 |
|---|---|
| `inject-pod-failure.ps1` | 杀一个 pod + 观察告警 |
| `inject-slo-burn.ps1` | 2min 高错误率 + SLO 告警 |
| `simulate-region-failure.ps1` | 删 region A 集群 + 跨区切换 |
| `dr-drill/monthly-dr-drill.ps1` | 月度全流程演练 + 报告 |
| `onboarding/onboard-new-cluster.ps1` | 新集群接入 helper |

### 3.11 飞书画板（`whiteboards/`）

| 文件 | 用途 |
|---|---|
| `tokens.json` | 9 个飞书画板 token + 标题索引 |

### 3.12 文档（`docs/`）

| 文件 | 用途 |
|---|---|
| `部署与运维手册.md` | 5 分钟启动 + 部署步骤 + 运维要点 |
| `测试报告.md` | 4 维度验证（语法/结构/逻辑/集成）|

---

## 阶段 4：封版（`04-封版报告.md`）

封版总结：所有交付物清单 + 验证状态 + 飞书沉淀位置 + 后续可优化项。

---

## 关键统计

- 阶段 1：1 份调研（11 域）
- 阶段 2：4 份架构（72KB，11 个 ADR）
- 阶段 3：63 个实施文件 + 9 个 PS1 + 7 个 IaC + 1 个 Go 应用
- 飞书：8 份文档 + 9 张画板
- 验证（2026-12-06 复测）：YAML 68/68 + JSON 6/6 + Go build/vet/gofmt 通过 + PS1 18/18 + Bash 43/43 + Node 8/8 + Python 13/13 + Terraform 变量 0 重复 + 凭据扫描 0 命中
- 未通过项与全部遗留问题（26 项）：[`docs/评审问题清单.md`](../docs/评审问题清单.md)
- 运行时验证（集群 / Helm / ArgoCD 实际同步）本轮未做，原因见 [`docs/评审测试报告.md`](../docs/评审测试报告.md) §6

---

## 飞书入口

| 文档 | doc_id | 链接 |
|---|---|---|
| 项目总览 | GAbSdK4syoz8mrxX221cpRttn2e | https://my.feishu.cn/docx/GAbSdK4syoz8mrxX221cpRttn2e |
| 01-调研 | ZBkGdQkZQoWUj2xQWMQcGnyWnOd | https://my.feishu.cn/docx/ZBkGdQkZQoWUj2xQWMQcGnyWnOd |
| 02-架构 | TAsHdCyLGony1GxQxs5cjXgwnic | https://my.feishu.cn/docx/TAsHdCyLGony1GxQxs5cjXgwnic |
| 02-ADR | HPIkdEUtno95bVxJsxQcH4vBnkb | https://my.feishu.cn/docx/HPIkdEUtno95bVxJsxQcH4vBnkb |
| 02-安全 | A2fvdKm8momqUBxwSRKcBuuRnmd | https://my.feishu.cn/docx/A2fvdKm8momqUBxwSRKcBuuRnmd |
| 02-容灾 | Dx30dve6UoS56SxkilwciYNZnxb | https://my.feishu.cn/docx/Dx30dve6UoS56SxkilwciYNZnxb |
| 03-部署 | Hdgmdge3voOsH3xISkucDhVTnZg | https://my.feishu.cn/docx/Hdgmdge3voOsH3xISkucDhVTnZg |
| 测试报告 | WGdWdOf2PoCawJx9tsgcx1rbnTh | https://my.feishu.cn/docx/WGdWdOf2PoCawJx9tsgcx1rbnTh |
