#!/usr/bin/env bash
# ============================================================
# campus-keepalive 安装/升级脚本（在香橙派上以 root 执行）
#
#   sudo ./install.sh
#
# 幂等：重复执行只更新程序与 unit，保留已有配置。
# ============================================================
set -euo pipefail

SRC=$(cd "$(dirname "$0")" && pwd)
PREFIX=${PREFIX:-/opt/campus-keepalive}
CONFDIR=${CONFDIR:-/etc/campus-keepalive}
LOGDIR=${LOGDIR:-/var/log/campus-keepalive}

if [[ $EUID -ne 0 ]]; then
    echo "请用 root 执行：sudo $0" >&2
    exit 1
fi

missing=()
for c in curl jq systemctl flock; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
done
if (( ${#missing[@]} )); then
    echo "缺少依赖: ${missing[*]}" >&2
    echo "Ubuntu/Debian: apt update && apt install -y curl jq util-linux" >&2
    exit 1
fi

install -d -m 755 "$PREFIX" "$LOGDIR"
install -m 755 "$SRC/campus-keepalive.sh" "$PREFIX/campus-keepalive.sh"
# 告警隧道（可选组件：EasyTier 容器 + mkcert 根证书）
if [[ -d "$SRC/tunnel" ]]; then
    install -d -m 755 "$PREFIX/tunnel"
    install -m 755 "$SRC/tunnel"/*.sh "$PREFIX/tunnel/" 2>/dev/null || true
fi
# Kuma 证书根 CA（可选；自签/mkcert 证书才需要，仓库里不提供）
shopt -s nullglob
for ca in "$SRC"/*.crt; do
    install -m 644 "$ca" "$PREFIX/"
done
shopt -u nullglob
install -m 644 "$SRC/campus-keepalive.service" /etc/systemd/system/campus-keepalive.service
install -m 644 "$SRC/campus-keepalive.timer" /etc/systemd/system/campus-keepalive.timer
install -m 644 "$SRC/logrotate.conf" /etc/logrotate.d/campus-keepalive

install -d -m 700 "$CONFDIR"
if [[ -f "$CONFDIR/config.env" ]]; then
    echo "保留已有配置：$CONFDIR/config.env"
elif [[ -f "$SRC/config.env" ]]; then
    install -m 600 "$SRC/config.env" "$CONFDIR/config.env"
    echo "已写入配置：$CONFDIR/config.env（来自 $SRC/config.env）"
else
    install -m 600 "$SRC/config.env.example" "$CONFDIR/config.env"
    echo "已写入配置模板：$CONFDIR/config.env"
fi
chmod 600 "$CONFDIR/config.env" 2>/dev/null || true
if ! grep -q '^USERID=.\+' "$CONFDIR/config.env"; then
    echo "提示：请先在 $CONFDIR/config.env 里填写 USERID / PASSWD 与告警渠道"
fi

systemctl daemon-reload
systemctl enable campus-keepalive.timer >/dev/null
systemctl restart campus-keepalive.timer

echo
echo "安装完成。常用命令："
echo "  systemctl status campus-keepalive.timer --no-pager"
echo "  journalctl -u campus-keepalive.service -n 50 --no-pager"
echo "  tail -f $LOGDIR/keepalive.log"
echo "  $PREFIX/campus-keepalive.sh --status"
