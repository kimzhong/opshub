#!/bin/bash
# 分步部署 ops-mgmt 组件（每步单独跑，避开 280s 超时）
export PATH=/usr/local/bin:$PATH
CTX=kind-ops-mgmt
STEP="${1:-}"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null 2>&1
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null 2>&1
helm repo add grafana https://grafana.github.io/helm-charts --force-update >/dev/null 2>&1
helm repo add bitnami-labs https://bitnami-labs.github.io/sealed-secrets --force-update >/dev/null 2>&1

case "$STEP" in
  sealed)
    echo "=== Sealed Secrets (GitHub Release YAML) ==="
    # helm repo 已 404，改用官方 release manifest
    kubectl --context $CTX apply -f \
      https://github.com/bitnami-labs/sealed-secrets/releases/download/v0.40.0/sealed-secrets.yaml 2>&1 | tail -8
    echo "--- 等待就绪 ---"
    kubectl --context $CTX -n kube-system rollout status deploy/sealed-secrets --timeout=180s 2>&1 | tail -2
    kubectl --context $CTX get pods -n kube-system -l app.kubernetes.io/name=sealed-secrets
    ;;

  prom)
    echo "=== kube-prometheus-stack ==="
    helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
      -n monitoring --create-namespace \
      --set grafana.adminPassword=<GRAFANA_ADMIN_PASSWORD> \
      --set grafana.service.type=NodePort \
      --set grafana.service.nodePort=30300 \
      --set prometheus.prometheusSpec.retention=12h \
      --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
      --set prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false \
      --set prometheus.prometheusSpec.serviceMonitorNamespaceSelector={} \
      --set prometheus.prometheusSpec.ruleNamespaceSelector={} \
      --set prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec.resources.requests.storage=5Gi \
      --set alertmanager.alertmanagerSpec.storage.volumeClaimTemplate.spec.resources.requests.storage=5Gi \
      --timeout 240s 2>&1 | tail -8
    ;;

  prom-status)
    kubectl --context $CTX get pods -n monitoring
    ;;

  adapter)
    echo "=== prometheus-adapter ==="
    # kube-prometheus-stack 从 v57.0.0 起不再内置 prometheus-adapter，
    # custom.metrics.k8s.io 必须由独立 release 提供，
    # 否则 HPA 里 type: Pods 的自定义指标永远取不到（unable to get metric）。
    VALUES="$(dirname "$0")/devops-design/03-implementation/observability/prometheus-adapter/values.yaml"
    CHART_VER=5.3.0
    CHART_DIR=$(mktemp -d)
    CHART="$CHART_DIR/prometheus-adapter-$CHART_VER.tgz"

    # chart 托管在 GitHub Releases，直连时断时通 —— 先落盘再安装，并多次重试
    for i in 1 2 3 4 5; do
      echo "  [$i/5] helm pull prometheus-adapter $CHART_VER"
      if helm pull prometheus-community/prometheus-adapter --version "$CHART_VER" -d "$CHART_DIR" >/dev/null 2>&1; then
        [ -f "$CHART" ] && break
      fi
      sleep 5
    done
    # 拉不到就退回本地 helm 缓存
    if [ ! -f "$CHART" ]; then
      CACHED="$HOME/.cache/helm/repository/prometheus-adapter-$CHART_VER.tgz"
      [ -f "$CACHED" ] && { echo "  使用本地缓存: $CACHED"; CHART="$CACHED"; }
    fi
    if [ ! -f "$CHART" ]; then
      echo "  !! chart 下载失败，请检查网络后重试"
      exit 1
    fi

    helm upgrade --install prometheus-adapter "$CHART" \
      -n monitoring --create-namespace \
      -f "$VALUES" \
      --wait --timeout 300s 2>&1 | tail -8
    rm -rf "$CHART_DIR"
    echo "--- 校验 APIService ---"
    kubectl --context $CTX get apiservice v1beta1.custom.metrics.k8s.io
    ;;

  rules)
    echo "=== 告警规则 + ArgoCD 指标采集 ==="
    # 幂等：kubectl apply 同一个文件多次结果一致
    ROOT="$(dirname "$0")"

    # 1) demo-app 自己的告警规则（namespace: demo-app）
    kubectl --context $CTX apply -f "$ROOT/demo-app/k8s/prometheus-rules.yaml" 2>&1 | tail -3

    # 2) 平台 SLO 规则（namespace: monitoring）
    #    之前这份文件从来没有被 apply 到集群 —— checkout-api 的 SLO 规则压根不在 Prometheus 里。
    kubectl --context $CTX apply -f "$ROOT/devops-design/03-implementation/observability/prometheus/slo-rules.yaml" 2>&1 | tail -3

    # 3) ArgoCD 指标采集（Service 在 argocd，ServiceMonitor 在 monitoring）
    #    没有它，argocd_app_info 在 Prometheus 里一条序列都没有，ArgoCD 两条规则是死规则。
    kubectl --context $CTX apply -f "$ROOT/devops-design/03-implementation/observability/argocd/argocd-metrics.yaml" 2>&1 | tail -4

    echo "--- 等待 Prometheus 加载规则 ---"
    sleep 25
    echo "--- 关键规则状态（inactive = 条件未满足；firing = 已告警）---"
    for r in DemoAppDown DemoAppHighErrorRate DemoAppHighLatency \
             CheckoutAPIAvailabilityBurnRateFast CheckoutAPILatencyP99BurnRateFast \
             ArgoCDAppDegraded ArgoCDAppSyncFailed PrometheusDown; do
      ST=$(curl -s "http://127.0.0.1:30090/api/v1/rules" \
           | tr '{' '\n' | grep "\"name\":\"$r\"" \
           | grep -o '"state":"[a-z]*"' | head -1 | sed 's/.*:"//; s/"//')
      printf '  %-38s %s\n' "$r" "${ST:-<未加载>}"
    done
    ;;

  loki)
    echo "=== Loki ==="
    helm upgrade --install loki grafana/loki \
      -n monitoring --create-namespace \
      --set deploymentMode=SingleBinary \
      --set loki.auth_enabled=true \
      --set loki.persistence.enabled=true \
      --set loki.persistence.size=5Gi \
      --set gateway.enabled=true \
      --set gateway.replicas=1 \
      --wait --timeout 240s 2>&1 | tail -8
    ;;

  argocd)
    echo "=== ArgoCD ==="
    helm upgrade --install argocd argo/argo-cd \
      -n argocd --create-namespace \
      --set server.service.type=NodePort \
      --set server.service.nodePort=32409 \
      --set dex.enabled=false \
      --wait --timeout 240s 2>&1 | tail -8
    ;;

  status)
    echo "=== 全部组件状态 ==="
    echo "--- kube-system ---"
    kubectl --context $CTX get pods -n kube-system --no-headers 2>&1 | awk '{print $1,$2,$3}'
    echo "--- monitoring ---"
    kubectl --context $CTX get pods -n monitoring --no-headers 2>&1 | awk '{print $1,$2,$3}'
    echo "--- argocd ---"
    kubectl --context $CTX get pods -n argocd --no-headers 2>&1 | awk '{print $1,$2,$3}'
    echo
    echo "=== Helm releases ==="
    helm list -A --context $CTX 2>&1
    ;;

  *)
    echo "用法: $0 {sealed|prom|prom-status|adapter|rules|loki|argocd|status}"
    ;;
esac
