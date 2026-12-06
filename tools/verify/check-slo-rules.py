#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SLO 告警规则一致性校验。

背景（评审问题 P0-9）：
    之前的告警规则**全部是死规则**，而且静态评审只看出来一部分。实测发现五层问题：
      1. 平台 SLO 规则文件从来没有被 apply 到集群 —— 规则压根不在 Prometheus 里
      2. 规则查的指标，应用根本不产出（demo-app 只暴露 app_* 三个指标）
      3. 规则不带 job 选择器 —— 跨应用串用同名指标
      4. absent(up{job="prometheus"}) 里的 job 名不存在 —— 一部署就恒定误报
      5. payment-api 的规则 —— 仓库里没有这个服务

    这四类问题在「规则文件」和「应用代码」之间没有任何机制保证一致，
    结果就是 ArgoCD 显示 Synced/Healthy，告警却永远不响。

本脚本做四件事：
    T14-a  规则引用的**应用指标**必须在对应应用的源码里真实存在
    T14-b  跨应用同名指标必须带 job 选择器
    T14-c  规则里的 job 必须对应仓库里真实存在的工作负载
    T14-d  absent() 之类的 job 名必须是正则或真实存在的 job

用法：
    python tools/verify/check-slo-rules.py [仓库根目录]
退出码：0 = 全部通过；1 = 有 FAIL。
"""

import os
import re
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.stderr.write("需要 PyYAML：pip install pyyaml\n")
    sys.exit(2)

REL_RULES = [
    'demo-app/k8s/prometheus-rules.yaml',
    'devops-design/03-implementation/observability/prometheus/slo-rules.yaml',
]

# job 名 -> (应用源码文件, 源码类型)
#   'py'   : 从 Python 源码里的 '# TYPE <name>' 提取指标族
#   'otel' : 从 Go 源码里的 meter.<Instrument>("<name>") 提取指标族
APP_SOURCES = {
    'demo-app': ('demo-app/app.py', 'py'),
    'checkout-api': (
        'devops-design/03-implementation/app/checkout-api/internal/handlers/checkout.go',
        'otel',
    ),
}

# 多个应用共用的指标名 —— 规则引用它们时必须带 job 选择器
SHARED_METRICS = {
    'http_requests_total',
    'http_request_duration_seconds',
    'http_request_duration_seconds_bucket',
    'http_request_duration_seconds_sum',
    'http_request_duration_seconds_count',
    'http_errors_total',
    'http_requests_in_flight',
}

# 集群侧指标：由 kube-state-metrics / cAdvisor / node-exporter / ArgoCD 提供，
# 不在应用源码里，按前缀放行
CLUSTER_METRIC_PREFIXES = (
    'up', 'kube_', 'container_', 'node_', 'argocd_', 'apiserver_',
    'go_', 'process_', 'scrape_', 'prometheus_', 'probe_', 'etcd_',
    'http_requests_total_remote',  # 由 Prometheus 自己合成的
)

results = []


def add(name, ok, detail):
    """ok=None 表示「跳过」（条件不满足），不计入失败。"""
    results.append((name, bool(ok) if ok is not None else None, detail))


def load_rules(path):
    with open(path, encoding='utf-8') as f:
        docs = [d for d in yaml.safe_load_all(f) if isinstance(d, dict)]
    rules = []
    for doc in docs:
        if doc.get('kind') != 'PrometheusRule':
            continue
        for group in (doc.get('spec', {}) or {}).get('groups') or []:
            for r in group.get('rules') or []:
                rules.append({
                    'file': path,
                    'group': group.get('name'),
                    'name': r.get('alert') or r.get('record') or '(unnamed)',
                    'expr': r.get('expr') or '',
                })
    return rules


def exposed_metrics(path, kind):
    """从应用源码里提取它真实暴露的指标族。"""
    with open(path, encoding='utf-8') as f:
        src = f.read()
    names = set()
    if kind == 'py':
        # '# TYPE http_requests_total counter'
        for m in re.finditer(r'#\s*TYPE\s+([A-Za-z_:][A-Za-z0-9_:]*)', src):
            names.add(m.group(1))
    elif kind == 'otel':
        # meter.Int64Counter("http_requests_total", ...)
        for m in re.finditer(
                r'meter\.[A-Za-z0-9_]+\(\s*"([A-Za-z_:][A-Za-z0-9_:]*)"', src):
            names.add(m.group(1))
    return names


def metric_family(name):
    """http_request_duration_seconds_bucket -> http_request_duration_seconds"""
    for suffix in ('_bucket', '_sum', '_count'):
        if name.endswith(suffix):
            return name[: -len(suffix)]
    return name


def is_cluster_metric(name):
    return any(name.startswith(p) for p in CLUSTER_METRIC_PREFIXES)


def repo_workload_names(repo):
    """收集仓库里所有工作负载 / 服务的名字，用来校验规则里的 job。"""
    names = set()
    roots = [
        ('devops-design/03-implementation/app', ('*.yaml',)),
        ('demo-app', ('*.yaml',)),
        ('devops-design/03-implementation/observability', ('*.yaml',)),
    ]
    kinds = ('Deployment', 'StatefulSet', 'DaemonSet', 'Service', 'Job', 'CronJob')
    for root, _ in roots:
        base = os.path.join(repo, root.replace('/', os.sep))
        if not os.path.isdir(base):
            continue
        for dirpath, _dirs, files in os.walk(base):
            for fn in files:
                if not fn.endswith(('.yaml', '.yml')):
                    continue
                full = os.path.join(dirpath, fn)
                try:
                    with open(full, encoding='utf-8') as f:
                        docs = yaml.safe_load_all(f.read())
                        for doc in docs:
                            if isinstance(doc, dict) and doc.get('kind') in kinds:
                                nm = (doc.get('metadata') or {}).get('name')
                                if nm:
                                    names.add(nm)
                except Exception:
                    continue
    return names


def check_metric_exists(repo, rules):
    """T14-a：规则引用的应用指标必须在应用源码里真实存在。"""
    app_metrics = {}
    for job, (rel, kind) in APP_SOURCES.items():
        full = os.path.join(repo, rel.replace('/', os.sep))
        if not os.path.exists(full):
            add('T14-a 规则引用的应用指标存在', False, '缺少应用源码 %s' % rel)
            return
        app_metrics[job] = exposed_metrics(full, kind)

    problems = []
    checked = 0
    for r in rules:
        expr = r['expr']
        jobs = set(re.findall(r'job\s*=\s*"([^"]+)"', expr))
        if len(jobs) != 1:
            continue  # 没带 job / 多个 job 的规则不在本检查范围
        job = list(jobs)[0]
        if job not in app_metrics:
            continue  # 集群侧 job
        families = app_metrics[job]
        for m in re.finditer(r'([A-Za-z_:][A-Za-z0-9_]*)\s*\{', expr):
            name = m.group(1)
            if is_cluster_metric(name):
                continue
            checked += 1
            if metric_family(name) not in families:
                problems.append('%s 引用了 %s 未暴露的指标 %s（%s 实际暴露: %s）'
                                % (r['name'], job, name, job,
                                   ', '.join(sorted(families)) or '无'))
    if problems:
        add('T14-a 规则引用的应用指标存在', False, '; '.join(problems))
    else:
        add('T14-a 规则引用的应用指标存在', True,
            '检查了 %d 处指标引用，均与应用源码一致' % checked)


def check_job_selector(rules):
    """T14-b：跨应用同名指标必须带 job 选择器。"""
    problems = []
    for r in rules:
        expr = r['expr']
        if 'job' not in expr:
            for m in re.finditer(r'([A-Za-z_:][A-Za-z0-9_]*)\s*\{', expr):
                name = m.group(1)
                if name in SHARED_METRICS:
                    problems.append('%s 引用了跨应用同名指标 %s 却没有 job 选择器'
                                    % (r['name'], name))
    if problems:
        add('T14-b 同名指标带 job 选择器', False, '; '.join(problems))
    else:
        add('T14-b 同名指标带 job 选择器', True, '所有跨应用同名指标都带了 job 选择器')


def check_job_exists(repo, rules):
    """T14-c：规则里的 job 必须对应仓库里真实存在的工作负载。"""
    workloads = repo_workload_names(repo)
    problems = []
    for r in rules:
        for job in re.findall(r'job\s*=\s*"([^"]+)"', r['expr']):
            if job in workloads:
                continue
            problems.append('%s 引用了不存在的 job "%s"' % (r['name'], job))
    if problems:
        add('T14-c 规则的 job 对应真实工作负载', False, '; '.join(problems))
    else:
        add('T14-c 规则的 job 对应真实工作负载', True,
            '已核对 %d 个工作负载名' % len(workloads))


def check_absent_job(rules):
    """T14-d：absent() 里的 job 名必须真实存在或写成正则。"""
    # 注意：这里**不能**包含 'prometheus' —— 集群里 Prometheus 的 job 名是
    # prometheus-kube-prometheus-prometheus，从来不是裸的 'prometheus'。
    # 把它加进来会让 absent(up{job="prometheus"}) 这条恒定误报的写法蒙混过关。
    known = {
        'prometheus-kube-prometheus-prometheus',
        'prometheus-kube-prometheus-operator',
        'prometheus-kube-prometheus-alertmanager',
        'prometheus-grafana',
        'apiserver', 'coredns', 'kube-proxy', 'kube-scheduler',
        'kube-controller-manager', 'kube-etcd', 'kubelet',
        'kube-state-metrics', 'node-exporter', 'demo-app', 'checkout-api',
    }
    problems = []
    for r in rules:
        for m in re.finditer(r'absent\s*\(\s*up\s*\{([^}]*)\}', r['expr']):
            body = m.group(1)
            job_eq = re.search(r'job\s*=\s*"([^"]+)"', body)
            job_re = re.search(r'job\s*=~\s*"([^"]+)"', body)
            if job_re:
                continue  # 正则写法，跨 release 名可用
            if job_eq and job_eq.group(1) not in known:
                problems.append('%s 的 absent() 用了不存在的 job "%s"（absent() 会恒为真，'
                                '规则一部署就是恒定误报）'
                                % (r['name'], job_eq.group(1)))
    if problems:
        add('T14-d absent() 的 job 名有效', False, '; '.join(problems))
    else:
        add('T14-d absent() 的 job 名有效', True, 'absent() 未引用不存在的 job')


def main():
    repo = sys.argv[1] if len(sys.argv) > 1 else os.path.abspath(
        os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..'))

    rules = []
    missing = []
    for rel in REL_RULES:
        full = os.path.join(repo, rel.replace('/', os.sep))
        if not os.path.exists(full):
            missing.append(rel)
            continue
        rules.extend(load_rules(full))
    if missing:
        add('T14-a 规则引用的应用指标存在', False, '缺少规则文件: %s' % ', '.join(missing))
    elif not rules:
        add('T14-a 规则引用的应用指标存在', False, '两个规则文件里都没有告警规则')
    else:
        check_metric_exists(repo, rules)
        check_job_selector(rules)
        check_job_exists(repo, rules)
        check_absent_job(rules)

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
