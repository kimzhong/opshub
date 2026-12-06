#!/bin/bash
# P0-9 验证：注入故障，让 SLO 告警规则真正进入 firing
#
# 背景：
#   之前的告警规则全是死规则 —— demo-app 只暴露 app_requests_total（还是按 uptime 伪造的），
#   规则却查 http_requests_total{status=~"5.."} 和 http_request_duration_seconds_bucket，
#   这两个指标 demo-app 根本没有；而且规则**不带 job 选择器**，实际命中的是 checkout-api
#   的同名指标。结果就是 DemoAppHighErrorRate / DemoAppHighLatency 永远不可能触发。
#
# 用法：
#   bash tools/e2e/inject-slo-fault.sh demo-app      # 只演练 demo-app 的两条规则
#   bash tools/e2e/inject-slo-fault.sh checkout-api  # 只演练 checkout-api 的 SLO burn rate
#   bash tools/e2e/inject-slo-fault.sh all           # 两个都演练
#
# 前置：
#   - kubectl 能连到 kind-ops-mgmt
#   - demo-app 的 NodePort 31080 / checkout-api 的 8080 能访问
#     （脚本内部会自己起 port-forward，不依赖宿主机端口）
set -uo pipefail

CTX=kind-ops-mgmt
PROM=${PROM_URL:-http://127.0.0.1:30090}
TARGET=${1:-all}
REPO=$(cd "$(dirname "$0")/../.." && pwd)

K="kubectl --context $CTX"

DEMO_PF_PORT=18080      # demo-app 业务端口
CHECKOUT_PF_PORT=18081  # checkout-api 业务端口

# ---------------------------------------------------------------- 工具函数

rule_state() {
  # 规则当前状态：inactive / firing / pending / <未加载>
  curl -s "$PROM/api/v1/rules" \
    | tr '{' '\n' | grep "\"name\":\"$1\"" \
    | grep -o '"state":"[a-z]*"' | head -1 | sed 's/.*:"//; s/"//'
}

alert_state() {
  # ALERTS 序列里的 alertstate：firing / pending / inactive / <无>
  curl -s "$PROM/api/v1/query?query=ALERTS%7Balertname%3D%22$1%22%7D" \
    | grep -o '"alertstate":"[a-z]*"' | head -1 | sed 's/.*:"//; s/"//'
}

show_rules() {
  for r in DemoAppDown DemoAppHighErrorRate DemoAppHighLatency \
           CheckoutAPIAvailabilityBurnRateFast CheckoutAPILatencyP99BurnRateFast; do
    printf '    %-38s rule=%-10s alert=%s\n' "$r" "$(rule_state "$r")" "$(alert_state "$r")"
  done
}

# 打流量：让 rate() 窗口里有样本
gen_traffic() {
  local url=$1 n=$2
  for i in $(seq 1 "$n"); do
    curl -s -o /dev/null -m 10 "$url" || true
    sleep 0.3
  done
}

cleanup() {
  echo
  echo "=== 清理：清除故障注入 ==="
  if [ "${DEMO_FAULT:-0}" = "1" ]; then
    curl -s -m 10 "http://127.0.0.1:$DEMO_PF_PORT/admin/fault/reset" >/dev/null 2>&1 || true
    echo "  demo-app 故障注入已清除"
  fi
  if [ "${CHECKOUT_FAULT:-0}" = "1" ]; then
    $K -n app-checkout patch cm checkout-api-config --type=merge \
      -p '{"data":{"FAILURE_RATE":"0.0","LATENCY_MS":"0"}}' >/dev/null 2>&1 || true
    echo "  checkout-api FAILURE_RATE 已还原为 0.0"
    $K -n app-checkout rollout status deploy/checkout-api --timeout=180s >/dev/null 2>&1 || true
  fi
  [ -n "${DEMO_PF:-}" ] && kill "$DEMO_PF" 2>/dev/null
  [ -n "${CHECKOUT_PF:-}" ] && kill "$CHECKOUT_PF" 2>/dev/null
}
trap cleanup EXIT

echo "############ 基线（注入前）############"
show_rules

# ------------------------------------------------------------- demo-app
if [ "$TARGET" = "demo-app" ] || [ "$TARGET" = "all" ]; then
  echo
  echo "############ demo-app：注入 100% 5xx + 3s 延迟 ############"

  $K -n demo-app port-forward svc/demo-app "$DEMO_PF_PORT:8080" >/dev/null 2>&1 &
  DEMO_PF=$!
  sleep 6

  echo "--- 打一批成功流量（建立基线）---"
  gen_traffic "http://127.0.0.1:$DEMO_PF_PORT/" 10

  echo "--- 开启故障注入 ---"
  curl -s -m 10 "http://127.0.0.1:$DEMO_PF_PORT/admin/fault?error_rate=1.0&latency_ms=3000&status=500"
  echo
  DEMO_FAULT=1

  echo "--- 持续打流量，观察规则状态 ---"
  FIRED_ERR=0
  FIRED_LAT=0
  for i in $(seq 1 40); do
    gen_traffic "http://127.0.0.1:$DEMO_PF_PORT/" 5
    ES=$(rule_state DemoAppHighErrorRate)
    LS=$(rule_state DemoAppHighLatency)
    printf '  [%3ds] DemoAppHighErrorRate=%-9s DemoAppHighLatency=%s\n' \
      "$((i * 15))" "${ES:-?}" "${LS:-?}"
    [ "$ES" = "firing" ] && FIRED_ERR=1
    [ "$LS" = "firing" ] && FIRED_LAT=1
    if [ "$FIRED_ERR" = "1" ] && [ "$FIRED_LAT" = "1" ]; then break; fi
    sleep 15
  done

  echo
  echo "--- 结果 ---"
  show_rules
  echo "  DemoAppHighErrorRate firing = $FIRED_ERR"
  echo "  DemoAppHighLatency   firing = $FIRED_LAT"

  echo
  echo "--- 清除故障并确认恢复 ---"
  curl -s -m 10 "http://127.0.0.1:$DEMO_PF_PORT/admin/fault/reset" >/dev/null
  DEMO_FAULT=0
  sleep 60
  show_rules
fi

# ---------------------------------------------------------- checkout-api
if [ "$TARGET" = "checkout-api" ] || [ "$TARGET" = "all" ]; then
  echo
  echo "############ checkout-api：注入 100% 错误（FAILURE_RATE=1.0）############"

  $K -n app-checkout port-forward svc/checkout-api "$CHECKOUT_PF_PORT:8080" >/dev/null 2>&1 &
  CHECKOUT_PF=$!
  sleep 6

  echo "--- 打一批成功流量（建立基线）---"
  gen_traffic "http://127.0.0.1:$CHECKOUT_PF_PORT/checkout/baseline" 10

  echo "--- 注入错误（改 ConfigMap 会触发滚动重启）---"
  $K -n app-checkout patch cm checkout-api-config --type=merge \
    -p '{"data":{"FAILURE_RATE":"1.0"}}' >/dev/null
  CHECKOUT_FAULT=1
  $K -n app-checkout rollout status deploy/checkout-api --timeout=240s
  sleep 20

  echo "--- 持续打流量，观察规则状态 ---"
  FIRED_BURN=0
  for i in $(seq 1 40); do
    gen_traffic "http://127.0.0.1:$CHECKOUT_PF_PORT/checkout/$i" 5
    BS=$(rule_state CheckoutAPIAvailabilityBurnRateFast)
    printf '  [%3ds] CheckoutAPIAvailabilityBurnRateFast=%s\n' "$((i * 15))" "${BS:-?}"
    [ "$BS" = "firing" ] && FIRED_BURN=1 && break
    sleep 15
  done

  echo
  echo "--- 结果 ---"
  show_rules
  echo "  CheckoutAPIAvailabilityBurnRateFast firing = $FIRED_BURN"

  echo
  echo "--- 还原 FAILURE_RATE ---"
  $K -n app-checkout patch cm checkout-api-config --type=merge \
    -p '{"data":{"FAILURE_RATE":"0.0","LATENCY_MS":"0"}}' >/dev/null
  CHECKOUT_FAULT=0
  $K -n app-checkout rollout status deploy/checkout-api --timeout=240s >/dev/null 2>&1
fi

echo
echo "############ 最终规则状态 ############"
show_rules
echo
echo "提示：截图取证用 node tools/e2e/capture-alerts.mjs"
