"""
Demo App —— Python HTTP 服务 + Prometheus 指标 + 运行时故障注入开关

暴露的指标（Prometheus 抓取 /metrics）：
  http_requests_total{status="200"}               counter   业务请求总数（按响应码）
  http_request_duration_seconds_bucket{le="..."}   histogram 业务请求延迟分布
  http_request_duration_seconds_sum / _count
  app_info{version,environment}                    gauge
  app_uptime_seconds{version}                      gauge
  app_requests_total{version}                      counter  全部请求数（含探针）

与 checkout-api 保持一致的指标命名 —— 告警规则里同名指标靠 `job` 标签区分应用，
不要写成不带 job 选择器的表达式（那会把两个应用的样本混在一起算）。

故障注入（演练用，运行时切换，不需要改 ConfigMap、不需要重启）：
  GET /admin/fault?error_rate=0.5&latency_ms=3000&status=500
      error_rate   返回 5xx 的比例（0~1）
      latency_ms   每个业务请求额外 sleep 的毫秒数
      status       注入错误时返回的状态码（默认 500）
  GET /admin/fault/reset                           清除注入
  GET /admin/fault                                 查看当前注入状态

故障只作用于**业务请求**；/health、/ready、/metrics、/admin/* 不受影响 ——
否则 K8s 探针会因为延迟或 5xx 超时，把 Pod 反复重启掉。
"""

import os
import time
import json
import random
import threading
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
from datetime import datetime

VERSION = os.environ.get("APP_VERSION", "v1.0.0")
REPLICAS = os.environ.get("REPLICAS", "1")
ENVIRONMENT = os.environ.get("ENVIRONMENT", "production")
PORT = int(os.environ.get("PORT", 8080))
START_TIME = time.time()

# 延迟直方图的 bucket 边界（秒），与 checkout-api 的 OTel 显式桶保持一致
LATENCY_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10)

# 不计入业务指标的路径（探针 + 指标端点 + 运维端点）
NON_BUSINESS_PATHS = ("/health", "/ready", "/metrics", "/admin")

LOCK = threading.Lock()

# 业务请求状态码计数
STATUS_COUNTS = {}
# 延迟直方图：bucket 累计计数 + 总和 + 总次数
BUCKET_COUNTS = [0] * len(LATENCY_BUCKETS)
DURATION_SUM = 0.0
DURATION_COUNT = 0
# 全部请求数（含探针）
TOTAL_REQUESTS = 0

# 故障注入状态
FAULT = {"error_rate": 0.0, "latency_ms": 0, "status": 500}


def is_business(path):
    return not any(path.startswith(p) for p in NON_BUSINESS_PATHS)


def record_request(status, duration):
    """记录一次业务请求。调用方已持有 LOCK。"""
    global DURATION_SUM, DURATION_COUNT
    STATUS_COUNTS[status] = STATUS_COUNTS.get(status, 0) + 1
    DURATION_SUM += duration
    DURATION_COUNT += 1
    for i, bound in enumerate(LATENCY_BUCKETS):
        # 累积语义：duration <= bound 的每个 bucket 都要 +1
        # （histogram_quantile 依赖累积计数，非累积会算出错误的分位数）
        if duration <= bound:
            BUCKET_COUNTS[i] += 1


