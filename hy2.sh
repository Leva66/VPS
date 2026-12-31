#!/usr/bin/env bash
# Ubuntu 一键部署 Hysteria 2
# 部署后：开不开代理，都可以通过 https://域名 访问伪装页
# 可选环境变量：
#   DOMAIN / EMAIL       免交互输入
#   HY2_VERSION=v2.x.x   安装指定版本（需要 v2.14.0+）
#   FULL_UPGRADE=1       同时升级系统软件包
#   ROTATE_PASSWORD=1    强制更换密码
#   SKIP_DNS_CHECK=1     跳过域名解析检查
#   SKIP_UFW=1           不安装、不改动 UFW（自行管理防火墙）
set -Eeuo pipefail

CONFIG="/etc/hysteria/config.yaml"
HY2_BIN="/usr/local/bin/hysteria"
MASQ_DIR="/var/www/hysteria-masq"
SERVICE="hysteria-server.service"
DROPIN_DIR="/etc/systemd/system/${SERVICE}.d"
SYSCTL_FILE="/etc/sysctl.d/99-hysteria2-performance.conf"
INSTALLER=""
BACKUP=""
SSH_PORTS=()

die()  { echo "错误：$*" >&2; exit 1; }
warn() { echo "警告：$*" >&2; }
confirm() {
  local answer=""
  read -r -p "$1 [y/N] " answer || return 1
  [[ "${answer}" =~ ^[Yy]$ ]]
}

trap 'echo "脚本在第 ${LINENO} 行执行失败。" >&2' ERR
trap '[[ -z "${INSTALLER}" ]] || rm -f "${INSTALLER}"' EXIT

# ---------- 环境检查 ----------
[[ "${EUID}" -eq 0 ]] || die "请使用 root 运行：sudo bash $0"
[[ -r /etc/os-release ]] || die "无法识别系统类型。"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "仅支持 Ubuntu，当前为：${PRETTY_NAME:-未知系统}"

# ---------- 输入与校验 ----------
DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
[[ -n "${DOMAIN}" ]] || read -r -p "请输入已解析到本 VPS 的域名： " DOMAIN
[[ -n "${EMAIL}"  ]] || read -r -p "请输入用于 ACME 证书的邮箱： " EMAIL
DOMAIN="${DOMAIN,,}"

DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])$'
EMAIL_RE='^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,63}$'
[[ "${DOMAIN}" =~ ${DOMAIN_RE} ]] || die "域名格式不正确（不能填写 IP）。"
[[ "${EMAIL}"  =~ ${EMAIL_RE}  ]] || die "邮箱格式不正确。"

# ---------- 现有配置：在改动系统前读取密码 ----------
PASSWORD=""
if [[ -f "${CONFIG}" ]]; then
  warn "检测到现有配置，本脚本会整体覆盖它（会先备份）。手动添加的设置需要之后重新添加。"
  if [[ "${ROTATE_PASSWORD:-0}" != "1" ]]; then
    PASSWORD="$(sed -nE 's/^  password: "?([0-9a-f]{64})"?[[:space:]]*$/\1/p' "${CONFIG}")"
    if [[ ! "${PASSWORD}" =~ ^[0-9a-f]{64}$ ]]; then
      warn "现有密码无法沿用（不是 64 位十六进制），继续将生成新密码，所有客户端都要更新。"
      confirm "仍要继续吗？" || exit 1
    fi
  fi
fi

# ---------- 防火墙冲突检查 ----------
if [[ "${SKIP_UFW:-0}" != "1" ]]; then
  for pkg in iptables-persistent netfilter-persistent; do
    status="$(dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null || true)"
    if [[ "${status}" == *"ok installed"* ]]; then
      die "检测到 ${pkg}，安装 UFW 会卸载它。请用 SKIP_UFW=1 重新运行，并自行放行 TCP 80、TCP 443、UDP 443。"
    fi
  done
fi

# ---------- 依赖 ----------
echo "==> 安装依赖"
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y -o DPkg::Lock::Timeout=300
     -o Dpkg::Options::=--force-confdef
     -o Dpkg::Options::=--force-confold)
