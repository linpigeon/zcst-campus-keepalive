#!/usr/bin/env bash
# ============================================================
# 校园网保活脚本（城市热点 Dr.COM ePortal）
#
# 原理:
#   1) 用 http://1.1.1.1/ 探测: 在线=301, 离线=302 到 portalScript.do
#   2) 离线时从 302 Location 里取当前 wlanuserip/wlanacname/mac/vlan
#   3) 调 /quickauth.do 登录（仅凭 HTTP 参数里的 mac，不改网卡 MAC）
#   4) 在线时按 REFRESH_INTERVAL 定期重登录续期（接口幂等，实测不断网）
#
# 用法:
#   campus-keepalive.sh             # 常规: 探测 -> 按需登录/续期
#   campus-keepalive.sh --status    # 只探测并打印状态
#   campus-keepalive.sh --force-login
#   campus-keepalive.sh --logout
#   campus-keepalive.sh --dry-run   # 只探测，不真正发登录请求
# ============================================================
set -uo pipefail

CONF="${CAMPUS_CONF:-/etc/campus-keepalive/config.env}"
if [[ -r "$CONF" ]]; then
    # shellcheck disable=SC1090
    source "$CONF"
fi

PORTAL_IP="${PORTAL_IP:-172.32.253.17}"
ACIP="${ACIP:-172.32.253.2}"
ACNAME="${ACNAME:-VBRAS-ZHKJ1}"
GROUPID="${GROUPID:-2}"
VLAN="${VLAN:-12201384}"
# NAT 后的出口地址：能自动发现/更新，这里只是首次在线续期时的兜底值
WLANUSERIP="${WLANUSERIP:-}"
MAC="${MAC:-}"   # 必须来自配置：路由器克隆的那块网卡的 MAC
USERID="${USERID:-}"
PASSWD="${PASSWD:-}"
IFACE="${IFACE:-eth0}"
PROBE_URL="${PROBE_URL:-http://1.1.1.1/}"
PROBE_URL_ALT="${PROBE_URL_ALT:-}"  # 可选: 备用探测地址（也是裸 IP），主地址无响应时复核用
PROBE_TIMEOUT="${PROBE_TIMEOUT:-5}"
PING_CHECK="${PING_CHECK:-1}"      # HTTP 探测无响应时，用 ICMP 判断本机到网关是否可达
PING_TARGET="${PING_TARGET:-}"     # 空=自动取默认路由网关
REFRESH_INTERVAL="${REFRESH_INTERVAL:-1800}"
ALERT_TYPE="${ALERT_TYPE:-none}"      # none|bark|kuma|webhook|cmd
ALERT_URL="${ALERT_URL:-}"
ALERT_HEARTBEAT_URL="${ALERT_HEARTBEAT_URL:-}"   # 可选: 每轮成功时 ping（Kuma push 型死信告警）
ALERT_CONNECT_TO="${ALERT_CONNECT_TO:-}"         # 可选: 改写告警请求的连接目标，形如 host:port:host2:port2
                                                 # 例: uptime.example.com:443:127.0.0.1:18443（Kuma 在内网/VPN 后，本地有端口转发时）
ALERT_COOLDOWN="${ALERT_COOLDOWN:-1800}"
LOG_DIR="${LOG_DIR:-/var/log/campus-keepalive}"
STATE_DIR="${STATE_DIR:-/var/lib/campus-keepalive}"
LOG="$LOG_DIR/keepalive.log"
STATE="$STATE_DIR/state"
PENDING="$STATE_DIR/pending-alert"
LOCK="${LOCK:-/run/campus-keepalive.lock}"
UA="${UA:-Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36}"

UID_CLEAN="${USERID%%@*}"
LAST_USERIP=""
DRY_RUN=0
ACTION="run"

# ---------- 工具函数 ----------
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }
echo_log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

state_get() { grep -m1 "^$1=" "$STATE" 2>/dev/null | cut -d= -f2-; }
state_set() {
    local k="$1" v="$2" tmp
    tmp=$(mktemp)
    if [[ -f "$STATE" ]]; then grep -v "^${k}=" "$STATE" > "$tmp" 2>/dev/null || true; fi
    printf '%s=%s\n' "$k" "$v" >> "$tmp"
    mv "$tmp" "$STATE"
}

rotate_log() {
    local size
    [[ -f "$LOG" ]] || return 0
    size=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    if (( size > 5242880 )); then
        mv -f "$LOG" "$LOG.1" 2>/dev/null || true
    fi
}

