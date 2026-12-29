#!/usr/bin/env bash
# 一键部署：HAProxy(443, 伪装) + sing-box(NaiveProxy + Hysteria2) + acme.sh 证书
# 适用于全新安装的 Ubuntu，需用 root 运行：bash vps.sh
set -Eeuo pipefail
trap 'echo "✗ 第 $LINENO 行执行失败，请把上面的报错保存下来排查。" >&2' ERR

die()  { echo "✗ $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（先执行 sudo -i）"
export HOME=/root
unset SUDO_USER SUDO_UID SUDO_GID SUDO_COMMAND   # 否则 acme.sh 会拒绝运行
export DEBIAN_FRONTEND=noninteractive

# HY2 限速 (Mbps)：UP 是服务器发送（你的下载），DOWN 是服务器接收（你的上传）
# 按 VPS 带宽和本地宽带的实际值修改，不要填得远高于实际
HY2_UP=500
HY2_DOWN=500

# ---------- 输入 ----------
read -rp "请输入域名（如 h.example.com）: " DOMAIN
read -rp "请输入申请证书用的邮箱: " EMAIL
DOMAIN=$(echo "$DOMAIN" | tr 'A-Z' 'a-z' | tr -d '[:space:]')
[[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "域名格式不对"
[[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "邮箱格式不对"

# 当前 SSH 端口，防止开启防火墙后把自己锁在外面
SSH_PORTS=$( { sshd -T 2>/dev/null | awk '$1=="port"{print $2}'; echo "${SSH_CONNECTION:-}" | awk '{print $4}'; } | sort -u | grep -E '^[0-9]+$' || true )
[ -n "$SSH_PORTS" ] || SSH_PORTS=22
echo
echo "域名: $DOMAIN"
echo "邮箱: $EMAIL"
echo "将放行的 SSH 端口: $(echo $SSH_PORTS)"
echo "请确认云安全组已放行: SSH、TCP 80、TCP 443、UDP 8443"
read -rp "确认开始部署？[y/N] " OK
[[ "$OK" =~ ^[Yy]$ ]] || die "已取消"

step "1/8 安装基础软件"
apt-get update
apt-get install -y curl openssl ufw haproxy socat cron iproute2 ca-certificates

step "2/8 检查域名解析"
MY_IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)
DNS_IP=$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u | tr '\n' ' ' || true)
echo "本机 IP: ${MY_IP:-未知}   域名解析: ${DNS_IP:-无}"
if [ -z "$MY_IP" ] || [[ " $DNS_IP " != *" $MY_IP "* ]]; then
  read -rp "解析结果与本机 IP 不一致（或无法判断），仍要继续？[y/N] " OK
  [[ "$OK" =~ ^[Yy]$ ]] || die "请先修改 DNS 解析（仅 DNS，不走 CDN）"
fi

step "3/8 配置防火墙"
for p in $SSH_PORTS; do ufw allow "$p/tcp"; done
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 8443/udp
ufw --force enable

# 开启 BBR（改善 Naive 这类 TCP 连接在丢包线路上的速度）；内核不支持时跳过
if modprobe tcp_bbr 2>/dev/null || grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-bbr.conf
  sysctl -p /etc/sysctl.d/99-bbr.conf || echo "! BBR 设置未生效，继续部署"
else
  echo "! 内核不支持 BBR，跳过"
fi

step "4/8 安装 sing-box（官方源）"
mkdir -p /etc/apt/keyrings
curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
chmod a+r /etc/apt/keyrings/sagernet.asc
cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
apt-get update
apt-get install -y -o Dpkg::Options::=--force-confold sing-box

step "5/8 用 acme.sh 申请证书"
systemctl enable --now cron
ACME=/root/.acme.sh/acme.sh
if [ ! -x "$ACME" ]; then
  curl -fsSL https://get.acme.sh | sh -s email="$EMAIL"
fi
"$ACME" --set-default-ca --server letsencrypt
"$ACME" --register-account -m "$EMAIL" --server letsencrypt
if ss -tlnH 'sport = :80' | grep -q .; then
  die "80 端口被占用，请先停掉占用它的程序"
fi
RC=0
"$ACME" --issue -d "$DOMAIN" --standalone --keylength ec-384 || RC=$?
# 返回 2 表示证书仍有效、无需重新签发
[ "$RC" -eq 0 ] || [ "$RC" -eq 2 ] || die "证书申请失败，请检查解析和 80 端口，不要连续重试"

step "6/8 生成密码和配置文件"
ENV_FILE=/root/proxy.env
if [ ! -f "$ENV_FILE" ]; then
  (umask 077; printf 'NP=%s\nHP=%s\n' "$(openssl rand -hex 16)" "$(openssl rand -hex 16)" > "$ENV_FILE")
fi
. "$ENV_FILE"
CERT_DIR=/etc/sing-box/certs
mkdir -p "$CERT_DIR" /etc/haproxy

BACKUP=/root/proxy-backup/$(date +%Y%m%d-%H%M%S)
(umask 077; mkdir -p "$BACKUP")
for f in /etc/sing-box/config.json /etc/haproxy/haproxy.cfg; do
  [ ! -f "$f" ] || cp "$f" "$BACKUP/"
done

cat > /etc/sing-box/config.json <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "dns": { "servers": [ { "type": "local", "tag": "local" } ] },
  "inbounds": [
    {
      "type": "naive",
      "tag": "naive-in",
      "network": "tcp",
      "listen": "127.0.0.1",
      "listen_port": 8500,
      "users": [ { "username": "naive1", "password": "$NP" } ]
    },
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": 8443,
      "up_mbps": $HY2_UP,
      "down_mbps": $HY2_DOWN,
      "users": [ { "name": "user1", "password": "$HP" } ],
      "masquerade": { "type": "proxy", "url": "https://news.ycombinator.com/", "rewrite_host": true },
      "tls": {
        "enabled": true,
        "server_name": "$DOMAIN",
        "certificate_path": "$CERT_DIR/$DOMAIN.crt",
        "key_path": "$CERT_DIR/$DOMAIN.key"
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ],
  "route": {
    "rules": [
      { "action": "resolve" },
      { "ip_is_private": true, "action": "reject" }
    ],
    "final": "direct",
    "default_domain_resolver": "local"
  }
}
EOF

# 没有页面、或还是旧的默认页时才写入；自己改过的页面会保留
if [ ! -f /etc/haproxy/site.html ] || grep -q 'Coming soon' /etc/haproxy/site.html; then
cat > /etc/haproxy/site.html <<'EOF'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>窗台手记</title>
<style>
:root{--bg:#eef3ee;--ink:#1f3329;--soft:#56695e;--leaf:#2f6b4f;--line:#c5d3c8;--sun:#e4b83f;color-scheme:light}
@media (prefers-color-scheme:dark){:root{--bg:#15201b;--ink:#e3ece5;--soft:#9db0a3;--leaf:#8ccaa6;--line:#32443a;--sun:#d9ad35;color-scheme:dark}}
*{box-sizing:border-box;margin:0}
body{background:var(--bg);color:var(--ink);font:17px/1.85 "Noto Serif SC","Source Han Serif SC","Songti SC",SimSun,serif}
main{max-width:44rem;margin:0 auto;padding:4rem 1.5rem}
header{position:relative;padding-bottom:3rem;border-bottom:2px solid var(--ink)}
header::after{content:"";position:absolute;right:0;top:.5rem;width:4.5rem;height:4.5rem;border-radius:50%;background:var(--sun)}
h1{font-size:clamp(2.6rem,10vw,4.5rem);line-height:1.2;letter-spacing:.08em}
header p{color:var(--soft);max-width:24rem;margin-top:1rem}
article{display:grid;grid-template-columns:6.5rem 1fr;gap:1rem;padding:2rem 0;border-bottom:1px solid var(--line)}
time{color:var(--leaf);font-variant-numeric:tabular-nums}
h2{font-size:1.35rem;margin-bottom:.4rem}
footer{color:var(--soft);font-size:.9rem;padding-top:2rem}
@media (max-width:520px){article{grid-template-columns:1fr;gap:.25rem}header::after{width:2.5rem;height:2.5rem}}
</style>
</head>
<body>
<main>
<header>
<h1>窗台手记</h1>
<p>记录几盆植物的日常：浇水、换盆、发新芽，还有偶尔的失败。</p>
</header>
<article>
<time datetime="2026-12-20">12月20日</time>
<div><h2>冬天少浇一点</h2><p>气温低，土干得慢。现在改成用手指插进土里两厘米，干透了才浇水。</p></div>
</article>
<article>
<time datetime="2026-11-08">11月8日</time>
<div><h2>薄荷剪枝</h2><p>长得太高就会倒。剪掉上面三分之一，插在水杯里，一周左右冒出了白色的根。</p></div>
</article>
<article>
<time datetime="2026-10-03">10月3日</time>
<div><h2>绿萝换盆</h2><p>根已经从盆底钻出来了。换大一号的盆，土里掺了些珍珠岩，透气好很多。</p></div>
</article>
<footer>慢慢长，不着急。</footer>
</main>
</body>
</html>
EOF
fi

AUTH=$(printf 'naive1:%s' "$NP" | base64 -w0)
cat > /etc/haproxy/haproxy.cfg <<EOF
global
  maxconn 4096
  tune.bufsize 32768
  tune.h2.initial-window-size 1048576
  user haproxy
  group haproxy
  chroot /var/lib/haproxy
  log /dev/log local0 warning
defaults
  mode http
  log global
  timeout http-request 10s
  timeout connect 5s
  timeout client 1h
  timeout server 1h
frontend https
  bind :443 ssl crt /etc/haproxy/h.pem alpn h2,http/1.1
  acl naive_auth req.hdr(proxy-authorization) -m str "Basic $AUTH"
  http-request return status 405 if METH_CONNECT !naive_auth
  http-request return status 404 content-type "text/plain" string "404 Not Found" if !naive_auth !{ path / }
  http-request return status 200 content-type "text/html" file /etc/haproxy/site.html unless naive_auth
  use_backend naive
backend naive
  server sb 127.0.0.1:8500 proto h2
EOF

# 配置文件里有密码，禁止其他用户读取
SB_USER=$(systemctl show -p User --value sing-box)
chown "root:$(id -gn "${SB_USER:-root}")" /etc/sing-box/config.json
chmod 640 /etc/sing-box/config.json
chmod 600 /etc/haproxy/haproxy.cfg

step "7/8 部署证书和自动续期"
cat > /usr/local/bin/proxy-cert.sh <<EOF
#!/bin/sh
set -e
U=\$(systemctl show -p User --value sing-box)
chown -R \${U:-root} $CERT_DIR
chmod 600 $CERT_DIR/$DOMAIN.key
(umask 077; cat $CERT_DIR/$DOMAIN.crt $CERT_DIR/$DOMAIN.key > /etc/haproxy/h.pem)
systemctl restart sing-box haproxy
EOF
chmod +x /usr/local/bin/proxy-cert.sh
"$ACME" --install-cert -d "$DOMAIN" --ecc \
  --fullchain-file "$CERT_DIR/$DOMAIN.crt" \
  --key-file "$CERT_DIR/$DOMAIN.key" \
  --reloadcmd "/usr/local/bin/proxy-cert.sh"

step "8/8 检查服务"
sing-box check -C /etc/sing-box
haproxy -c -f /etc/haproxy/haproxy.cfg
systemctl enable sing-box haproxy
systemctl restart sing-box haproxy
sleep 2
systemctl is-active --quiet sing-box || die "sing-box 未启动：journalctl -u sing-box -n 50"
systemctl is-active --quiet haproxy  || die "haproxy 未启动：journalctl -u haproxy -n 50"

LINKS=/root/proxy-links.txt
(umask 077; cat > "$LINKS" <<EOF
naive+https://naive1:$NP@$DOMAIN:443#Naive
hysteria2://$HP@$DOMAIN:8443?sni=$DOMAIN&insecure=0#HY2
EOF
)
echo
echo "✓ 部署完成。复制下面两行，在 v2rayN 里按 Ctrl+V 导入："
cat "$LINKS"
echo
echo "链接已保存到 $LINKS（含密码，请勿外传）"
