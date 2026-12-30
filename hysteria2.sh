#!/usr/bin/env bash
set -Eeuo pipefail

# Hysteria 2 Ubuntu 一键部署
# 端口：
#   TCP 22（以及检测到的 SSH 端口）
#   TCP 80（ACME HTTP-01）
#   TCP 443
#   UDP 443（Hysteria 2）

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 sudo 运行：sudo bash $0"
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  echo "无法识别系统类型，退出。"
  exit 1
fi

# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" ]]; then
  echo "此脚本按 Ubuntu 编写；检测到系统：${PRETTY_NAME:-未知系统}"
  exit 1
fi

echo "==> 更新系统并安装依赖"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get -y upgrade
apt-get install -y curl ca-certificates openssl ufw

read -r -p "请输入已解析到本 VPS 的域名（例如 hy2.example.com）： " DOMAIN
read -r -p "请输入用于 ACME 证书的邮箱： " EMAIL

# 做基础校验，避免输入内容破坏 YAML 配置结构。
if [[ ! "${DOMAIN}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9-]{2,63}$ ]]; then
  echo "域名格式不正确，请输入类似 hy2.example.com 的域名。"
  exit 1
fi

if [[ ! "${EMAIL}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
  echo "邮箱格式看起来不正确。"
  exit 1
fi

# 优先检测当前 SSH 会话实际连接的服务端口；否则尝试读取 sshd 配置。
SSH_PORT="22"
if [[ -n "${SSH_CONNECTION:-}" ]]; then
  read -r _SSH_CLIENT_IP _SSH_CLIENT_PORT _SSH_SERVER_IP SSH_PORT <<< "${SSH_CONNECTION}"
elif command -v sshd >/dev/null 2>&1; then
  DETECTED_SSH_PORT="$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }' || true)"
  if [[ "${DETECTED_SSH_PORT:-}" =~ ^[0-9]{1,5}$ ]]; then
    SSH_PORT="${DETECTED_SSH_PORT}"
  fi
fi

if [[ ! "${SSH_PORT}" =~ ^[0-9]{1,5}$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
  SSH_PORT="22"
fi

echo "==> 配置 UFW"
# 先放行 SSH，避免启用防火墙后失去远程连接。
ufw allow "${SSH_PORT}/tcp"
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 443/udp

# 不覆盖已有的默认策略；只在 UFW 尚未启用时启用它。
if ! ufw status | grep -q "Status: active"; then
  ufw --force enable
fi
ufw status

echo "==> 设置 UDP 缓冲区与内核 TCP BBR"
cat > /etc/sysctl.d/99-hysteria2-performance.conf <<'SYSCTL'
# Hysteria 官方性能文档建议的 Linux UDP socket buffer 上限：16 MiB
net.core.rmem_max=16777216
net.core.wmem_max=16777216

# TCP 的公平排队；与 Hysteria 的 QUIC 拥塞控制是不同层次
net.core.default_qdisc=fq
SYSCTL

# 某些内核将 BBR 作为模块提供，尽量加载后再检查是否可用。
modprobe tcp_bbr 2>/dev/null || true
AVAILABLE_CC="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"

if grep -qw bbr <<< "${AVAILABLE_CC}"; then
  echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.d/99-hysteria2-performance.conf
  echo "内核支持 BBR，将启用 TCP BBR。"
else
  echo "警告：当前内核未报告支持 BBR；继续设置 UDP 缓冲区和 Hysteria 自身 BBR。"
fi

sysctl --system || echo "警告：sysctl 应用时有错误，请检查上方输出。"

PASSWORD="$(openssl rand -hex 32)"
if [[ ! "${PASSWORD}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "随机密码生成失败，退出。"
  exit 1
fi

echo "==> 安装 Hysteria 2 官方脚本"
bash <(curl -fsSL https://get.hy2.sh/)

echo "==> 创建静态伪装网页"
install -d -o root -g root -m 755 /var/www/hysteria-masq

cat > /var/www/hysteria-masq/index.html <<'HTML'
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>个人主页</title>
  <style>
    body {
      max-width: 46rem;
      margin: 4rem auto;
      padding: 0 1.25rem;
      color: #222;
      font: 1rem/1.7 system-ui, sans-serif;
    }
    h1 { line-height: 1.2; }
    main { border: 1px solid #ddd; border-radius: .75rem; padding: 1.5rem; }
  </style>
</head>
<body>
  <main>
    <h1>个人主页</h1>
    <p>这是由站点所有者维护的主页。</p>
  </main>
</body>
</html>
HTML

chmod 644 /var/www/hysteria-masq/index.html

echo "==> 写入 Hysteria 服务端配置"
install -d -m 755 /etc/hysteria

cat > /etc/hysteria/config.yaml <<CONFIG
listen: :443

acme:
  domains:
    - ${DOMAIN}
  email: ${EMAIL}
  type: http

auth:
  type: password
  password: "${PASSWORD}"

masquerade:
  type: file
  file:
    dir: /var/www/hysteria-masq

congestion:
  type: bbr
  bbrProfile: standard
CONFIG

# 让 systemd 服务运行用户可以读取配置。
SERVICE_USER="$(systemctl show -p User --value hysteria-server.service 2>/dev/null || true)"
if [[ -n "${SERVICE_USER}" ]]; then
  chown "${SERVICE_USER}" /etc/hysteria/config.yaml
else
  chown root /etc/hysteria/config.yaml
fi
chmod 600 /etc/hysteria/config.yaml

echo "==> 启用并启动服务"
systemctl enable hysteria-server.service

if ! systemctl restart hysteria-server.service; then
  echo
  echo "服务启动命令失败，最近日志如下："
  journalctl -u hysteria-server.service -n 80 --no-pager || true
  exit 1
fi

sleep 2

if ! systemctl is-active --quiet hysteria-server.service; then
  echo
  echo "服务未处于 active 状态，最近日志如下："
  journalctl -u hysteria-server.service -n 80 --no-pager || true
  exit 1
fi

SHARE_LINK="hysteria2://${PASSWORD}@${DOMAIN}:443/?sni=${DOMAIN}#Hysteria2"

echo
echo "============================================================"
echo "Hysteria 2 已启动并设置为开机自启。"
echo
echo "域名：       ${DOMAIN}"
echo "SSH 放行端口：${SSH_PORT}/tcp（另放行了 22/tcp）"
echo "Hysteria：   UDP 443"
echo "ACME：       HTTP-01，TCP 80"
echo
echo "分享链接（包含认证密码，请勿公开发送）："
echo "${SHARE_LINK}"
echo
echo "服务状态："
systemctl --no-pager --full status hysteria-server.service || true
echo "============================================================"