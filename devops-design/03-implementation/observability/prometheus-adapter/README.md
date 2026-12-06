# prometheus-adapter（独立 Helm release）

为 HPA 的 `type: Pods` 自定义指标提供 `custom.metrics.k8s.io` API。

## 为什么要独立部署

`kube-prometheus-stack` 从 **v57.0.0** 起移除了 `prometheus-adapter` 子 chart。
本仓库使用的 91.7.0 的 `Chart.yaml` dependencies 里已经没有它：

```
$ tar xzf kube-prometheus-stack-91.7.0.tgz -O kube-prometheus-stack/Chart.yaml | sed -n '/dependencies:/,$p'
dependencies:
- condition: crds.enabled            name: crds
- condition: kubeStateMetrics.enabled name: kube-state-metrics
- condition: nodeExporter.enabled     name: prometheus-node-exporter
- condition: grafana.enabled          name: grafana
- condition: windowsMonitoring.enabled name: prometheus-windows-exporter
```

也就是说：**光装 kube-prometheus-stack，`custom.metrics.k8s.io` 这个 API 组不会存在**，
依赖自定义指标的 HPA 会一直报 `unable to get metric`。

`metrics-server` 解决不了这个问题——它只提供 `metrics.k8s.io`（CPU/内存等资源指标），
HPA 的 `type: Resource` 用的是它，`type: Pods` 用的是 `custom.metrics.k8s.io`。

## 安装

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm upgrade --install prometheus-adapter prometheus-community/prometheus-adapter \
  -n monitoring --create-namespace \
  -f devops-design/03-implementation/observability/prometheus-adapter/values.yaml \
  --wait --timeout 240s
```

## 验证

```bash
# 1. APIService 已注册且可用
kubectl get apiservice v1beta1.custom.metrics.k8s.io

# 2. adapter Pod 正常
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus-adapter

# 3. 自定义指标可查（需要目标应用先被 Prometheus 采集到）
kubectl get --raw \
  "/apis/custom.metrics.k8s.io/v1beta1/namespaces/app-checkout/pods/*/http_requests_in_flight"

# 4. HPA 读到了指标（TARGETS 列出现 http_requests_in_flight 而不是 <unknown>）
kubectl -n app-checkout describe hpa checkout-api
```

## 指标规则

`values.yaml` 的 `rules.custom` 目前只暴露一条：

| 自定义指标 | 底层 Prometheus 指标 | 类型 | 用途 |
|---|---|---|---|
| `http_requests_in_flight` | `http_requests_in_flight` | gauge | checkout-api 的 HPA（`type: Pods`） |

指标由 checkout-api 通过 OTel SDK 的 Prometheus exporter 导出，
`http_requests_in_flight` 在代码里是 `Int64UpDownCounter`，导出后是 **gauge**，
所以查询用 `sum()` 而不是 `rate()`。

新增业务指标时按同样模式加一条 `rules.custom`：
`seriesQuery` 里必须带 `namespace!=""` 和 `pod!=""`（这两个标签由 Prometheus 服务发现打上），
`resources.overrides` 里声明 `namespace`/`pod` 资源，HPA 才能按 Pod 维度取到值。
