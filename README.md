# 使用方法及注意事项
### 先启用防火墙
```bash
sudo ufw enable
```
### 安装命令
```bash
bash <(curl -fsSL https://raw.githubusercontent.com/Leva66/VPS/refs/heads/main/vps.sh)
```
### 检查一下是否开启了bbr：
```bash
sysctl net.ipv4.tcp_congestion_control
```
### 修改html页面方法
替换`/etc/haproxy/site.html`里面的内容即可
