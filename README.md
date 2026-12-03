# 珠海科技学院校园网保活

跑在香橙派（`orangepizero3`）上的校园网（城市热点 Dr.COM ePortal）自动保活脚本。
systemd timer 每分钟探测一次网络状态，认证失效就自动重新登录，
并把「离线 / 恢复 / 登录失败 / 心跳缺失」等事件推到手机。

背景：校园网只认一个设备，宿舍路由器克隆了笔记本网卡 MAC 去过认证，
一旦门户把会话踢掉（或路由器重启），宿舍所有设备就一起断网，而人往往不在现场。
让一台常开的小机器（下称「保活机」）替路由器「续命」——不改网卡 MAC，
仅凭认证 URL 里的 `mac` 参数就能重新登录，比每天手动点认证页靠谱。

本文区分两种故障状态：**离线** = 认证失效，请求被 302 到门户，脚本可自动重登恢复；
**不可达** = 网络本身不通，探测无响应，多为路由器/LAN 故障，脚本只能退避等待并告警。

## 为什么这样设计

| 结论 | 依据 |
|---|---|
| 只靠 HTTP 参数里的 `mac` 就能认证，不改网卡 MAC | 实测 `quickauth.do` 仅带 URL 里的 `mac` 即返回 `code 0` |
| 保活用「定时重登录」而不是 `reauth.do` | 实测已登录时 `reauth.do` 返回 `code 242 校园网在线账号匹配失败`；而 `quickauth.do` 幂等，在线重复登录不断网 |
| 探测用 `http://1.1.1.1/` 裸 IP，不用域名 | 离线时校园网劫持 DNS（域名会被解析到 `3.3.3.3`），域名探测不可靠 |
| HTTP 探测无响应时用 ICMP 探网关做二次判断 | 只看 HTTP 超时分不清「离线」和「不可达」：网关可达=按离线重认证，网关不可达=退避等待 |
| 离线判据看 302 的 `Location` 是否含 `portalScript.do` | 在线 301 到 https://1.1.1.1/，离线 302 到门户 `portalScript.do` 并带当前 `wlanuserip` |
| 每轮从 302 里现取 `wlanuserip/wlanacname/mac/vlan` | `wlanuserip` 是 NAT 后的出口地址，会变；写死会失效 |
| 绑定源地址 `--interface eth0` | 机器上可能有 VPN/隧道虚拟网卡，不绑定可能走错出口 |

## 文件

```
campus-keepalive.sh    主程序（探测/登录/注销/续期/告警/日志/文件锁）
config.env.example     配置模板
campus-keepalive.service / .timer   systemd 单元
logrotate.conf         日志轮转
install.sh             安装/升级
tunnel/setup-tunnel.sh EasyTier 隧道容器（宿主机端口转发到内网 Kuma）
```

安装后的位置：

| 路径 | 内容 |
|---|---|
| `/opt/campus-keepalive/campus-keepalive.sh` | 主程序 |
| `/etc/campus-keepalive/config.env` | 配置（600，含账号密码） |
| `/var/log/campus-keepalive/keepalive.log` | 运行日志（5MB 自动轮转） |
| `/var/lib/campus-keepalive/state` | 状态：`fails`、`down`、`last_login`、`last_ok`、`last_alert` |

## 安装

```bash
# 在目标机器上（root）
git clone https://github.com/<you>/zcst-campus-keepalive.git   # 或从 Gitea 克隆
cd zcst-campus-keepalive
cp config.env.example config.env
vi config.env          # 填账号、密码、MAC 等
sudo ./install.sh
```

`install.sh` 会：装文件到 `/opt` 与 `/etc`（已存在 `config.env` 则保留）、
装 systemd 单元、`daemon-reload`、`enable --now campus-keepalive.timer`。
首次安装时从当前目录的 `config.env` 写入 `/etc/campus-keepalive/config.env`（600）。

装完检查：

```bash
/opt/campus-keepalive/campus-keepalive.sh --status     # 在线 / 离线(带参) / 网络不可达
sudo tail -f /var/log/campus-keepalive/keepalive.log
systemctl list-timers campus-keepalive.timer --no-pager
```

## 配置（/etc/campus-keepalive/config.env）

改完不用重启，下一轮（≤60s）自动生效。