# ---------- 探测 ----------
# 返回: 0=在线  1=离线(已填好 P_* 参数)  2=网络不可达
P_WLANUSERIP=""; P_WLANACNAME=""; P_MAC=""; P_VLAN=""; P_HOSTNAME=""

# 从门户 302 的 Location 里取出本轮认证参数
parse_portal_redirect() {
    local loc="$1"
    P_WLANUSERIP=$(printf '%s' "$loc" | sed -n 's/.*[?&]wlanuserip=\([^&]*\).*/\1/p' | head -1)
    P_WLANACNAME=$(printf '%s' "$loc" | sed -n 's/.*[?&]wlanacname=\([^&]*\).*/\1/p' | head -1)
    P_MAC=$(printf '%s' "$loc" | sed -n 's/.*[?&]mac=\([^&]*\).*/\1/p' | head -1)
    P_VLAN=$(printf '%s' "$loc" | sed -n 's/.*[?&]vlan=\([^&]*\).*/\1/p' | head -1)
    P_HOSTNAME=$(printf '%s' "$loc" | sed -n 's/.*[?&]hostname=\([^&]*\).*/\1/p' | head -1)
}

# 本机到网关（默认路由）是否可达：用来区分「认证失效」和「路由器整机掉线」
gateway_alive() {
    local gw="$PING_TARGET"
    if [[ -z "$gw" ]]; then
        gw=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
    fi
    [[ -n "$gw" ]] || return 1
    ping -c 1 -W 2 -I "$IFACE" "$gw" >/dev/null 2>&1
}

probe() {
    local srcip out code loc
    srcip=$(ip -4 -o addr show "$IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
    if [[ -z "$srcip" ]]; then
        log "网卡 $IFACE 没有 IPv4 地址"
        return 2
    fi
    out=$(curl -s --noproxy '*' --interface "$srcip" -o /dev/null \
        -w '%{http_code}|%{redirect_url}' --max-time "$PROBE_TIMEOUT" "$PROBE_URL" 2>/dev/null)
    code="${out%%|*}"
    loc="${out#*|}"
    case "$code" in
        302)
            if [[ "$loc" == *"$PORTAL_IP"* && "$loc" == *portalScript* ]]; then
                parse_portal_redirect "$loc"
                return 1
            fi
            return 0 ;;
        200|204|301) return 0 ;;
        000|"")
            # 主探测地址没响应：先用备用裸 IP 端点复核，避免单个地址被墙导致误判
            if [[ -n "$PROBE_URL_ALT" ]]; then
                out=$(curl -s --noproxy '*' --interface "$srcip" -o /dev/null \
                    -w '%{http_code}|%{redirect_url}' --max-time "$PROBE_TIMEOUT" "$PROBE_URL_ALT" 2>/dev/null)
                code="${out%%|*}"; loc="${out#*|}"
                case "$code" in
                    302)
                        if [[ "$loc" == *"$PORTAL_IP"* && "$loc" == *portalScript* ]]; then
                            parse_portal_redirect "$loc"
                            return 1
                        fi
                        return 0 ;;
                    000|"") ;;
                    *) return 0 ;;
                esac
            fi
            # 再不行就看 LAN：网关可达 => 只是认证掉了，按离线处理走重认证；
            # 网关也不可达 => 真·网络不通（路由器没电/拔线），重认证也没用，退避即可。
            if (( PING_CHECK )) && gateway_alive; then
                log "HTTP 探测无响应(code=$code)但网关可达，按掉线处理并尝试重认证"
                return 1
            fi
            return 2 ;;
        *) return 0 ;;
    esac
}

