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
### 检查一下是否开启了BBR
```bash
sysctl net.ipv4.tcp_congestion_control
```
### 版本升级方法
- 查看版本
```bash
hysteria version
```
- 直接运行官方安装脚本即可
```bash
bash <(curl -fsSL https://get.hy2.sh/)
```
### 设置开机自启， 并立即启动服务
```bash
systemctl enable --now hysteria-server.service
```
### 重启服务， 通常在修改配置文件后执行
```bash
systemctl restart hysteria-server.service
```
### 查询服务状态
```bash
systemctl status hysteria-server.service
```
### 更换html路径
`/var/www/hysteria-masq/index.html`