| 键 | 默认 | 说明 |
|---|---|---|
| `USERID` / `PASSWD` | — | 校园网账号（不带 `@zk`）与密码 |
| `MAC` | — | 认证用 MAC，路由器克隆的就是它 |
| `PORTAL_IP` / `ACIP` / `ACNAME` / `GROUPID` / `VLAN` | 见模板 | 门户侧参数，取自实际离线 302 的 URL |
| `WLANUSERIP` | 空 | 当前出口地址；正常会自动发现，只有「一直在线没见过 302」时才需要填 |
| `IFACE` | `eth0` | 绑定源地址的网卡 |
| `PROBE_URL` / `PROBE_TIMEOUT` | `http://1.1.1.1/` / `5` | 探测地址（裸 IP，避免 DNS 劫持）与超时 |
| `PROBE_URL_ALT` | 空 | 备用探测地址（裸 IP），主地址无响应时复核，防止单一探测点被拦截导致误判 |
| `PING_CHECK` | `1` | HTTP 探测无响应时是否用 ICMP 探网关来区分「离线 / 不可达」 |
| `PING_TARGET` | 空 | ICMP 目标，空=自动取默认路由网关 |
| `REFRESH_INTERVAL` | `1800` | 在线时每 N 秒重登录一次续期，`0` 关闭 |
| `ALERT_TYPE` / `ALERT_URL` | `none` | `bark` / `kuma` / `webhook` / `cmd` |
| `ALERT_HEARTBEAT_URL` | 空 | 可选，每轮在线时 ping 一次（Kuma Push 死信告警）；只填 token 路径，脚本自动拼 `?status=up&msg=在线(出口IP)&ping=` |
| `ALERT_CONNECT_TO` | 空 | 可选，`curl --connect-to` 格式，把告警连接改写到本地转发端口（Kuma 在内网/隧道后时用） |
| `ALERT_COOLDOWN` | `1800` | 同类告警最短间隔，避免重复刷屏 |

## 运行逻辑（每分钟一轮）

```
探测 1.1.1.1
├─ 在线(301/200) ── 记 last_ok；到点则重登录续期；若之前是 down 则告警「已恢复」
├─ 离线(302→portalScript.do) ── 取参 → quickauth.do 登录
│    ├─ code 0 且 2 秒后复测在线 → 记成功、告警「已恢复」
│    └─ 失败 → fails+1；连续 ≥3 次告警「保活失败」
└─ 不可达(超时/DNS) ── fails+1；连续 ≥3 次告警「不可达，可能路由器掉线」
```

并发保护：`flock` 单实例；定时轮次抢不到锁直接跳过，手动命令最多等 20 秒再执行。
告警发送失败会入队，恢复后补发。

## 告警说明（重要）

- **路由器正常、只是认证失效（离线）**：保活机有网，`bark/webhook/kuma` 能立刻推到手机。
- **路由器整机掉线/断电（不可达）**：保活机也断网，它**没法外发告警**——这是拓扑决定的，
  任何跑在这台机器上的程序都做不到。想覆盖这种场景，用 `ALERT_HEARTBEAT_URL`
  指向 Uptime Kuma 的 Push 监控地址，心跳缺失由 Kuma 服务器侧报警。
- 恢复后的补发：断网期间写入 `pending-alert` 的告警，会在恢复后统一补发。

### 接 Uptime Kuma（Kuma 在异地内网时）

如果 Kuma 与保活机不在同一可达网络（例如 Kuma 在另一个内网、只能经 EasyTier/WireGuard
这类组网访问），有两个选择：

1. **直接可达**：`ALERT_TYPE=kuma` + `ALERT_URL=<push 地址>` 即可。
2. **需经隧道**：用 `tunnel/setup-tunnel.sh` 把 EasyTier 放进独立网络命名空间的容器，
   只把 Kuma 的 443 端口转发到宿主机本地端口：

```
宿主机 127.0.0.1:18443 --(docker 发布)--> 容器内 EasyTier --(组网隧道)--> <kuma-host>:443
```

注意：**不要**直接在宿主机起 tun。如果保活机自己也处在与 Kuma 相同的内网网段，
宿主机 tun 会抢走该网段路由，把 SSH 一起断掉；容器独立 netns 就没有这个问题。

`/etc/campus-keepalive/config.env`：

```bash
ALERT_TYPE=kuma
ALERT_URL=https://<kuma-domain>/api/push/<push-token>
ALERT_HEARTBEAT_URL=https://<kuma-domain>/api/push/<push-token>
ALERT_CONNECT_TO=<kuma-domain>:443:127.0.0.1:18443
```

