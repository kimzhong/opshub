#!/bin/bash
# 修复 Prometheus 的 ServiceMonitor / PrometheusRule 选择器
#
# 背景：kube-prometheus-stack 把 Prometheus CR 的 serviceMonitorSelector / ruleSelector
# 默认渲染成 matchLabels{release: <helm release 名>}（模板里走
# prometheusSpec.serviceMonitorSelectorNilUsesHelmValues 分支）。
# 仓库自研的 ServiceMonitor（logging/alloy、demo-app）写的是 release: kube-prometheus-stack，
# 与实际 release 名 prometheus 不一致 -> Prometheus 完全不采集 demo-app/alloy 指标，
# 而 ArgoCD 仍显示 Synced/Healthy（极具欺骗性）。
#
# 做法：把 prometheusSpec 下的两个选择器放宽为空（匹配全部），使其不再依赖 helm release 名。
# 注意：模板判断的是 .Values.prometheus.prometheusSpec.*，写成 prometheus.* 不会生效。
set -euo pipefail

CTX=kind-ops-mgmt
NS=monitoring
RELEASE=prometheus
CHART="$HOME/.cache/helm/repository/kube-prometheus-stack-91.7.0.tgz"
VALUES="/mnt/c/Users/kim/AppData/Local/Temp/prom-selector-fix.yaml"

kubectl --context "$CTX" config use-context "$CTX" >/dev/null

cat > "$VALUES" <<'EOF'
prometheus:
  serviceMonitorSelector: null
  serviceMonitorSelectorNilUsesHelmValues: null
  serviceMonitorNamespaceSelector: null
  ruleSelector: null
  ruleSelectorNilUsesHelmValues: null
  ruleNamespaceSelector: null
  prometheusSpec:
    # 走模板的 else 分支 -> serviceMonitorSelector: {} / ruleSelector: {}
    serviceMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    serviceMonitorNamespaceSelector: {}
    ruleNamespaceSelector: {}
EOF

echo "=== helm upgrade（prometheusSpec 级选择器修正） ==="
helm upgrade "$RELEASE" "$CHART" \
  -n "$NS" \
  --reuse-values \
  -f "$VALUES" \
  --wait --timeout 600s 2>&1 | grep -Ei "^(Release|Error|Upgrade)|error" | head -10

echo
echo "=== 校验 Prometheus CR 选择器 ==="
kubectl --context "$CTX" get prometheus -n "$NS" prometheus-kube-prometheus-prometheus \
  -o jsonpath="{.spec.serviceMonitorSelector}{'\n'}{.spec.ruleSelector}{'\n'}" 2>&1
