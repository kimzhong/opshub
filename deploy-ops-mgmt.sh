#!/bin/bash
# ops-mgmt 集群组件部署
set -e
export PATH=/usr/local/bin:$PATH
CTX=kind-ops-mgmt
K=kubectl
$K config use-context $CTX >/dev/null

echo "=== 添加 Helm 仓库 ==="
$K -n $CTX --context $CTX >/dev/null 2>&1 || true
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>&1 | tail -1
helm repo add argo https://argoproj.github.io/argo-helm 2>&1 | tail -1
helm repo add bitnami https://charts.bitnami.com/bitnami 2>&1 | tail -1
helm repo update 2>&1 | tail -2
echo "OK"

echo
echo "=== 1/6  Sealed Secrets ==="
helm upgrade --install sealed-secrets sealed-secrets \
  --repo https://bitnami-labs.github.io/sealed-secrets \
  --namespace kube-system --create-namespace \
  --set fullnameOverride=sealed-secrets \
  --set keyrenewperiod=0 \
  --wait --timeout 300s 2>&1 | tail -5

echo
echo "=== 2/6  kube-prometheus-stack ==="
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --set grafana.adminPassword=<GRAFANA_ADMIN_PASSWORD> \
  --set grafana.service.type=NodePort \
  --set grafana.service.nodePort=30300 \
  --set prometheus.prometheusSpec.retention=24h \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.serviceMonitorNamespaceSelector={} \
  --set prometheus.prometheusSpec.ruleNamespaceSelector={} \
  --set prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.resources.requests.storage=10Gi \
  --set alertmanager.alertmanagerSpec.storage.volumeClaimTemplate.spec.resources.requests.storage=10Gi \
  --set alertmanager.alertmanagerSpec.replicas=2 \
  --set prometheus.prometheusSpec.replicas=2 \
  --wait --timeout 600s 2>&1 | tail -8

echo
echo "=== 3/6  prometheus-adapter ==="
# kube-prometheus-stack 从 v57.0.0 起不再内置 prometheus-adapter，
# custom.metrics.k8s.io 必须由独立 release 提供，否则 HPA 的 type: Pods 指标永远取不到。
# chart 托管在 GitHub Releases，直连时断时通 —— 先落盘再安装，多次重试并回退本地缓存。
ADAPTER_VER=5.3.0
ADAPTER_DIR=$(mktemp -d)
ADAPTER_CHART="$ADAPTER_DIR/prometheus-adapter-$ADAPTER_VER.tgz"
for i in 1 2 3 4 5; do
  echo "  [$i/5] helm pull prometheus-adapter $ADAPTER_VER"
  if helm pull prometheus-community/prometheus-adapter --version "$ADAPTER_VER" -d "$ADAPTER_DIR" >/dev/null 2>&1; then
    [ -f "$ADAPTER_CHART" ] && break
  fi
  sleep 5
done
if [ ! -f "$ADAPTER_CHART" ]; then
  CACHED="$HOME/.cache/helm/repository/prometheus-adapter-$ADAPTER_VER.tgz"
  [ -f "$CACHED" ] && { echo "  使用本地缓存: $CACHED"; ADAPTER_CHART="$CACHED"; }
fi
if [ -f "$ADAPTER_CHART" ]; then
  helm upgrade --install prometheus-adapter "$ADAPTER_CHART" \
    --namespace monitoring \
    -f "$(dirname "$0")/devops-design/03-implementation/observability/prometheus-adapter/values.yaml" \
    --wait --timeout 300s 2>&1 | tail -6
else
  echo "  !! chart 下载失败，跳过 prometheus-adapter（需手动补装，否则 HPA 自定义指标不可用）"
fi
rm -rf "$ADAPTER_DIR"

echo
echo "=== 4/6  Loki ==="
helm upgrade --install loki grafana/loki \
  --namespace monitoring --create-namespace \
  --set deploymentMode=SimpleScalable \
  --set loki.auth_enabled=true \
  --set loki.storageConfig.filesystem.chunksDirectory=/tmp/loki/chunks \
  --set loki.storageConfig.filesystem.rulesDirectory=/tmp/loki/rules \
  --set loki.persistence.enabled=true \
  --set loki.persistence.size=10Gi \
  --set gateway.enabled=true \
  --set gateway.replicas=1 \
  --wait --timeout 600s 2>&1 | tail -8

echo
echo "=== 5/6  ArgoCD ==="
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd --create-namespace \
  --set server.service.type=NodePort \
  --set server.service.nodePort=32409 \
  --set server.ingress.enabled=false \
  --set dex.enabled=false \
  --set redis.enabled=true \
  --set controller.args.application.instanceLabelKey=argocd.argoproj.io/instance \
  --wait --timeout 600s 2>&1 | tail -8

echo
echo "=== 6/6  告警规则 + ArgoCD 指标采集 ==="
# 规则文件不含凭据，apply 幂等。
# - demo-app 规则：namespace demo-app
# - 平台 SLO 规则：namespace monitoring（这份之前从未 apply，checkout-api 的 SLO 规则不在 Prometheus 里）
# - ArgoCD 指标：Service(argocd) + ServiceMonitor(monitoring)，否则 argocd_app_info 抓不到
ROOT="$(dirname "$0")"
$K --context $CTX apply -f "$ROOT/demo-app/k8s/prometheus-rules.yaml" 2>&1 | tail -2
$K --context $CTX apply -f "$ROOT/devops-design/03-implementation/observability/prometheus/slo-rules.yaml" 2>&1 | tail -2
$K --context $CTX apply -f "$ROOT/devops-design/03-implementation/observability/argocd/argocd-metrics.yaml" 2>&1 | tail -3

echo
echo "=== 部署完成，Pod 状态 ==="
$K --context $CTX get pods -n kube-system -l app.kubernetes.io/name=sealed-secrets
$K --context $CTX get pods -n monitoring --no-headers | awk '{print $1,$2,$3,$4}' | head -20
$K --context $CTX get pods -n argocd --no-headers | awk '{print $1,$2,$3,$4}'
