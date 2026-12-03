#!/usr/bin/env bash
# 把内网 Uptime Kuma 经 EasyTier 组网隧道暴露到宿主机本地端口。
#
# 背景：Kuma 在另一个内网（例如 192.168.1.10:443），保活机器所在网络不可直达。
# 如果保活机器自己就和 Kuma 在同一个网段，直接在宿主机起 tun 会把这个网段的
# 路由抢走（SSH 会断），所以把 EasyTier 放进独立网络命名空间的容器，
# 只把 Kuma 的 443 端口以端口转发的方式暴露到宿主机 127.0.0.1:<本地端口>。
#
# 用法（全部通过环境变量传参，脚本里不含任何密钥）：
#   sudo EASYTIER_NETWORK=<网络名> \
#        EASYTIER_SECRET=<网络密钥> \
#        EASYTIER_PEER_HOST=<中继/peer 地址> \
#        KUMA_TARGET=<kuma内网IP>:443 \
#        [KUMA_HOSTNAME=<kuma域名，用于最后自检>] \
#        [KUMA_CA_FILE=/path/kuma-ca.crt] \
#        bash setup-tunnel.sh
#
# 幂等：可重复执行，容器会被重建。
set -euo pipefail

NAME="${EASYTIER_CONTAINER:-et-kuma-tun}"
IMAGE="${EASYTIER_IMAGE:-easytier/easytier:latest}"

NETWORK="${EASYTIER_NETWORK:-}"
SECRET="${EASYTIER_SECRET:-}"
PEER_HOST="${EASYTIER_PEER_HOST:-}"
PEER_PORT="${EASYTIER_PEER_PORT:-11010}"
TARGET="${KUMA_TARGET:-}"
HOST_PORT="${KUMA_LOCAL_PORT:-18443}"
KUMA_HOSTNAME="${KUMA_HOSTNAME:-}"
CA_FILE="${KUMA_CA_FILE:-$(cd "$(dirname "$0")/.." && pwd)/kuma-ca.crt}"

need() { [[ -n "${!1:-}" ]] || { echo "缺少环境变量 $1" >&2; exit 1; }; }
need EASYTIER_NETWORK; need EASYTIER_SECRET; need EASYTIER_PEER_HOST; need KUMA_TARGET

if [[ $EUID -ne 0 ]]; then echo "请用 root 运行" >&2; exit 1; fi

echo "==> 重建容器 $NAME"
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --restart unless-stopped \
    --cap-add NET_ADMIN --device /dev/net/tun \
    -p "127.0.0.1:${HOST_PORT}:${HOST_PORT}" \
    "$IMAGE" \
    --network-name "$NETWORK" --network-secret "$SECRET" \
    -p "tcp://${PEER_HOST}:${PEER_PORT}" -p "udp://${PEER_HOST}:${PEER_PORT}" \
    --dhcp \
    --port-forward "tcp://0.0.0.0:${HOST_PORT}/${TARGET}" >/dev/null
echo "    容器已启动：127.0.0.1:${HOST_PORT} -> ${TARGET}"

echo "==> 信任 Kuma 证书的根 CA（自签/mkcert 证书需要）"
if [[ -f "$CA_FILE" ]]; then
    install -m 644 "$CA_FILE" /usr/local/share/ca-certificates/kuma-ca.crt
    update-ca-certificates >/dev/null
    echo "    已安装 $CA_FILE"
else
    echo "    未找到 $CA_FILE，跳过（若 Kuma 用公共证书可忽略）"
fi

if [[ -z "$KUMA_HOSTNAME" ]]; then
    echo "==> 未提供 KUMA_HOSTNAME，跳过自检"
    exit 0
fi

echo "==> 等待隧道就绪（最多 30s）"
for _ in $(seq 1 30); do
    if curl -fsS --max-time 5 --connect-to "${KUMA_HOSTNAME}:443:127.0.0.1:${HOST_PORT}" \
        -o /dev/null "https://${KUMA_HOSTNAME}/" 2>/dev/null; then
        echo "    隧道可用"
        exit 0
    fi
    sleep 1
done

echo "    隧道 30s 内未就绪，排查：" >&2
echo "      docker logs --tail 50 $NAME" >&2
echo "      docker exec $NAME ip route" >&2
exit 1
