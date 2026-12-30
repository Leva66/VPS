#!/usr/bin/env bash
# sing-box + Hysteria2 一键安装脚本
# 适用：Debian / Ubuntu（systemd），请用 root 运行：bash install-hy2.sh
set -euo pipefail

# ========== 可修改参数 ==========
PORT=443
UP_MBPS=300     # 服务器上行 = 客户端下载上限
DOWN_MBPS=100   # 服务器下行 = 客户端上传上限
MASQ_URL=https://news.ycombinator.com/   # 伪装网站（认证失败时反代到这里）
# ================================

CONF_DIR=/etc/sing-box
CERT_DIR=$CONF_DIR/certs
ACME=/root/.acme.sh/acme.sh
export HOME=/root

info() { echo -e "\033[32m[信息]\033[0m $*"; }
warn() { echo -e "\033[33m[警告]\033[0m $*"; }
die()  { echo -e "\033[31m[错误]\033[0m $*" >&2; exit 1; }
trap 'die "第 $LINENO 行执行失败：$BASH_COMMAND"' ERR

[[ $EUID -eq 0 ]] || die "请使用 root 用户运行"
. /etc/os-release
[[ $ID == debian || $ID == ubuntu ]] || die "仅支持 Debian / Ubuntu"
[[ -d /run/systemd/system ]] || die "系统未使用 systemd"

# ---------- 0. 先收集信息，之后基本无需值守 ----------
domain_re='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$'
email_re='^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
while true; do
  read -rp "请输入已解析到本机的域名：" DOMAIN </dev/tty
  DOMAIN=${DOMAIN,,}; DOMAIN=${DOMAIN// /}
  [[ $DOMAIN =~ $domain_re ]] && break
  warn "域名格式不正确"
done
while true; do
  read -rp "请输入申请证书用的邮箱：" EMAIL </dev/tty
  EMAIL=${EMAIL// /}
  [[ $EMAIL =~ $email_re && $EMAIL != *@example.* ]] && break
  warn "邮箱格式不正确（不能用 example.com）"
done

# ---------- 1. 更新系统 ----------
info "更新系统（新机器可能需要几分钟）..."
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
# 等待 apt 锁（刚重建的机器常在后台自动更新），保留已有配置文件
APT_OPTS=(-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
apt "${APT_OPTS[@]}" update
apt "${APT_OPTS[@]}" full-upgrade -y
apt "${APT_OPTS[@]}" autoremove -y
apt "${APT_OPTS[@]}" install -y curl ca-certificates openssl cron socat iproute2 ufw

# 检查域名解析
SERVER_IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)
DNS_IPS=$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u || true)
if [[ -z $SERVER_IP ]] || ! grep -qxF "$SERVER_IP" <<<"$DNS_IPS"; then
  warn "域名解析结果 [${DNS_IPS//$'\n'/ }] 与本机公网 IPv4 [${SERVER_IP:-未知}] 不一致"
  warn "如使用 Cloudflare，请关闭小黄云（仅 DNS），否则 Hysteria2 无法连接"
  read -rp "仍要继续吗？[y/N] " ANS </dev/tty
  [[ $ANS == [yY] ]] || exit 1
fi
if [[ -n $(getent ahostsv6 "$DOMAIN" | grep -v '::ffff:' || true) ]]; then
  warn "域名存在 AAAA 记录，请确认它指向本机 IPv6，否则请删除"
fi

# ---------- 2. 防火墙 ----------
info "配置 UFW..."
# 额外放行实际使用的 SSH 端口，避免改过端口后被锁在门外
SSH_PORTS=$( { sshd -T 2>/dev/null | awk '$1=="port"{print $2}'; awk '{print $4}' <<<"${SSH_CONNECTION:-}"; } | sort -u || true)
for p in $SSH_PORTS 22 80 $PORT; do
  ufw allow "$p/tcp"
done
ufw allow "$PORT/udp"   # Hysteria2 走 UDP，这条必不可少
ufw --force enable

# ---------- 3. 安装 sing-box（官方 APT 源） ----------
info "安装 sing-box..."
mkdir -p /etc/apt/keyrings
curl -fsSL https://packages.sagernet.org/gpg.key -o /etc/apt/keyrings/sagernet.asc
chmod a+r /etc/apt/keyrings/sagernet.asc
cat >/etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://packages.sagernet.org/deb/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
apt-get "${APT_OPTS[@]}" update
apt-get "${APT_OPTS[@]}" install -y sing-box

# ---------- 4. 开启系统 BBR ----------
info "开启 BBR..."
modprobe tcp_bbr 2>/dev/null || true
cat >/etc/sysctl.d/99-hy2-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
# 增大 UDP 缓冲区，有利于 QUIC
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
sysctl --system >/dev/null || warn "部分内核参数应用失败"
if [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]]; then
  info "系统 BBR 已开启"
else
  warn "BBR 未生效（部分容器型 VPS 不支持），继续安装"
fi

# ---------- 5. acme.sh 申请证书 ----------
[[ -z $(ss -H -tlnp 'sport = :80') ]] || die "80 端口被占用，请先停掉占用的程序（续签也需要 80 端口）"

