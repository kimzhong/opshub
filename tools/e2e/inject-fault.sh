#!/bin/bash
# 端到端故障注入：验证「指标采集 -> Prometheus 规则 -> Alertmanager -> ops-portal」全链路
#
# 注入方式：把 demo-app Service 的 targetPort 指向一个没人监听的端口（18080）。
#   - target 仍然存在（Endpoints 不变），所以 up{job="demo-app"} 序列依然存在，只是值为 0
#   - 因此 `up{job="demo-app"} == 0` 这条规则能真正触发
#   - 注意：如果直接把 Deployment 缩容到 0，Endpoints 会变空、target 消失、
#     `up` 序列随之消失，规则反而不会触发（这是该规则写法的一个盲区）
#
# 前置条件：必须先暂停 ArgoCD 的自动同步。
#   demo-app 的 Service 由 ArgoCD 应用管理且开启了 auto-sync + self-heal，
#   实测注入后约 2.5 分钟就被 ArgoCD 自动改回（Synced -> OutOfSync -> Synced），
#   告警还没来得及进入 for 窗口就失效了。
set -uo pipefail

CTX=kind-ops-mgmt
NS=demo-app
SVC=demo-app
PORT=18080
PROM=http://127.0.0.1:30090
AM=http://127.0.0.1:30093
PORTAL=http://127.0.0.1:8099
REPO=$(cd "$(dirname "$0")/../.." && pwd)

alert_state() {
  curl -s "$PROM/api/v1/rules" \
    | tr ',' '\n' | grep -o '"state":"[a-z]*"' | head -1 >/dev/null
  curl -s "$PROM/api/v1/query?query=ALERTS%7Balertname%3D%22DemoAppDown%22%7D" \
    | grep -o '"alertstate":"[a-z]*"' | head -1 | sed 's/.*:"//; s/"//'
}

rule_state() {
  curl -s "$PROM/api/v1/rules" \
    | tr '{' '\n' | grep 'DemoAppDown' | grep -o '"state":"[a-z]*"' | head -1 | sed 's/.*:"//; s/"//'
}

echo "########## 阶段 0：暂停 ArgoCD 自动同步 ##########"
kubectl --context $CTX -n argocd patch application demo-app --type=merge \
  -p '{"spec":{"syncPolicy":{"automated":{"enabled":false}}}}' 2>&1
kubectl --context $CTX -n argocd get application demo-app \
  -o jsonpath='auto-sync={.spec.syncPolicy.automated.enabled}{"\n"}' 2>&1

echo
echo "########## 阶段 1：注入前基线 ##########"
echo "--- Service targetPort ---"
kubectl --context $CTX -n $NS get svc $SVC -o jsonpath='{.spec.ports[0].targetPort}{"\n"}'
echo "--- demo-app target 健康度 ---"
curl -s "$PROM/api/v1/targets" | tr ',' '\n' | grep -E '"job":"demo-app"' -A2 | grep -c 'health' || true
echo "--- DemoAppDown 规则状态 ---"
echo "  rule state = $(rule_state)"
echo "--- up{job=demo-app} ---"
curl -s "$PROM/api/v1/query?query=up%7Bjob%3D%22demo-app%22%7D" | tr ',' '\n' | grep '"value"' | head -2

echo
echo "########## 阶段 2：注入故障（Service targetPort -> $PORT） ##########"
kubectl --context $CTX -n $NS patch svc $SVC --type=merge \
  -p "{\"spec\":{\"ports\":[{\"name\":\"http\",\"nodePort\":31080,\"port\":8080,\"targetPort\":$PORT,\"protocol\":\"TCP\"}]}}" 2>&1
sleep 25
echo "--- 注入后 targetPort ---"
kubectl --context $CTX -n $NS get svc $SVC -o jsonpath='{.spec.ports[0].targetPort}{"\n"}'
echo "--- Endpoints 端口（应随之变化）---"
kubectl --context $CTX -n $NS get endpoints $SVC -o jsonpath='{.subsets[*].ports[*].port}{"\n"}'
echo "--- up{job=demo-app} ---"
curl -s "$PROM/api/v1/query?query=up%7Bjob%3D%22demo-app%22%7D" | tr ',' '\n' | grep '"value"' | head -2
echo "--- target 健康度 ---"
curl -s "$PROM/api/v1/targets" | tr ',' '\n' | grep -E '"job":"demo-app"' -A3 | grep '"health"' | head -4

echo
echo "########## 阶段 3：等待 DemoAppDown 进入 firing（for=1m） ##########"
FIRED=0
for i in $(seq 1 30); do
  ST=$(alert_state)
  RS=$(rule_state)
  echo "  [$((i*10))s] alertstate=${ST:-<无>}  ruleState=${RS:-<无>}"
  if [ "$ST" = "firing" ]; then FIRED=1; break; fi
  sleep 10
done

echo
if [ "$FIRED" = "1" ]; then
  echo "########## 阶段 4：告警链路验证 + 截图 ##########"
  echo "  [OK] Prometheus 规则已进入 firing"

  echo "--- Prometheus /api/v1/alerts ---"
  curl -s "$PROM/api/v1/alerts" | tr '{' '\n' | grep -E 'DemoAppDown' | head -3
  echo "--- Alertmanager /api/v2/alerts ---"
  curl -s "$AM/api/v2/alerts" | head -c 900
  echo
  echo "--- Alertmanager /api/v2/alerts/groups ---"
  curl -s "$AM/api/v2/alerts/groups" | head -c 600
  echo
  echo "--- ops-portal /api/alerts/prometheus ---"
  curl -s "$PORTAL/api/alerts/prometheus" | head -c 900
  echo
  echo "--- ops-portal /api/alerts ---"
  curl -s "$PORTAL/api/alerts" | head -c 700
  echo
  echo "--- ops-portal 页面告警徽标 ---"
  curl -s "$PORTAL/api/alerts" | grep -o '"total":[0-9]*' | head -1

  echo
  echo "--- 采集告警现场截图 ---"
  cd "$REPO/tools/e2e" && node capture-screenshots.mjs alert 2>&1 | tail -8
else
  echo "########## 阶段 4：规则未进入 firing，跳过截图 ##########"
fi

echo
echo "########## 阶段 5：恢复故障 ##########"
kubectl --context $CTX -n $NS patch svc $SVC --type=merge \
  -p '{"spec":{"ports":[{"name":"http","nodePort":31080,"port":8080,"targetPort":8080,"protocol":"TCP"}]}}' 2>&1
echo "--- 恢复后 targetPort ---"
kubectl --context $CTX -n $NS get svc $SVC -o jsonpath='{.spec.ports[0].targetPort}{"\n"}'

echo
echo "########## 阶段 6：恢复 ArgoCD 自动同步 ##########"
kubectl --context $CTX -n argocd patch application demo-app --type=merge \
  -p '{"spec":{"syncPolicy":{"automated":{"enabled":true,"prune":true,"selfHeal":true}}}}' 2>&1
kubectl --context $CTX -n argocd get application demo-app \
  -o jsonpath='auto-sync={.spec.syncPolicy.automated.enabled}{"\n"}' 2>&1

echo
echo "########## 阶段 7：确认告警自动恢复 ##########"
for i in $(seq 1 15); do
  ST=$(alert_state)
  echo "  [$((i*10))s] DemoAppDown alertstate = ${ST:-<无>}"
  if [ "$ST" = "inactive" ] || [ -z "$ST" ]; then echo "  [OK] 告警已自动恢复"; break; fi
  sleep 10
done
