#!/usr/bin/env bash
# Hysteria 2 服务端部署（调用官方安装脚本 https://get.hy2.sh/）
# 用法: sudo bash hy2-setup.sh
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "请用 root 或 sudo 运行"; exit 1; }

read -rp "域名（已解析到本机）: " DOMAIN
read -rp "邮箱（申请证书用）: " EMAIL
read -rp "端口 [443]: " PORT
PORT=${PORT:-443}
read -rp "伪装网站 [https://news.ycombinator.com/]: " SITE
SITE=${SITE:-https://news.ycombinator.com/}

[[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || { echo "域名格式错误"; exit 1; }
[[ $PORT =~ ^[0-9]+$ ]] && ((PORT >= 1 && PORT <= 65535)) || { echo "端口错误"; exit 1; }

# 官方安装 / 升级
installer=$(mktemp)
curl -fsSL https://get.hy2.sh/ -o "$installer"
bash "$installer"
rm -f "$installer"

PASSWORD=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
CONF=/etc/hysteria/config.yaml
[[ -f $CONF ]] && cp -a "$CONF" "$CONF.bak.$(date +%s)"

cat > "$CONF" <<CFG
listen: :$PORT

acme:
  domains:
    - $DOMAIN
  email: $EMAIL

auth:
  type: password
  password: $PASSWORD

masquerade:
  type: proxy
  proxy:
    url: $SITE
    rewriteHost: true
CFG
chown root:hysteria "$CONF"
chmod 640 "$CONF"

# 放行防火墙（80/443 TCP 用于申请证书）
if command -v ufw >/dev/null; then
  ufw allow "$PORT"/udp
  ufw allow 80/tcp
  ufw allow 443/tcp
elif command -v firewall-cmd >/dev/null && systemctl is-active -q firewalld; then
  for p in "$PORT/udp" 80/tcp 443/tcp; do firewall-cmd --permanent --add-port="$p"; done
  firewall-cmd --reload
fi

systemctl enable hysteria-server.service
systemctl restart hysteria-server.service
sleep 5
if ! systemctl is-active -q hysteria-server.service; then
  echo "启动失败，日志如下："
  journalctl -u hysteria-server.service -n 30 --no-pager
  exit 1
fi

echo
echo "部署完成。客户端链接："
echo "hysteria2://$PASSWORD@$DOMAIN:$PORT/?sni=$DOMAIN#hy2"
echo "查看日志: journalctl -u hysteria-server.service -f"
