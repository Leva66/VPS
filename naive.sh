#!/usr/bin/env bash
# NaiveProxy 服务端一键安装：klzgrad/forwardproxy (naive) + acme.sh
# 用法: bash install_naiveproxy.sh            安装 / 重新配置
#       bash install_naiveproxy.sh uninstall  卸载
set -euo pipefail

BIN=/usr/local/bin/caddy-naive
CONF=/etc/naiveproxy
WEB=/var/www/naive
UNIT=/etc/systemd/system/naiveproxy.service
ACME=/root/.acme.sh/acme.sh
RELEASE=https://github.com/klzgrad/forwardproxy/releases/latest/download/caddy-forwardproxy-naive.tar.xz

info() { echo -e "\033[32m[信息]\033[0m $*"; }
die()  { echo -e "\033[31m[错误]\033[0m $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "请用 root 运行"
command -v systemctl >/dev/null || die "需要 systemd"

if [[ ${1:-} == uninstall ]]; then
  systemctl disable --now naiveproxy 2>/dev/null || true
  if [[ -f $CONF/domain && -x $ACME ]]; then
    "$ACME" --remove -d "$(cat $CONF/domain)" --ecc || true
  fi
  rm -rf "$UNIT" "$BIN" "$CONF" "$WEB" /var/lib/naiveproxy
  systemctl daemon-reload
  userdel naive 2>/dev/null || true
  info "已卸载（acme.sh 本体保留）"
  exit 0
fi

# ---------- 输入 ----------
read -rp "域名（必须已解析到本机）: " DOMAIN
[[ $DOMAIN =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "域名格式不正确"
read -rp "邮箱（用于申请证书）: " EMAIL
[[ $EMAIL == *@*.* ]] || die "邮箱格式不正确"
read -rp "用户名（回车随机生成）: " USER_NAME
USER_NAME=${USER_NAME:-u$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')}
read -rp "密码（回车随机生成）: " PASS
PASS=${PASS:-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')}
[[ $USER_NAME =~ ^[A-Za-z0-9_-]+$ && $PASS =~ ^[A-Za-z0-9_-]+$ ]] \
  || die "用户名和密码只能用字母、数字、_ 和 -"

# ---------- 依赖 ----------
info "安装依赖..."
if command -v apt-get >/dev/null; then
  apt-get update -y
  apt-get install -y curl tar xz-utils socat openssl ca-certificates cron iproute2
  systemctl enable --now cron
elif command -v dnf >/dev/null; then
  dnf install -y curl tar xz socat openssl ca-certificates cronie iproute
  systemctl enable --now crond
else
  die "只支持 Debian / Ubuntu / RHEL 系"
fi

# ---------- 检查解析和端口 ----------
MY4=$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)
DNS4=$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u || true)
if [[ -n $MY4 ]] && ! grep -qxF "$MY4" <<<"$DNS4"; then
  echo "警告：域名解析为 [${DNS4:-无}]，本机 IPv4 是 $MY4（Cloudflare 请关闭小云朵）"
  read -rp "仍然继续？[y/N] " GO_ON
  [[ $GO_ON == [yY] ]] || exit 1
fi

systemctl stop naiveproxy 2>/dev/null || true
for p in 80 443; do
  if [[ -n $(ss -Hltn "sport = :$p") ]]; then
    die "TCP $p 端口被占用，请先停掉占用它的程序（ss -ltnp 查看）"
  fi
done

# SSH: 放行 22，以及当前 SSH 会话实际使用的端口
SSH_PORT=$(awk '{print $4}' <<<"${SSH_CONNECTION:-}")
SSH_PORT=${SSH_PORT:-22}
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 22/tcp; ufw allow "$SSH_PORT/tcp"
  ufw allow 80/tcp; ufw allow 443/tcp; ufw allow 443/udp
fi
if systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-port=22/tcp --add-port="$SSH_PORT/tcp"
  firewall-cmd --permanent --add-port=80/tcp --add-port=443/tcp --add-port=443/udp
  firewall-cmd --reload
fi

# ---------- 开启 BBR（失败不影响安装） ----------
if modprobe tcp_bbr 2>/dev/null; [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) " == *" bbr "* ]]; then
  echo tcp_bbr > /etc/modules-load.d/bbr.conf
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-bbr.conf
  if sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null; then
    info "BBR 已开启"
  else
    echo "警告：BBR 参数写入失败（容器型 VPS 常见），继续安装"
  fi
else
  echo "警告：当前内核不支持 BBR，跳过"
fi

# ---------- 安装 NaiveProxy 服务端 ----------
TMP=$(mktemp -d /var/tmp/naive.XXXXXX)
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

case $(uname -m) in
  x86_64)
    info "下载官方预编译版本..."
    curl -fL --retry 3 -o "$TMP/naive.tar.xz" "$RELEASE"
    tar -xJf "$TMP/naive.tar.xz" -C "$TMP"
    install -m 755 "$TMP/caddy-forwardproxy-naive/caddy" "$BIN"
    ;;
  aarch64)
    info "ARM64 按官方 README 用 xcaddy 编译，需要几分钟..."
    GOVER=$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -n1)
    curl -fL --retry 3 -o "$TMP/go.tgz" "https://go.dev/dl/${GOVER}.linux-arm64.tar.gz"
    tar -xzf "$TMP/go.tgz" -C "$TMP"
    (
      export PATH="$TMP/go/bin:$PATH" GOPATH="$TMP/gopath" GOCACHE="$TMP/cache" TMPDIR="$TMP"
      go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest
      "$GOPATH/bin/xcaddy" build --output "$TMP/caddy" \
        --with github.com/caddyserver/forwardproxy=github.com/klzgrad/forwardproxy@naive
    )
    install -m 755 "$TMP/caddy" "$BIN"
    ;;
  *) die "不支持的架构: $(uname -m)" ;;