# ---------- 登录 ----------
# 输出: 服务端返回的 JSON；返回码: 0=成功 1=服务端拒绝 2=参数获取失败
do_login() {
    local wlanuserip="${1:-$P_WLANUSERIP}"
    local acname="${2:-${P_WLANACNAME:-$ACNAME}}"
    local mac="${3:-${P_MAC:-$MAC}}"
    local vlan="${4:-${P_VLAN:-$VLAN}}"
    local q js ts uuid pid resp code

    # 在线续期时没有 302 可解析：依次回退到上次记录 / 配置兜底
    if [[ -z "$wlanuserip" ]]; then
        wlanuserip=$(state_get last_userip)
    fi
    if [[ -z "$wlanuserip" ]]; then
        wlanuserip="$WLANUSERIP"
    fi

    if [[ -z "$wlanuserip" ]]; then
        log "登录失败: 拿不到 wlanuserip"
        return 2
    fi
    LAST_USERIP="$wlanuserip"
    q="wlanacip=${ACIP}&wlanuserip=${wlanuserip}&wlanacname=${acname}&mac=${mac}&version=0&selfTicket=&macChange=false&dropLogCheck=-1&vlan=${vlan}&groupId=${GROUPID}&userId=${USERID}@zk"
    js=$(curl -s -A "$UA" --max-time 10 "http://${PORTAL_IP}/PortalJsonAction.do?${q}&viewStatus=1" 2>/dev/null)
    ts=$(printf '%s' "$js" | jq -r '.portalconfig.timestamp // empty' 2>/dev/null)
    uuid=$(printf '%s' "$js" | jq -r '.portalconfig.uuid // empty' 2>/dev/null)
    pid=$(printf '%s' "$js" | jq -r '.portalconfig.id // 1' 2>/dev/null)
    [[ -z "$ts" || -z "$uuid" ]] && { log "登录失败: PortalJsonAction 取参失败"; return 2; }

    if (( DRY_RUN )); then
        echo '{"code":"0","message":"dry-run"}'
        return 0
    fi

    resp=$(curl -s -A "$UA" --max-time 15 --get \
        --data-urlencode "userid=$UID_CLEAN" \
        --data-urlencode "passwd=$PASSWD" \
        --data-urlencode "wlanuserip=$wlanuserip" \
        --data-urlencode "wlanuseripv6=" \
        --data-urlencode "wlanacname=$acname" \
        --data-urlencode "wlanacIp=$ACIP" \
        --data-urlencode "ssid=" \
        --data-urlencode "vlan=$vlan" \
        --data-urlencode "mac=$mac" \
        --data-urlencode "version=0" \
        --data-urlencode "portalpageid=$pid" \
        --data-urlencode "validateCode=" \
        --data-urlencode "timestamp=$ts" \
        --data-urlencode "uuid=$uuid" \
        --data-urlencode "portaltype=1" \
        --data-urlencode "bindCtrlId=" \
        --data-urlencode "validateType=0" \
        --data-urlencode "bindOperatorType=2" \
        --data-urlencode "sendFttrNotice=0" \
        --data-urlencode "skipTemporaryAccountCheck=false" \
        --data-urlencode "token3gpp=" \
        --data-urlencode "noBindMac=0" \
        --data-urlencode "roleGroupId=" \
        --data-urlencode "roleClassId=" \
        --data-urlencode "testGateWay=" \
        --data-urlencode "skipOverTopLimit=0" \
        "http://${PORTAL_IP}/quickauth.do" 2>/dev/null)
    echo "$resp"
    code=$(printf '%s' "$resp" | jq -r '.code // empty' 2>/dev/null)
    if [[ "$code" == "0" ]]; then
        state_set last_userip "$wlanuserip"
        return 0
    fi
    return 1
}

do_logout() {
    local wlanuserip="${P_WLANUSERIP:-$(state_get last_userip)}"
    local acname="${P_WLANACNAME:-$ACNAME}"
    local resp
    [[ -z "$wlanuserip" ]] && wlanuserip="$WLANUSERIP"
    resp=$(curl -s -A "$UA" --max-time 15 -X POST "http://${PORTAL_IP}/quickauthdisconn.do" \
        --data-urlencode "wlanacip=$ACIP" \
        --data-urlencode "wlanuserip=$wlanuserip" \
        --data-urlencode "groupId=$GROUPID" \
        --data-urlencode "wlanacname=$acname" \
        --data-urlencode "rand=0.$RANDOM$RANDOM" 2>/dev/null)
    echo "$resp"
    [[ "$(printf '%s' "$resp" | jq -r '.code // empty' 2>/dev/null)" == "0" ]]
}

