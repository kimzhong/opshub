#!/bin/bash
# 给所有 kind 节点的 containerd 配置镜像加速（Docker Hub / quay / gcr / ghcr）
#
# 修复记录（本脚本 2026-08 重写，修复 4 个会导致集群整体不可用的缺陷）：
#   1) Windows 上用 Git Bash 跑本脚本时，MSYS 会把传给 docker.exe 的
#      /etc/containerd/config.toml 自动改写成 C:/Program Files/Git/etc/...
#      -> docker exec 静默失败（exit=1，stderr 被 2>/dev/null 吞掉）
#      -> 写回节点的 config.toml 只剩镜像加速段，基础配置（含 sandbox_image）
#         全部丢失 -> containerd 回落到默认 sandbox 镜像 pause:3.8（本地没有）
#         -> 拉取被网络阻断 -> 控制面静态 Pod 起不来 -> 整集群 NotReady。
#      修法：容器内路径一律包在 sh -c '...' 里（MSYS 只转换以 / 开头或疑似
#      路径的参数），配置通过 docker exec -i + stdin 注入，不依赖 docker cp。
#   2) 原脚本在节点内用 python3 改 TOML，但 kindest/node:v1.27.3 的节点镜像里
#      没有 python3（command -v python3 无输出），导致 biz-prod 两个集群的
#      加速配置根本没写进去，节点拉镜像全部失败。
#      修法：改为宿主机侧生成配置。
#   3) 原脚本生成的 `mirrors = { ... }` 内联表里各条目之间缺逗号，containerd
#      启动直接报
#      "failed to load TOML: (44, 3): comma expected between fields in inline table"
#      -> containerd 反复重启失败。
#      修法：改用合法的 TOML 表语法。
#   4) `mirrors` 必须挂在 [plugins."io.containerd.grpc.v1.cri".registry] 之下。
#      直接挂在 cri 段下，containerd 会静默忽略，加速不生效。
set -u

export PATH=/usr/local/bin:$PATH

MIRROR_TOML='
[plugins."io.containerd.grpc.v1.cri".registry.mirrors."docker.io"]
  endpoint = [
    "https://docker.m.daocloud.io",
    "https://docker.1ms.run"
  ]

[plugins."io.containerd.grpc.v1.cri".registry.mirrors."registry-1.docker.io"]
  endpoint = [
    "https://docker.m.daocloud.io"
  ]

[plugins."io.containerd.grpc.v1.cri".registry.mirrors."quay.io"]
  endpoint = [
    "https://quay.m.daocloud.io"
  ]

[plugins."io.containerd.grpc.v1.cri".registry.mirrors."gcr.io"]
  endpoint = [
    "https://gcr.m.daocloud.io"
  ]

[plugins."io.containerd.grpc.v1.cri".registry.mirrors."ghcr.io"]
  endpoint = [
    "https://ghcr.m.daocloud.io"
  ]
'

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# 去掉历史遗留的内联表写法，以及已经存在的 registry.mirrors 表段，保证可重复执行
strip_mirrors() {
  awk '
    /^[ \t]*mirrors[ \t]*=[ \t]*\{/ { inline = 1; next }
    inline { if ($0 ~ /^[ \t]*\}/) inline = 0; next }
    /^\[plugins\."io\.containerd\.grpc\.v1\.cri"\.registry/ { skip = 1; next }
    skip { if ($0 ~ /^\[/) { skip = 0 } else { next } }
    { print }
  ' "$1"
}

echo "=== 写入镜像加速配置 ==="
for C in $(docker ps --filter 'label=io.x-k8s.kind.cluster' --format '{{.Names}}'); do
  # 先用备份还原成节点出厂配置，避免在残缺配置上叠加修改
  docker exec "$C" sh -c 'test -f /etc/containerd/config.toml.bak && cp /etc/containerd/config.toml.bak /etc/containerd/config.toml; true'

  # 读回节点配置 -> 去掉旧 mirrors 段 -> 追加新 mirrors 段 -> 通过 stdin 写回
  docker exec "$C" sh -c 'cat /etc/containerd/config.toml' > "$TMPDIR/config.toml" || {
    echo "  $C -> 读取配置失败，跳过"
    continue
  }
  strip_mirrors "$TMPDIR/config.toml" > "$TMPDIR/config.new"
  printf '%s\n' "$MIRROR_TOML" >> "$TMPDIR/config.new"

  # 守护：基础配置必须保留，否则 containerd 会回落到默认 sandbox 镜像导致集群起不来
  if ! grep -q '^version = ' "$TMPDIR/config.new" || ! grep -q 'sandbox_image' "$TMPDIR/config.new"; then
    echo "  $C -> 生成结果缺少基础配置（version/sandbox_image），放弃写入"
    continue
  fi

  docker exec -i "$C" sh -c 'cat > /etc/containerd/config.toml' < "$TMPDIR/config.new"
  docker exec "$C" systemctl restart containerd >/dev/null 2>&1
  echo "  $C -> 已写入并重启 containerd"
done

echo
echo "=== 等待 containerd 就绪 ==="
for i in $(seq 1 45); do
  PENDING=0
  for C in $(docker ps --filter 'label=io.x-k8s.kind.cluster' --format '{{.Names}}'); do
    ST=$(docker exec "$C" systemctl is-active containerd 2>/dev/null)
    [ "$ST" = "active" ] || PENDING=$((PENDING + 1))
  done
  [ "$PENDING" -eq 0 ] && break
  sleep 2
done

echo
echo "=== containerd 状态 ==="
FAILED=0
for C in $(docker ps --filter 'label=io.x-k8s.kind.cluster' --format '{{.Names}}'); do
  ST=$(docker exec "$C" systemctl is-active containerd 2>&1)
  printf "  %-40s %s\n" "$C" "$ST"
  [ "$ST" = "active" ] || FAILED=$((FAILED + 1))
done

echo
echo "=== 验证配置 ==="
for C in ops-mgmt-control-plane biz-prod-regiona-control-plane biz-prod-regionb-control-plane; do
  N=$(docker exec "$C" sh -c 'grep -c "registry.mirrors" /etc/containerd/config.toml' 2>/dev/null)
  S=$(docker exec "$C" sh -c 'grep -o "sandbox_image = .*" /etc/containerd/config.toml' 2>/dev/null)
  printf "  %-38s mirrors段=%s  %s\n" "$C" "${N:-0}" "${S:-<缺失>}"
done

echo
if [ "$FAILED" -eq 0 ]; then
  echo "结果: 全部节点的 containerd 已 active"
else
  echo "结果: $FAILED 个节点的 containerd 未就绪"
  exit 1
fi