esac

# ---------- 用户、伪装页、服务 ----------
id naive &>/dev/null || useradd --system --user-group \
  --home-dir /var/lib/naiveproxy --shell /usr/sbin/nologin naive
install -d -o naive -g naive -m 750 /var/lib/naiveproxy
install -d -o root -g naive -m 750 "$CONF"
install -d -m 755 "$WEB"
[[ -f $WEB/index.html ]] || cat > "$WEB/index.html" <<HTML
<!doctype html><meta charset="utf-8"><title>Welcome</title>
<h1>Welcome</h1><p>This site is under construction.</p>
HTML

cat > "$UNIT" <<UNITFILE
[Unit]
Description=NaiveProxy (Caddy forwardproxy)
After=network-online.target
Wants=network-online.target

[Service]
User=naive
Group=naive
Environment=XDG_DATA_HOME=/var/lib/naiveproxy XDG_CONFIG_HOME=/var/lib/naiveproxy
ExecStart=$BIN run --config $CONF/Caddyfile --adapter caddyfile
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
LimitNOFILE=1048576
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNITFILE
systemctl daemon-reload

# ---------- acme.sh 证书 ----------
[[ -x $ACME ]] || curl -fsSL https://get.acme.sh | sh -s email="$EMAIL"

V6=()
[[ -n $MY4 ]] || V6=(--listen-v6)

info "申请证书..."
rc=0
"$ACME" --issue --server letsencrypt --standalone -d "$DOMAIN" \
  --keylength ec-384 "${V6[@]}" || rc=$?
# 返回 2 表示已有未到期证书，跳过签发
[[ $rc -eq 0 || $rc -eq 2 ]] || die "证书申请失败：检查域名解析和 80 端口（含云厂商安全组）"

for f in fullchain.pem key.pem; do
  [[ -f $CONF/$f ]] || install -o root -g naive -m 640 /dev/null "$CONF/$f"
done
"$ACME" --install-cert -d "$DOMAIN" --ecc \
  --fullchain-file "$CONF/fullchain.pem" \
  --key-file "$CONF/key.pem" \
  --reloadcmd "systemctl try-restart naiveproxy"
echo "$DOMAIN" > "$CONF/domain"

# ---------- Caddyfile ----------
# disable_redirects: Caddy 不占用 80 端口，留给 acme.sh 续期
cat > "$CONF/Caddyfile" <<CADDY
{
  admin off
  auto_https disable_redirects
  order forward_proxy before file_server
  log {
    exclude http.log.error
  }
}
:443, $DOMAIN {
  tls $CONF/fullchain.pem $CONF/key.pem
  encode
  forward_proxy {
    basic_auth $USER_NAME $PASS
    hide_ip
    hide_via
    probe_resistance
  }
  file_server {
    root $WEB
  }
}
CADDY
chown root:naive "$CONF/Caddyfile"
chmod 640 "$CONF/Caddyfile"

"$BIN" validate --config "$CONF/Caddyfile" --adapter caddyfile || die "配置校验失败"
systemctl enable naiveproxy
systemctl restart naiveproxy
sleep 3
systemctl is-active --quiet naiveproxy || die "启动失败，查看: journalctl -u naiveproxy -n 50"

# ---------- 输出客户端信息 ----------
umask 077
cat > /root/naive-client.json <<JSON
{
  "listen": "socks://127.0.0.1:1080",
  "proxy": "https://$USER_NAME:$PASS@$DOMAIN"
}
JSON

info "安装完成"
echo "客户端 config.json（已保存到 /root/naive-client.json）:"
cat /root/naive-client.json
echo
echo "分享链接: naive+https://$USER_NAME:$PASS@$DOMAIN:443#naive"
echo "查看状态: systemctl status naiveproxy"