# ---------- 告警 ----------
alert_push() {
    local title="$1" msg="$2" st="${3:-down}" et em base
    local -a extra=()
    [[ -n "$ALERT_CONNECT_TO" ]] && extra=(--connect-to "$ALERT_CONNECT_TO")
    case "$ALERT_TYPE" in
        none) return 0 ;;
        bark)
            et=$(printf '%s' "$title" | jq -sRr @uri)
            em=$(printf '%s' "$msg" | jq -sRr @uri)
            curl -fsS --max-time 10 "https://api.day.app/${ALERT_URL}/${et}/${em}" >/dev/null 2>&1 || return 1 ;;
        kuma)
            # Uptime Kuma Push 型：status=up 正常 / status=down 触发通知。
            # ALERT_URL 带不带 ?xxx 都行，这里只取路径部分。
            em=$(printf '%s' "$msg" | jq -sRr @uri)
            base="${ALERT_URL%%\?*}"
            curl -fsS --max-time 10 "${extra[@]}" "${base}?status=${st}&msg=${em}&ping=" >/dev/null 2>&1 || return 1 ;;
        webhook)
            curl -fsS --max-time 10 "${extra[@]}" -X POST -H 'Content-Type: application/json' \
                --data "$(jq -cn --arg t "$title" --arg m "$msg" --arg s "$st" '{title:$t,msg:$m,status:$s}')" \
                "$ALERT_URL" >/dev/null 2>&1 || return 1 ;;
        cmd)
            bash -c "$ALERT_URL '$title: $msg'" </dev/null >/dev/null 2>&1 || return 1 ;;
        *) return 0 ;;
    esac
    return 0
}

alert() {
    local title="$1" msg="$2" st="${3:-down}" now last
    [[ "$ALERT_TYPE" == "none" ]] && return 0
    now=$(date +%s)
    # 冷却只约束「故障」告警；「恢复」必须及时送达，否则 Kuma 会一直显示 down
    if [[ "$st" == "down" ]]; then
        last=$(state_get last_alert); last=${last:-0}
        (( now - last < ALERT_COOLDOWN )) && return 0
    fi
    state_set last_alert "$now"
    if ! alert_push "$title" "$msg" "$st"; then
        printf '%s|%s|%s|%s\n' "$now" "$st" "$title" "$msg" >> "$PENDING"
        log "告警发送失败，已排队待补发"
    fi
}

flush_pending() {
    [[ -s "$PENDING" ]] || return 0
    local tmp line st title msg
    tmp=$(mktemp)
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        st="${line#*|}"; st="${st%%|*}"
        title="${line#*|*|}"; title="${title%%|*}"
        msg="${line#*|*|*|}"
        if ! alert_push "$title" "$msg" "$st"; then
            printf '%s\n' "$line" >> "$tmp"
        fi
    done < "$PENDING"
    if [[ -s "$tmp" ]]; then mv "$tmp" "$PENDING"; else rm -f "$tmp" "$PENDING"; fi
}

# 心跳（死信告警）: 路由器整机掉线时，香橙派本身也没有外网，无法主动告警。
# 由外部服务（如 Uptime Kuma Push 监控）判定「心跳缺失」并报警。
heartbeat() {
    [[ -z "$ALERT_HEARTBEAT_URL" ]] && return 0
    local -a extra=()
    local base ip msg em
    [[ -n "$ALERT_CONNECT_TO" ]] && extra=(--connect-to "$ALERT_CONNECT_TO")
    # ALERT_HEARTBEAT_URL 只提供路径（token），查询串由这里统一拼，
    # 这样 Kuma 历史里能直接看到当前出口地址，例如 msg=在线(203.0.113.7)
    base="${ALERT_HEARTBEAT_URL%%\?*}"
    ip=$(state_get last_userip); ip=${ip:-$P_WLANUSERIP}
    if [[ -n "$ip" ]]; then msg="在线($ip)"; else msg="在线"; fi
    em=$(printf '%s' "$msg" | jq -sRr @uri)
    curl -fsS --max-time 10 "${extra[@]}" "${base}?status=up&msg=${em}&ping=" >/dev/null 2>&1 \
        || log "心跳上报失败"
}