"${APT[@]}" update
if [[ "${FULL_UPGRADE:-0}" == "1" ]]; then
  "${APT[@]}" upgrade
fi
PACKAGES=(curl ca-certificates openssl iproute2 bind9-dnsutils)
[[ "${SKIP_UFW:-0}" == "1" ]] || PACKAGES+=(ufw)
"${APT[@]}" install "${PACKAGES[@]}"

# ---------- 端口占用检查 ----------
check_port() {
  local used
  used="$(ss -Hlnp "$1" "sport = :$2" | grep -v '"hysteria"' || true)"
  [[ -z "${used}" ]] || die "端口 $2 已被其他程序占用：${used}"
}
check_port -t 80
check_port -t 443
check_port -u 443

# ---------- 本机 IP ----------
PUB4="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
PUB6="$(curl -6fsS --max-time 8 https://api6.ipify.org 2>/dev/null || true)"
[[ "${PUB4}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || PUB4=""
[[ "${PUB6}" =~ ^[0-9A-Fa-f:]+$ && "${PUB6}" == *:* ]] || PUB6=""
[[ -n "${PUB4}${PUB6}" ]] || die "无法获取本机公网 IP，请检查网络后重试。"
# 网卡地址 + 公网地址（NAT 型 VPS 的公网 IP 不在网卡上）
mapfile -t SELF_IPS < <(
  { ip -o addr show scope global | awk '{split($4, a, "/"); print a[1]}'
    printf '%s\n' "${PUB4}" "${PUB6}"
  } | sed '/^$/d' | sort -u
)

# ---------- DNS 检查（直接查公共 DNS，避免 /etc/hosts 干扰） ----------
if [[ "${SKIP_DNS_CHECK:-0}" != "1" ]]; then
  echo "==> 检查域名解析"
  RESOLVED="$({ dig +short +time=3 +tries=2 @1.1.1.1 A "${DOMAIN}" || true
                dig +short +time=3 +tries=2 @1.1.1.1 AAAA "${DOMAIN}" || true
              } | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9a-f]*:[0-9a-f:]+$' | sort -u || true)"
  DNS_OK=1
  [[ -n "${RESOLVED}" ]] || DNS_OK=0
  while read -r ip; do
    [[ -n "${ip}" ]] || continue
    grep -qxF "${ip}" <<< "$(printf '%s\n' "${SELF_IPS[@]}")" || DNS_OK=0
  done <<< "${RESOLVED}"

  if [[ "${DNS_OK}" -eq 0 ]]; then
    warn "域名解析结果与本机公网 IP 不一致。"
    echo "解析结果：${RESOLVED:-无}"
    echo "本机公网：${PUB4:-无 IPv4} / ${PUB6:-无 IPv6}"
    echo "如果使用 Cloudflare，请设为“仅 DNS”（灰色云朵）。"
    confirm "仍要继续吗？" || exit 1
  fi
fi

# ---------- 防火墙 ----------
detect_ssh_ports() {
  {
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
      awk '{print $4}' <<< "${SSH_CONNECTION}"
    fi
    sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' || true
    if systemctl is-active --quiet ssh.socket; then
      systemctl show -p Listen --value ssh.socket \
        | grep -oE ':[0-9]+ \(Stream\)' | tr -dc '0-9\n' || true
    fi
  } | sort -un
}

if [[ "${SKIP_UFW:-0}" != "1" ]]; then
  echo "==> 配置 UFW"
  mapfile -t SSH_PORTS < <(detect_ssh_ports || true)
  [[ "${#SSH_PORTS[@]}" -gt 0 ]] || SSH_PORTS=(22)
  for port in "${SSH_PORTS[@]}"; do
    ufw allow "${port}/tcp"
  done
  ufw allow 80/tcp
  ufw allow 443/tcp
  ufw allow 443/udp

  UFW_STATUS="$(LC_ALL=C ufw status)"
  if [[ "${UFW_STATUS}" != *"Status: active"* ]]; then
    warn "即将启用 UFW，本机其他服务的端口需要自行放行。"
    ufw --force enable
  fi
  ufw status
