#!/usr/bin/env bash
# 只部署跳转服务，不写任何 frp 配置文件。
#
#   sudo bash install.sh            # 安装 / 更新
#   sudo bash install.sh --remove   # 停用并删除 unit（保留 py 文件）
#
# 做的事：装 redirect_server.py -> 写 systemd unit -> 启动 -> 自检 ->
#        只读检查 frps.toml 的 vhostHTTPPort -> 打印你需要自己加到 frpc.toml 的内容
set -euo pipefail

FRP_DIR="${FRP_DIR:-/opt/frp}"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT=/etc/systemd/system/frp-redirect.service
UNIT_NAME=frp-redirect
LISTEN_PORT=8080
PROBE_HOST="${PROBE_HOST:-app1.example.com}"

usage() {
  cat <<'EOF'
用法：
  sudo bash install.sh            安装 / 更新跳转服务
  sudo bash install.sh --remove   停用并删除 systemd unit（保留 py 文件）
  bash install.sh --help          显示本帮助

环境变量：
  FRP_DIR       frp 安装目录，默认 /opt/frp
  PROBE_HOST    自检用的域名，默认 app1.example.com

脚本不会修改 frpc.toml / frps.toml，只会只读检查后者。
EOF
}

MODE=install
case "${1:-}" in
  --remove) MODE=remove ;;
  ""|--install) MODE=install ;;
  -h|--help) usage; exit 0 ;;
  *) echo "未知参数：$1（用 --help 查看用法）" >&2; exit 64 ;;
esac

ok()     { printf '\033[32m  ok\033[0m  %s\n' "$*"; }
step()   { printf '\033[36m==>\033[0m %s\n' "$*"; }
warn()   { printf '\033[33mwarn\033[0m  %s\n' "$*"; }
die()    { printf '\033[31mfail\033[0m  %s\n\n' "$*" >&2; exit 1; }
indent() { sed 's/^/    /'; }

port_listening() { ss -lnt 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1$"; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行"

if [ "$MODE" = remove ]; then
  step "停用跳转服务"
  systemctl disable --now "$UNIT_NAME" 2>/dev/null || true
  rm -f "$UNIT"
  systemctl daemon-reload
  ok "已停止并删除 $UNIT"
  warn "$FRP_DIR/redirect_server.py 保留着，需要的话自行删除"
  warn "记得把 frpc.toml 里对应的 *-http 代理删掉，否则 frpc 连不上 8080"
  exit 0
fi

# ------------------------------------------------------------ 前置检查
step "前置检查"
[ -d "$FRP_DIR" ] || die "找不到 $FRP_DIR，用 FRP_DIR=/your/frp/path 指定"
[ -f "$SRC_DIR/redirect_server.py" ] || die "缺少 redirect_server.py"
[ -f "$SRC_DIR/frp-redirect.service" ] || die "缺少 frp-redirect.service"
command -v python3 >/dev/null 2>&1 || die "缺少 python3，先装：apt install -y python3"
command -v curl >/dev/null 2>&1 || die "缺少 curl"
ok "python3 = $(python3 -V 2>&1)"

if port_listening "$LISTEN_PORT" && ! systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
  die "127.0.0.1:$LISTEN_PORT 已被其它进程占用，先释放或改端口"
fi

# ------------------------------------------------------------ 装服务
step "部署跳转服务"
install -m 0755 "$SRC_DIR/redirect_server.py" "$FRP_DIR/redirect_server.py"
ok "$FRP_DIR/redirect_server.py"

sed "s#__FRP_DIR__#$FRP_DIR#g" "$SRC_DIR/frp-redirect.service" > "$UNIT"
ok "$UNIT"

systemctl daemon-reload
systemctl enable --now "$UNIT_NAME" >/dev/null 2>&1
systemctl restart "$UNIT_NAME"

for _ in $(seq 1 20); do
  port_listening "$LISTEN_PORT" && break
  sleep 0.5
done
port_listening "$LISTEN_PORT" \
  || die "跳转服务没起来，看日志：journalctl -u $UNIT_NAME -n 50 --no-pager"
ok "已监听 127.0.0.1:$LISTEN_PORT"

# ------------------------------------------------------------ 自检
step "本机自检"
expect="301 https://$PROBE_HOST/deep/path?x=1"
actual=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' \
         -H "Host: $PROBE_HOST" \
         "http://127.0.0.1:$LISTEN_PORT/deep/path?x=1" || true)
[ "$actual" = "$expect" ] || die "自检失败，期望 [$expect]，实际 [$actual]"
ok "带路径和参数：$actual"

expect_root="301 https://$PROBE_HOST/"
actual_root=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' \
         -H "Host: $PROBE_HOST" "http://127.0.0.1:$LISTEN_PORT/" || true)
[ "$actual_root" = "$expect_root" ] || die "根路径自检失败，实际 [$actual_root]"
ok "根路径：$actual_root"

# ------------------------------------------------------------ frps 只读检查
step "检查 frps 配置（只读）"
if [ -f "$FRP_DIR/frps.toml" ] \
   && grep -qE '^[[:space:]]*vhostHTTPPort[[:space:]]*=[[:space:]]*80([[:space:]]|$)' "$FRP_DIR/frps.toml"; then
  ok "vhostHTTPPort = 80 已配置"
  if port_listening 80; then
    ok "frps 正在监听 80"
  else
    warn "配置里有，但 80 没在监听，重启生效：systemctl restart frps"
  fi
else
  warn "frps.toml 里没有 vhostHTTPPort = 80，80 端口不会有人监听"
  warn "在 frps.toml 顶层（与 bindPort 同级，别放进 [[xxx]] 表里）加："
  echo "        vhostHTTPPort = 80"
  warn "然后 systemctl restart frps"
fi

# ------------------------------------------------------------ 交给你手动做
printf '\n'
step "跳转服务就绪。frpc 这部分需要你自己加："
printf '\n'
printf '把下面这段追加到 %s 末尾，然后 systemctl restart frpc\n\n' "$FRP_DIR/frpc.toml"
if [ -f "$SRC_DIR/frpc-http-redirect.snippet.toml" ]; then
  indent < "$SRC_DIR/frpc-http-redirect.snippet.toml"
else
  indent <<'EOF'
[[proxies]]
name = "app1-http"
type = "http"
customDomains = ["app1.example.com"]
localIP = "127.0.0.1"
localPort = 8080
EOF
fi
printf '\n'
printf '改完验证：\n'
printf '    curl -I http://%s\n' "$PROBE_HOST"
printf '\n'
printf '期望 301 + Location: https://...。不通就这样排查：\n'
printf '    journalctl -u %s -n 50 --no-pager\n' "$UNIT_NAME"
printf '    journalctl -u frpc  -n 50 --no-pager\n'
printf '\n'