if [[ ! -x $ACME ]]; then
  info "安装 acme.sh..."
  curl -fsSL https://get.acme.sh | sh -s "email=$EMAIL"
fi
"$ACME" --set-default-ca --server letsencrypt
"$ACME" --register-account -m "$EMAIL" --server letsencrypt
"$ACME" --install-cronjob
systemctl enable --now cron

info "申请 ECDSA P-384 证书..."
rc=0
"$ACME" --issue --server letsencrypt --standalone -d "$DOMAIN" --keylength ec-384 || rc=$?
# 返回码 2 表示证书仍有效、跳过申请（重复运行脚本时）
[[ $rc -eq 0 || $rc -eq 2 ]] || die "证书申请失败，请检查域名解析和云服务商安全组的 80 端口"

# sing-box 服务以独立用户运行，需让它能读取私钥
SB_USER=$(systemctl show -p User --value sing-box)
SB_GROUP=$(id -gn "${SB_USER:-root}")
CERT_FILE=$CERT_DIR/$DOMAIN.cer
KEY_FILE=$CERT_DIR/$DOMAIN.key
install -d -m 750 -o root -g "$SB_GROUP" "$CERT_DIR"
touch "$CERT_FILE" "$KEY_FILE"

# reloadcmd 会被 acme.sh 记住，每次续签后自动执行
"$ACME" --install-cert -d "$DOMAIN" --ecc \
  --key-file "$KEY_FILE" \
  --fullchain-file "$CERT_FILE" \
  --reloadcmd "chown root:$SB_GROUP $CERT_FILE $KEY_FILE && chmod 640 $CERT_FILE $KEY_FILE && systemctl try-restart sing-box"

# ---------- 6. 写入配置 ----------
info "生成配置..."
PASS_FILE=$CONF_DIR/.hy2_password
[[ -s $PASS_FILE ]] || (umask 077; openssl rand -hex 16 >"$PASS_FILE")
PASSWORD=$(<"$PASS_FILE")

# bbr_profile 从 sing-box 1.14.0 起支持
SB_VER=$(sing-box version | awk 'NR==1{print $3}')
BBR_LINE=""
if dpkg --compare-versions "$SB_VER" ge 1.14.0; then
  BBR_LINE='"bbr_profile": "standard",'
else
  warn "sing-box $SB_VER 不支持 bbr_profile，已省略"
fi

TMP_CONF=$(mktemp)
cat >"$TMP_CONF" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "dns": {
    "servers": [{ "type": "local", "tag": "local" }],
    "final": "local",
    "strategy": "prefer_ipv4"
  },
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": $PORT,
      "up_mbps": $UP_MBPS,
      "down_mbps": $DOWN_MBPS,
      $BBR_LINE
      "users": [
        {
          "name": "user1",
          "password": "$PASSWORD"
        }
      ],
      "masquerade": {
        "type": "proxy",
        "url": "$MASQ_URL",
        "rewrite_host": true
      },
      "tls": {
        "enabled": true,
        "server_name": "$DOMAIN",
        "alpn": ["h3"],
        "certificate_path": "$CERT_FILE",
        "key_path": "$KEY_FILE"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
sing-box check -c "$TMP_CONF" || die "配置检查失败，原配置未改动"
# 备份文件名不能以 .json 结尾，否则会被 sing-box 一起加载
[[ ! -f $CONF_DIR/config.json ]] || cp -a "$CONF_DIR/config.json" "$CONF_DIR/config.json.bak.$(date +%s)"
install -m 640 -o root -g "$SB_GROUP" "$TMP_CONF" "$CONF_DIR/config.json"
rm -f "$TMP_CONF"

systemctl enable sing-box
systemctl restart sing-box
sleep 3
if ! systemctl is-active --quiet sing-box; then
  journalctl -u sing-box -n 30 --no-pager
  die "sing-box 启动失败，请查看上面的日志"
fi

# ---------- 7. 输出结果 ----------
LINK="hysteria2://$PASSWORD@$DOMAIN:$PORT/?sni=$DOMAIN&insecure=0#Hy2-$DOMAIN"
(umask 077; echo "$LINK" >/root/hy2-link.txt)
SIG=$(openssl x509 -in "$CERT_FILE" -noout -text | awk '/Signature Algorithm/{a=$3} END{print a}')
EXPIRE=$(openssl x509 -in "$CERT_FILE" -noout -enddate | cut -d= -f2)

echo
info "安装完成！"
echo "sing-box 版本：$SB_VER"
echo "证书签名算法：$SIG"
echo "证书到期时间：$EXPIRE（acme.sh 自动续签）"
echo
echo "分享链接（已保存到 /root/hy2-link.txt）："
echo -e "\033[36m$LINK\033[0m"
echo
echo "提醒：请在云服务商安全组中放行 UDP $PORT 和 TCP 80"
if [[ -f /var/run/reboot-required ]]; then
  warn "系统更新了内核等组件，建议执行 reboot 重启（服务会自动启动）"
fi