else
  warn "已跳过 UFW，请自行放行 TCP 80、TCP 443、UDP 443。"
fi

# ---------- 内核参数 ----------
echo "==> 设置内核参数"
cat > "${SYSCTL_FILE}" <<'SYSCTL'
net.core.rmem_max=16777216
net.core.wmem_max=16777216
SYSCTL

modprobe tcp_bbr 2>/dev/null || true
AVAILABLE_CC="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
if grep -qw bbr <<< "${AVAILABLE_CC}"; then
  cat >> "${SYSCTL_FILE}" <<'SYSCTL'
# TCP BBR 不影响 Hysteria 客户端到服务端的 QUIC 拥塞控制
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
SYSCTL
fi
sysctl -p "${SYSCTL_FILE}" || warn "部分内核参数未生效（容器型 VPS 常见）。"

# ---------- 备份与密码 ----------
# 必须在官方安装脚本生成示例配置前备份
if [[ -f "${CONFIG}" ]]; then
  BACKUP="${CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "${CONFIG}" "${BACKUP}"
  chmod 600 "${BACKUP}"
  echo "==> 原配置已备份到 ${BACKUP}"
fi
if [[ -n "${PASSWORD}" ]]; then
  echo "==> 沿用现有密码"
else
  PASSWORD="$(openssl rand -hex 32)"
  echo "==> 已生成新密码"
fi

# ---------- 安装 Hysteria ----------
echo "==> 运行 Hysteria 官方安装脚本"
INSTALLER="$(mktemp)"
curl -fsSL --retry 3 https://get.hy2.sh/ -o "${INSTALLER}"
[[ -s "${INSTALLER}" ]] || die "官方安装脚本下载失败。"
bash "${INSTALLER}" ${HY2_VERSION:+--version "${HY2_VERSION}"}

HY2_VER="$("${HY2_BIN}" version | grep -oE 'v2\.[0-9]+\.[0-9]+' | head -n1 || true)"
dpkg --compare-versions "${HY2_VER#v}" ge 2.14.0 \
  || die "需要 v2.14.0 或更高版本，当前：${HY2_VER:-未知}"

# ---------- 伪装网页 ----------
install -d -m 755 "${MASQ_DIR}"
if [[ ! -e "${MASQ_DIR}/index.html" ]]; then
  cat > "${MASQ_DIR}/index.html" <<'HTML'