def render_metrics():
    with LOCK:
        lines = [
            '# HELP http_requests_total Total business HTTP requests by response status',
            '# TYPE http_requests_total counter',
        ]
        for status in sorted(STATUS_COUNTS):
            lines.append('http_requests_total{status="%s"} %d' % (status, STATUS_COUNTS[status]))

        lines.append('# HELP http_request_duration_seconds Business HTTP request latency')
        lines.append('# TYPE http_request_duration_seconds histogram')
        for i, bound in enumerate(LATENCY_BUCKETS):
            lines.append('http_request_duration_seconds_bucket{le="%s"} %d' % (bound, BUCKET_COUNTS[i]))
        lines.append('http_request_duration_seconds_bucket{le="+Inf"} %d' % DURATION_COUNT)
        lines.append('http_request_duration_seconds_sum %f' % DURATION_SUM)
        lines.append('http_request_duration_seconds_count %d' % DURATION_COUNT)

        uptime = time.time() - START_TIME
        lines.append('# HELP app_info Static info about the demo app')
        lines.append('# TYPE app_info gauge')
        lines.append('app_info{version="%s",environment="%s"} 1' % (VERSION, ENVIRONMENT))
        lines.append('# HELP app_uptime_seconds Seconds since process start')
        lines.append('# TYPE app_uptime_seconds gauge')
        lines.append('app_uptime_seconds{version="%s"} %.2f' % (VERSION, uptime))
        lines.append('# HELP app_requests_total Total HTTP requests including probes')
        lines.append('# TYPE app_requests_total counter')
        lines.append('app_requests_total{version="%s"} %d' % (VERSION, TOTAL_REQUESTS))
        lines.append('# HELP demo_app_fault_injection Active fault injection settings')
        lines.append('# TYPE demo_app_fault_injection gauge')
        lines.append('demo_app_fault_injection{error_rate="%f",latency_ms="%d",status="%d"} 1'
                     % (FAULT["error_rate"], FAULT["latency_ms"], FAULT["status"]))
        return "\n".join(lines) + "\n"


class DemoHandler(BaseHTTPRequestHandler):
    # 注意：不要开 HTTP/1.1 keep-alive。
    # 容器重启后 Pod IP 不变，kubelet 的探针客户端会复用「上一任容器」留下的失效连接，
    # 请求写出去没人收，探针永远等不到响应头（Client.Timeout exceeded while awaiting headers），
    # Pod 会卡在 CrashLoopBackOff —— 而 Prometheus 的抓取却正常，因为它是新建连接。
    # 保持 HTTP/1.0 语义（响应完即关连接），与 v1.0.0 的行为一致。

    def _send(self, code, body, ctype="application/json"):
        raw = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(raw)
        self.close_connection = True

    def do_GET(self):
        global TOTAL_REQUESTS
        path = self.path.split("?")[0]

        with LOCK:
            TOTAL_REQUESTS += 1

        if path == "/health":
            return self._send(200, json.dumps({"status": "ok", "version": VERSION}))
        if path == "/ready":
            return self._send(200, json.dumps({"ready": True}))
        if path == "/metrics":
            return self._send(200, render_metrics(), "text/plain; version=0.0.4")

        if path.startswith("/admin/fault"):
            if path == "/admin/fault/reset":
                with LOCK:
                    FAULT["error_rate"] = 0.0
                    FAULT["latency_ms"] = 0
                return self._send(200, json.dumps({"fault": FAULT}))
            # /admin/fault?error_rate=..&latency_ms=..&status=..
            query = parse_qs(urlparse(self.path).query)
            with LOCK:
                if "error_rate" in query:
                    FAULT["error_rate"] = max(0.0, min(1.0, float(query["error_rate"][0])))
                if "latency_ms" in query:
                    FAULT["latency_ms"] = max(0, int(query["latency_ms"][0]))
                if "status" in query:
                    FAULT["status"] = int(query["status"][0])
                snapshot = dict(FAULT)
            return self._send(200, json.dumps({"fault": snapshot}))

        # ---- 业务请求：可能命中注入的故障 ----
        started = time.time()
        with LOCK:
            error_rate = FAULT["error_rate"]
            latency_ms = FAULT["latency_ms"]
            fault_status = FAULT["status"]

        if latency_ms > 0:
            time.sleep(latency_ms / 1000.0)

        import random
        if error_rate > 0 and random.random() < error_rate:
            duration = time.time() - started
            with LOCK:
                record_request(str(fault_status), duration)
            return self._send(fault_status, json.dumps({"error": "injected fault"}))

        duration = time.time() - started
        if is_business(path):
            with LOCK:
                record_request("200", duration)
        body = json.dumps({
            "service": "demo-app",
            "version": VERSION,
            "environment": ENVIRONMENT,
            "replicas": REPLICAS,
            "uptime_seconds": round(time.time() - START_TIME, 1),
        })
        return self._send(200, body)

    def log_message(self, fmt, *args):
        print("[%s] %s" % (datetime.now().isoformat(), args[0]), flush=True)


class ThreadingHTTPServer(HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    print("Starting Demo App %s on port %d" % (VERSION, PORT), flush=True)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), DemoHandler)
    server.serve_forever()
