#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""指标链路一致性校验。

背景（评审问题 P0-8）：
    业务指标的采集链路横跨三份文件，任何一端对不上都会静默失效：
      1. 应用侧   —— 指标名是什么（OTel exporter 导出成什么名字）
      2. 采集侧   —— ServiceMonitor 决定 Prometheus 抓不抓、抓哪个 Service
      3. 消费侧   —— NetworkPolicy 决定 Prometheus 的抓取请求会不会被挡掉
                      prometheus-adapter 规则决定 HPA 的 type: Pods 指标能不能取到

    这三端在仓库里分属不同目录、也没有任何机制保证它们一致，
    结果就是「ArgoCD 显示 Synced/Healthy，指标链路却是断的」。

本脚本做三件事：
    T13-a  NetworkPolicy 的 9090 放行规则语义正确（namespaceSelector + podSelector 同时存在）
    T13-b  checkout-api 的 ServiceMonitor 存在、且位于 monitoring 命名空间
    T13-c  HPA 声明的自定义指标名与 prometheus-adapter 的 rules.custom 一一对应

用法：
    python tools/verify/check-metric-chain.py [仓库根目录]
退出码：0 = 全部通过；1 = 有 FAIL。
"""

import os
import re
import shutil
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.stderr.write("需要 PyYAML：pip install pyyaml\n")
    sys.exit(2)

REL_BASE = 'devops-design/03-implementation/app/checkout-api/deploy/base/deployment.yaml'
REL_SM = 'devops-design/03-implementation/app/checkout-api/deploy/monitoring/servicemonitor.yaml'
REL_ADAPTER = 'devops-design/03-implementation/observability/prometheus-adapter/values.yaml'

# Prometheus 的实际位置：kube-prometheus-stack 部署在 monitoring 命名空间，
# Prometheus Pod 的 app.kubernetes.io/name=prometheus。
PROM_NS = 'monitoring'
PROM_POD_LABELS = {'app.kubernetes.io/name': 'prometheus'}
# 被抓取方所在命名空间（base 里写的是 app-checkout，overlay 会改写）。
APP_NS = 'app-checkout'
METRICS_PORT = 9090

results = []


def add(name, ok, detail):
    """ok=None 表示「跳过」（条件不满足），不计入失败。"""
    results.append((name, bool(ok) if ok is not None else None, detail))


def load_docs(path):
    with open(path, encoding='utf-8') as f:
        return [d for d in yaml.safe_load_all(f) if isinstance(d, dict)]


def pick(docs, kind, name=None):
    for d in docs:
        if d.get('kind') != kind:
            continue
        if name is None or d.get('metadata', {}).get('name') == name:
            return d
    return None


def sel_matches(selector, labels):
    """labelSelector 语义：matchLabels 全等 + matchExpressions 的 in/notIn。

    这里只实现本仓库实际用到的子集（matchLabels），够用且不引入额外依赖。
    """
    for k, v in (selector.get('matchLabels') or {}).items():
        if labels.get(k) != v:
            return False
    return True


def peer_matches(peer, ns_name, ns_labels, pod_labels):
    """判断一个 NetworkPolicy.from 条目是否放行给定的来源 Pod。

    同一个 from 条目里的 namespaceSelector 与 podSelector 是「与」关系。
    """
    ns_sel = peer.get('namespaceSelector')
    pod_sel = peer.get('podSelector')
    if ns_sel is not None:
        if not sel_matches(ns_sel, ns_labels):
            return False
    if pod_sel is not None:
        if not sel_matches(pod_sel, pod_labels):
            return False
    if ns_sel is None and pod_sel is None:
        return False
    # 没有 podSelector 时，namespaceSelector 命中即放行该命名空间全部 Pod
    return True


def check_networkpolicy(docs):
    np = pick(docs, 'NetworkPolicy', 'allow-ingress')
    if np is None:
        add('T13-a NetworkPolicy 9090 放行规则', False, '找不到 NetworkPolicy allow-ingress')
        return

    rules = np.get('spec', {}).get('ingress') or []
    metrics_rule = None
    for r in rules:
        for p in (r.get('ports') or []):
            if p.get('port') == METRICS_PORT:
                metrics_rule = r
                break
        if metrics_rule:
            break
    if metrics_rule is None:
        add('T13-a NetworkPolicy 9090 放行规则', False,
            'allow-ingress 没有放行 %d 端口的规则' % METRICS_PORT)
        return

    peers = metrics_rule.get('from') or []
    # 来源必须能覆盖 monitoring 命名空间（Prometheus 在那里）
    ns_peers = [p for p in peers if 'namespaceSelector' in p]
    if not ns_peers:
        add('T13-a NetworkPolicy 9090 放行规则', False,
            '9090 规则没有任何带 namespaceSelector 的来源；'
            '只写 podSelector 会把来源限制在应用自身命名空间，Prometheus 抓取会被 default-deny 挡掉')
        return

    peer = None
    for p in ns_peers:
        if sel_matches(p['namespaceSelector'],
                       {'kubernetes.io/metadata.name': PROM_NS}):
            peer = p
            break
    if peer is None:
        add('T13-a NetworkPolicy 9090 放行规则', False,
            '9090 规则的 namespaceSelector 未匹配 %s 命名空间' % PROM_NS)
        return

    # 语义模拟：Prometheus 本体必须被放行
    allowed = peer_matches(peer, PROM_NS,
                            {'kubernetes.io/metadata.name': PROM_NS},
                            PROM_POD_LABELS)
    if not allowed:
        add('T13-a NetworkPolicy 9090 放行规则', False,
            '模拟求值：Prometheus 来源未被放行')
        return

    # 语义模拟：其它命名空间的 Pod 不能被顺带放行
    leaked = peer_matches(peer, APP_NS,
                          {'kubernetes.io/metadata.name': APP_NS},
                          {'app.kubernetes.io/name': 'some-other-app'})
    if leaked:
        add('T13-a NetworkPolicy 9090 放行规则', False,
            '模拟求值：无关 Pod 被意外放行')
        return

    # peer 里不能带 podSelector：
    #   overlay 的 labels 转换器（includeSelectors: true）会把 overlay 标签注入
    #   spec.ingress[].from[].podSelector，而它指向的是**另一个命名空间**的
    #   Prometheus Pod，带上 environment=prod 之后永远匹配不上，抓取被静默挡掉。
    #   kustomize v5.5.0 的 fields 只能追加不能替换，无法豁免该路径。
    if 'podSelector' in peer:
        add('T13-a NetworkPolicy 9090 放行规则', False,
            '9090 规则的来源带了 podSelector；overlay 的 labels 转换器会往里注入 '
            'environment/tier 等标签，导致跨命名空间的 Prometheus 匹配不上')
        return

    add('T13-a NetworkPolicy 9090 放行规则', True,
        'monitoring 命名空间被放行，其它命名空间未放行；来源不含 podSelector（不受 labels 转换器污染）')


def check_rendered_peer_pollution(repo):
    """渲染后的 overlay 里，NetworkPolicy 的 from peer 不得带 overlay 标签。

    这是对上面那条约束的渲染级回归防护：base 里即使写了 podSelector，
    渲染后也会被 labels 转换器污染，必须在渲染结果上才发现得了。
    """
    kubectl = shutil.which('kubectl')
    if not kubectl:
        # 没有 kubectl 就没法渲染 —— 记为跳过而不是失败
        # （verify-repo.ps1 的 T2 在缺 kubectl 时也是 SKIP）
        add('T13-d 渲染后 NetworkPolicy peer 未被污染', None, '未找到 kubectl，无法渲染 overlay')
        return

    overlays = [
        'devops-design/03-implementation/app/checkout-api/deploy/overlays/staging',
        'devops-design/03-implementation/app/checkout-api/deploy/overlays/prod',
    ]
    overlay_only = {'environment', 'tier', 'opshub.io/managed-by'}
    problems = []
    for ovl in overlays:
        full = os.path.join(repo, ovl.replace('/', os.sep))
        if not os.path.isdir(full):
            problems.append('%s 目录不存在' % ovl)
            continue
        try:
            import subprocess
            out = subprocess.run([kubectl, 'kustomize', full],
                                 capture_output=True, text=True, timeout=120)
        except Exception as e:
            problems.append('%s 渲染失败: %s' % (ovl, str(e)[:80]))
            continue
        if out.returncode != 0:
            problems.append('%s 渲染失败: %s' % (ovl, (out.stderr or '').strip()[:80]))
            continue
        for doc in yaml.safe_load_all(out.stdout):
            if not isinstance(doc, dict) or doc.get('kind') != 'NetworkPolicy':
                continue
            name = doc.get('metadata', {}).get('name')
            for direction in ('ingress', 'egress'):
                for rule in (doc.get('spec', {}) or {}).get(direction) or []:
                    peers = rule.get('from') or rule.get('to') or []
                    for p in peers:
                        ps = p.get('podSelector') or {}
                        bad = overlay_only & set((ps.get('matchLabels') or {}).keys())
                        if bad:
                            problems.append(
                                '%s/%s 的 %s peer podSelector 被注入 overlay 标签: %s'
                                % (ovl.split('/')[-1], name, direction, ', '.join(sorted(bad))))
    if problems:
        add('T13-d 渲染后 NetworkPolicy peer 未被污染', False, '; '.join(problems))
    else:
        add('T13-d 渲染后 NetworkPolicy peer 未被污染', True, '2 个 overlay 渲染结果均干净')


def check_servicemonitor(repo):
    path = os.path.join(repo, REL_SM)
    if not os.path.exists(path):
        add('T13-b checkout-api ServiceMonitor', False, '缺少 %s' % REL_SM)
        return
    docs = load_docs(path)
    sm = pick(docs, 'ServiceMonitor', 'checkout-api')
    if sm is None:
        add('T13-b checkout-api ServiceMonitor', False, 'ServiceMonitor checkout-api 未找到')
        return
    ns = sm.get('metadata', {}).get('namespace')
    if ns != PROM_NS:
        add('T13-b checkout-api ServiceMonitor', False,
            'ServiceMonitor 必须在 %s 命名空间，实际 %r' % (PROM_NS, ns))
        return
    sel = sm.get('spec', {}).get('selector', {}).get('matchLabels', {})
    if sel.get('app.kubernetes.io/name') != 'checkout-api':
        add('T13-b checkout-api ServiceMonitor', False,
            'ServiceMonitor selector 未指向 checkout-api Service: %r' % sel)
        return
    ports = [e.get('port') for e in (sm.get('spec', {}).get('endpoints') or [])]
    if 'metrics' not in ports:
        add('T13-b checkout-api ServiceMonitor', False,
            'ServiceMonitor endpoints 未包含 metrics 端口，实际 %r' % ports)
        return
    add('T13-b checkout-api ServiceMonitor', True, 'monitoring 命名空间 / metrics 端口 / checkout-api Service')


def check_adapter_metric(repo, hpa_metric_names):
    path = os.path.join(repo, REL_ADAPTER)
    if not os.path.exists(path):
        add('T13-c HPA 指标与 adapter 规则', False, '缺少 %s' % REL_ADAPTER)
        return
    with open(path, encoding='utf-8') as f:
        values = yaml.safe_load(f)
    rules = ((values or {}).get('rules') or {}).get('custom') or []
    exposed = set()
    for r in rules:
        as_name = (r.get('name') or {}).get('as')
        if as_name:
            exposed.add(as_name)
        series = r.get('seriesQuery') or ''
        m = re.match(r'^([A-Za-z_:][A-Za-z0-9_:]*)', series)
        if m and not as_name:
            exposed.add(m.group(1))
    missing = sorted(n for n in hpa_metric_names if n not in exposed)
    if missing:
        add('T13-c HPA 指标与 adapter 规则', False,
            'HPA 使用的自定义指标未被 adapter 暴露: %s（已暴露: %s）'
            % (', '.join(missing), ', '.join(sorted(exposed)) or '无'))
        return
    if not hpa_metric_names:
        add('T13-c HPA 指标与 adapter 规则', True, 'HPA 未使用 type: Pods 自定义指标，无需 adapter 规则')
        return
    add('T13-c HPA 指标与 adapter 规则', True,
        '已暴露: %s' % ', '.join(sorted(exposed)))


def main():
    repo = sys.argv[1] if len(sys.argv) > 1 else os.path.abspath(
        os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))

    base_path = os.path.join(repo, REL_BASE)
    if not os.path.exists(base_path):
        print('ERR|找不到 %s' % REL_BASE)
        return 1
    docs = load_docs(base_path)

    check_networkpolicy(docs)

    hpa = pick(docs, 'HorizontalPodAutoscaler', 'checkout-api')
    hpa_metrics = set()
    if hpa:
        for m in (hpa.get('spec', {}).get('metrics') or []):
            if m.get('type') == 'Pods':
                name = (m.get('pods') or {}).get('metric', {}).get('name')
                if name:
                    hpa_metrics.add(name)
    check_servicemonitor(repo)
    check_adapter_metric(repo, hpa_metrics)
    check_rendered_peer_pollution(repo)

    n_fail = 0
    n_skip = 0
    for name, ok, detail in results:
        if ok is None:
            n_skip += 1
            status = 'SKIP'
        elif ok:
            status = 'PASS'
        else:
            n_fail += 1
            status = 'FAIL'
        print('%s|%s|%s' % (status, name, detail))
    print('SUMMARY|%d/%d 通过%s'
          % (len(results) - n_fail - n_skip, len(results),
             ('，%d 跳过' % n_skip) if n_skip else ''))
    return 1 if n_fail else 0


if __name__ == '__main__':
    sys.exit(main())
