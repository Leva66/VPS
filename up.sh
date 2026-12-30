#!/usr/bin/env bash
# sing-box 正式版一键升级脚本（适用于官方 APT 源安装），用 root 运行：bash upgrade-singbox.sh
set -euo pipefail

CONF_DIR=${CONF_DIR:-/etc/sing-box}
BACKUP=${BACKUP_ROOT:-/root/sing-box-backup}/$(date +%Y%m%d-%H%M%S)
export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold)

info() { echo -e "\033[32m[信息]\033[0m $*"; }
warn() { echo -e "\033[33m[警告]\033[0m $*"; }
die()  { echo -e "\033[31m[错误]\033[0m $*" >&2; exit 1; }
version() { sing-box version | awk 'NR==1{print $3}'; }
healthy() {
  sing-box check -D /var/lib/sing-box -C "$CONF_DIR" &&
  systemctl restart sing-box &&
  sleep 5 &&
  systemctl is-active --quiet sing-box
}

[[ $EUID -eq 0 ]] || die "请使用 root 用户运行"

PKG=sing-box   # 只升级正式版
if [[ $(dpkg-query -W -f='${db:Status-Status}' "$PKG" 2>/dev/null || true) != installed ]]; then
  die "没有安装正式版 sing-box（如果装的是 sing-box-testing，本脚本不会处理）"
fi
if grep -qx "$PKG" <<<"$(apt-mark showhold)"; then
  die "$PKG 已被锁定版本，如需升级请先执行：apt-mark unhold $PKG"
fi

OLD_PKG_VER=$(dpkg-query -W -f='${Version}' "$PKG")
OLD_VER=$(version)
info "当前版本：$OLD_VER"

apt-get "${APT_OPTS[@]}" update
NEW_PKG_VER=$(apt-cache policy "$PKG" | awk '/Candidate:/{print $2}')
if [[ $NEW_PKG_VER == "$OLD_PKG_VER" ]]; then
  info "已是最新版本，无需升级"
  exit 0
fi
info "准备升级到：$NEW_PKG_VER"

# 备份配置和旧版安装包，用于失败时回退
mkdir -p "$BACKUP"
chmod 700 "$BACKUP"
cp -a "$CONF_DIR"/*.json "$BACKUP/"
OLD_DEB=""
if (cd "$BACKUP" && apt-get download "$PKG=$OLD_PKG_VER"); then
  OLD_DEB=$(find "$BACKUP" -name '*.deb' -print -quit)
else
  warn "源里已没有旧版安装包，本次如果失败将无法自动回退"
fi

apt-get "${APT_OPTS[@]}" install -y --only-upgrade "$PKG"

if healthy; then
  info "升级成功：$OLD_VER -> $(version)"
  info "配置备份位置：$BACKUP"
  exit 0
fi

journalctl -u sing-box -n 20 --no-pager || true
[[ -n $OLD_DEB ]] || die "新版本运行失败，无法自动回退，配置备份在 $BACKUP"
warn "新版本运行失败，正在回退到 $OLD_VER ..."
dpkg --force-confold -i "$OLD_DEB"
cp -a "$BACKUP"/*.json "$CONF_DIR/"
healthy || die "回退后仍未正常运行，请查看：journalctl -u sing-box -e（备份在 $BACKUP）"
die "升级失败，已回退到 $OLD_VER。请查看上面的日志和官网的迁移说明"
