# 使用方法及注意事项
### 更新系统(ubuntu)
```bash
apt update && apt full-upgrade -y && apt autoremove -y
```
### 查看防火墙状态
```bash
ufw status
```
### 启用防火墙
```bash
sudo ufw enable
```
### 安装命令
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Leva66/VPS/refs/heads/main/hy2.sh)
```
### 检查一下是否开启了bbr：
```bash
sysctl net.ipv4.tcp_congestion_control
```
### 版本升级方法
- 一键升级
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Leva66/VPS/refs/heads/main/up.sh)
```
- 手动升级
  - 如果升级时问是否替换 config.json，选 N（保留现有配置）
```bash
cp /etc/sing-box/config.json /root/config.json.bak   # 先备份配置
sing-box version                                     # 记下当前版本
apt update
apt install --only-upgrade sing-box                  # 只升级 sing-box
sing-box check -C /etc/sing-box                      # 检查配置是否兼容
systemctl restart sing-box
systemctl status sing-box --no-pager                 # 应显示 active (running)
```
### 注意
- acme.sh 偶尔升级一下，执行 `/root/.acme.sh/acme.sh --upgrade`。证书续期是自动的，不用手动操作。