<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>个人主页</title>
  <style>
    body { max-width: 46rem; margin: 4rem auto; padding: 0 1.25rem;
           color: #222; font: 1rem/1.7 system-ui, sans-serif; }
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
  chmod 644 "${MASQ_DIR}/index.html"
fi

# ---------- 服务端配置 ----------
echo "==> 写入服务端配置"
SERVICE_USER="$(systemctl show -p User --value "${SERVICE}" 2>/dev/null || true)"
SERVICE_USER="${SERVICE_USER:-root}"

SELF_MATCH=""
for ip in "${SELF_IPS[@]}"; do
  bits=32
  [[ "${ip}" == *:* ]] && bits=128
  SELF_MATCH+="${SELF_MATCH:+ || }cidr(\"${ip}/${bits}\")"
done

# 先建立 600 权限的空文件，再写入密码
install -o "${SERVICE_USER}" -g root -m 600 /dev/null "${CONFIG}"
cat > "${CONFIG}" <<CONFIG_EOF
listen: :443

acme:
  domains:
    - "${DOMAIN}"
  email: "${EMAIL}"
  type: http

auth:
  type: password
  password: "${PASSWORD}"

masquerade:
  type: file
  file:
    dir: ${MASQ_DIR}
  listenHTTPS: :443

congestion:
  type: bbr
  bbrProfile: standard

# 规则从上到下匹配，顺序不能调换
acl:
  rules:
    # 开着代理访问自己的伪装页：仅 TCP 443，转到本机
    - outbound: direct
      match: >-
        (domain("${DOMAIN}") || ${SELF_MATCH}) &&
        proto == "tcp" && dst.port == 443
      hijack: 127.0.0.1
    # 禁止经代理访问本机的其他端口
    - outbound: reject
      match: >-
        ${SELF_MATCH}
    # 禁止访问本机回环、内网和云元数据地址
    - outbound: reject
      match: >-
        cidr("0.0.0.0/8") || cidr("10.0.0.0/8") ||
        cidr("100.64.0.0/10") || cidr("127.0.0.0/8") ||
        cidr("169.254.0.0/16") || cidr("172.16.0.0/12") ||
        cidr("192.168.0.0/16") || cidr("::/128") ||
        cidr("::1/128") || cidr("fc00::/7") || cidr("fe80::/10")
    - outbound: direct
CONFIG_EOF

# ---------- 启动 ----------
write_restart_conf() {
  cat > "${DROPIN_DIR}/restart.conf" <<'UNIT'
[Unit]
StartLimitIntervalSec=600
StartLimitBurst=5

[Service]
Restart=on-failure
RestartSec=15
UNIT
}

echo "==> 启动服务"
install -d -m 755 "${DROPIN_DIR}"
cat > "${DROPIN_DIR}/priority.conf" <<'UNIT'
[Service]
Nice=-5
UNIT
# 首次启动成功前不自动重启，避免反复申请证书触发 CA 限流
rm -f "${DROPIN_DIR}/restart.conf"

systemctl daemon-reload
systemctl reset-failed "${SERVICE}" 2>/dev/null || true
systemctl enable "${SERVICE}"
systemctl restart "${SERVICE}" || true

INVOCATION="$(systemctl show -p InvocationID --value "${SERVICE}")"
READY=0
echo "==> 等待证书申请和服务就绪（最多约 2 分钟）"
for ((i = 0; i < 60; i++)); do
  LOGS="$(journalctl "_SYSTEMD_INVOCATION_ID=${INVOCATION}" --no-pager -o cat 2>/dev/null || true)"
  if [[ "${LOGS}" == *"server up and running"* ]]; then
    READY=1
    break
  fi
  systemctl is-active --quiet "${SERVICE}" || break
  sleep 2
done
sleep 1

if [[ "${READY}" -ne 1 ]] || ! systemctl is-active --quiet "${SERVICE}"; then
  journalctl -u "${SERVICE}" -n 80 --no-pager || true
  if [[ -n "${BACKUP}" ]]; then
    cp -a "${BACKUP}" "${CONFIG}"
    write_restart_conf
    systemctl daemon-reload
    systemctl reset-failed "${SERVICE}" 2>/dev/null || true
    systemctl restart "${SERVICE}" || true
    warn "已换回原配置（备份：${BACKUP}），请用 systemctl status ${SERVICE} 确认。"
  fi
  die "新配置未就绪，请检查上方日志、域名解析和云厂商安全组。"
fi

write_restart_conf
systemctl daemon-reload

# 只保留最近 3 份备份（备份里含密码）
ls -1 "${CONFIG}".bak.* 2>/dev/null | sort -r | tail -n +4 | xargs -r rm -f -- || true

# ---------- 本机自检伪装页 ----------
if curl -fsS --max-time 10 --resolve "${DOMAIN}:443:127.0.0.1" \
     "https://${DOMAIN}/" -o /dev/null; then
  echo "==> 伪装页本机自检通过"
else
  warn "伪装页本机自检失败，请查看服务日志。"
fi

# ---------- 结果 ----------
cat <<RESULT

============================================================
Hysteria 2 已就绪，并已设置为开机自启。

域名：        ${DOMAIN}
伪装页：      https://${DOMAIN}
SSH 放行端口：${SSH_PORTS[*]:-未改动}
需要放行：    TCP 80、TCP 443、UDP 443（云厂商安全组也要放行）

分享链接（包含密码，请勿公开）：
hysteria2://${PASSWORD}@${DOMAIN}:443/?sni=${DOMAIN}#Hysteria2

查看日志：journalctl -u ${SERVICE} -e --no-pager
VPS 的 IP 变更后，请重新运行本脚本。
============================================================
RESULT