`ALERT_CONNECT_TO` 让 curl 改连本地端口，**仍按原域名做 SNI 与证书校验**，
因此不需要 `-k`，也不依赖本机 DNS（校园网离线时 DNS 会被劫持）。

一次性准备（重建容器 + 安装 Kuma 证书的根 CA + 自检）：

```bash
sudo EASYTIER_NETWORK=<网络名> EASYTIER_SECRET=<网络密钥> \
     EASYTIER_PEER_HOST=<中继地址> KUMA_TARGET=<kuma内网IP>:443 \
     KUMA_HOSTNAME=<kuma域名> bash tunnel/setup-tunnel.sh
```

Kuma 证书若是自签/开发证书（例如 `mkcert`），需要把签发它的根 CA 放到
`kuma-ca.crt`（默认与 `tunnel/` 同级），脚本会自动装进系统信任库。
仓库里**不包含**任何私人 CA，请自备。

Kuma 侧：新建 **Push** 监控，Heartbeat Interval 设 3 分钟、Retries `1~2`。脚本在线时每轮
上报 `status=up&msg=在线(出口IP)&ping=`，心跳停了就说明机器或路由器整机断了（死信告警）。

## 运维命令

```bash
/opt/campus-keepalive/campus-keepalive.sh --status        # 看状态
/opt/campus-keepalive/campus-keepalive.sh --force-login   # 立即登录（不看探测）
/opt/campus-keepalive/campus-keepalive.sh --logout        # 注销（调试用，会断整条出口）
/opt/campus-keepalive/campus-keepalive.sh --dry-run       # 只探测不发登录请求
/opt/campus-keepalive/campus-keepalive.sh --test-alert    # 发一条测试告警，验证通道
sudo systemctl restart campus-keepalive.timer
sudo journalctl -u campus-keepalive.service -n 50 --no-pager
```

## 实测验证过的场景

| 场景 | 结果 |
|---|---|
| 在线状态识别 | `301` → 在线 |
| `--force-login`（仅 HTTP 参数 MAC） | `code 0 Success`，出口可用 |
| 在线时重登录续期 | `code 0`，日志 `续期成功 userip=172.34.x.x`，不断网 |
| `--logout` 注销 | `code 0`，随即整条出口离线 |
| 离线后自动恢复 | 下一轮 timer（60s）识别 302 并自动登录，日志 `自动登录成功，网络已恢复`，外网 301 |
| 告警通道 | webhook 本地监听收到 `{"title":"校园网保活·测试","msg":"…"}` |
| Kuma 告警（经隧道） | `--test-alert` → `已通过 kuma 发送`；`--logout` 后 60s 内自动重登并推「已恢复」 |
| Kuma 心跳 | 在线每轮上报，本地抓包实测 URL 为 `?status=up&msg=%E5%9C%A8%E7%BA%BF(<出口IP>)&ping=` |
| 并发保护 | 两轮任务重叠时打印 `上一轮仍在运行，跳过`；手动命令最多等 20 秒拿锁，不会静默无输出 |

## 故障排查

| 现象 | 处理 |
|---|---|
| 一直「网络不可达」 | 先 ping 网关，多为路由器断电或掉线；恢复后自动继续 |
| 登录返回 242 / 其他 code | `--logout` 后 `--force-login`；确认账号没在别处占满（校园网一般最多 3 台） |
| 返回成功但仍离线 | 出口 `wlanuserip` 变了：脚本每轮自动取，若持续失败看日志里的 `userip` |
| 告警收不到 | `ALERT_TYPE`/`ALERT_URL` 是否填错；`--test-alert` 看输出；看 log 里「告警发送失败」 |
| 想验证自动登录 | `--logout` 断网 → 等下一轮 timer（≤60s）→ 看 log 出现「自动登录成功」 |
| log 出现「HTTP 探测无响应(code=000)但网关可达」 | 已按离线处理并发起重认证；若反复出现，检查 `PROBE_URL` 是否被拦截/被劫持 |
| log 出现「网络不可达…路由器可能掉线」 | 网关也 ping 不通，属于 LAN/路由器问题，脚本只退避不重认证 |

## 免责声明

仅用于自己宿舍网络的自动重认证，避免每次手动登录；不涉及绕过计费或破解。
不同学校的门户接口可能不同，脚本里的参数取自实测，换学校需要自己抓包替换。

## License

MIT