# ---------- 主流程 ----------
run_once() {
    local st resp login_rc fails now last_login lu lc lm lv
    probe; st=$?

    case "$st" in
        0)
            now=$(date +%s)
            state_set last_ok "$now"
            heartbeat
            last_login=$(state_get last_login); last_login=${last_login:-0}
            if (( now - last_login >= REFRESH_INTERVAL )); then
                if resp=$(do_login); then
                    state_set last_login "$now"
                    log "续期成功 userip=$(state_get last_userip)"
                else
                    log "续期失败: $(printf '%s' "$resp" | head -c 300)"
                fi
            fi
            if [[ "$(state_get down)" == "1" ]]; then
                state_set down 0
                state_set fails 0
                log "网络已恢复"
                alert "校园网已恢复" "出口已恢复上网（自动登录成功）" up
                flush_pending
            fi
            ;;
        1)
            lu="${P_WLANUSERIP:-$(state_get last_userip)}"; lu="${lu:-$WLANUSERIP}"
            lc="${P_WLANACNAME:-$ACNAME}"; lm="${P_MAC:-$MAC}"; lv="${P_VLAN:-$VLAN}"
            log "检测到离线: userip=$lu ac=$lc mac=$lm vlan=$lv hostname=$P_HOSTNAME"
            resp=$(do_login); login_rc=$?
            if (( login_rc == 0 )); then
                sleep 2
                probe; st=$?
                if (( st == 0 )); then
                    now=$(date +%s)
                    state_set last_login "$now"
                    state_set down 0
                    state_set fails 0
                    state_set last_ok "$now"
                    state_set last_ok_ip "$P_WLANUSERIP"
                    state_set last_userip "$P_WLANUSERIP"
                    log "自动登录成功，网络已恢复"
                    alert "校园网已恢复" "自动登录成功，出口 ${P_WLANUSERIP} 恢复上网" up
                    flush_pending
                else
                    fails=$(( $(state_get fails) + 1 ))
                    state_set fails "$fails"
                    log "登录返回成功但探测仍离线（第 $fails 次）"
                fi
            else
                fails=$(( $(state_get fails) + 1 ))
                state_set fails "$fails"
                state_set down 1
                log "登录失败（第 $fails 次）: $(printf '%s' "$resp" | head -c 300)"
                if (( fails >= 3 )); then
                    alert "校园网保活失败" "连续 ${fails} 次登录失败，请检查账号/密码或门户接口" down
                fi
            fi
            ;;
        *)
            fails=$(( $(state_get fails) + 1 ))
            state_set fails "$fails"
            log "网络不可达（门户不可达，第 $fails 次），路由器可能掉线"
            if (( fails >= 3 )); then
                alert "校园网不可达" "连续 ${fails} 轮探测不到门户/网关，可能是路由器掉线或断电，请检查路由器" down
            fi
            ;;
    esac
}

# ---------- 入口 ----------
while (( $# )); do
    case "$1" in
        --status) ACTION="status" ;;
        --dry-run) DRY_RUN=1 ;;
        --force-login) ACTION="login" ;;
        --logout) ACTION="logout" ;;
        --test-alert) ACTION="test-alert" ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
    shift
done

mkdir -p "$LOG_DIR" "$STATE_DIR" || exit 1
rotate_log

# 防止 timer 重叠
exec 9>"$LOCK" 2>/dev/null || true
if [[ "$ACTION" == "run" ]]; then
    # 定时任务: 抢不到锁就跳过这一轮, 每分钟还有下一次
    if ! flock -n 9; then
        log "上一轮仍在运行，跳过"
        exit 0
    fi
else
    # 人工命令: 等一会儿再拿锁, 不要静默退出让人一脸懵
    if ! flock -w 20 9; then
        echo_log "另一轮保活正在运行，等了 20 秒仍未拿到锁，请稍后再试" >&2
        exit 1
    fi
fi

if [[ -z "$USERID" || -z "$PASSWD" ]]; then
    log "配置缺少 USERID 或 PASSWD"
    echo_log "配置缺少 USERID 或 PASSWD（$CONF）"
    exit 1
fi

case "$ACTION" in
    status)
        probe; st=$?
        case $st in
            0) echo "在线" ;;
            1) echo "离线: userip=$P_WLANUSERIP ac=$P_WLANACNAME mac=$P_MAC vlan=$P_VLAN" ;;
            *) echo "网络不可达（门户不可达）" ;;
        esac
        ;;
    login)
        probe >/dev/null 2>&1
        do_login | jq -c '{code,message,userId,groupId}' 2>/dev/null
        ;;
    logout)
        probe >/dev/null 2>&1
        do_logout | jq -c '{code,message}' 2>/dev/null
        ;;
    test-alert)
        if [[ "$ALERT_TYPE" == "none" || -z "$ALERT_URL" ]]; then
            echo "告警未配置：ALERT_TYPE=$ALERT_TYPE ALERT_URL=${ALERT_URL:-空}（$CONF）"
            exit 1
        fi
        if alert_push "校园网保活·测试" "这是一条测试告警，收到说明通道可用" up; then
            echo "已通过 $ALERT_TYPE 发送"
            heartbeat
        else
            echo "发送失败，检查 ALERT_URL / 网络"
            exit 1
        fi
        ;;
    run)
        run_once
        ;;
esac
