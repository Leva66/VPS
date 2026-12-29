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
bash <(curl -fsSL https://raw.githubusercontent.com/Leva66/VPS/refs/heads/main/naive.sh)
```
### 检查一下是否开启了bbr：
```bash
sysctl net.ipv4.tcp_congestion_control
```
### 修改html页面方法
替换`/var/www/naive/`里面的内容即可
### 版本升级方法
先到 发布页 看有没有新版本，有的话以 root 执行：
```bash
cd "$(mktemp -d)" &&
curl -fLO https://github.com/klzgrad/forwardproxy/releases/latest/download/caddy-forwardproxy-naive.tar.xz &&
tar -xJf caddy-forwardproxy-naive.tar.xz &&
./caddy-forwardproxy-naive/caddy validate --config /etc/naiveproxy/Caddyfile --adapter caddyfile &&
cp /usr/local/bin/caddy-naive /usr/local/bin/caddy-naive.bak &&
install -m 755 caddy-forwardproxy-naive/caddy /usr/local/bin/caddy-naive &&
systemctl restart naiveproxy &&
systemctl status naiveproxy --no-pager
```
下载或配置校验失败时，命令会停下来，原来的服务照常运行。如果新版本启动后有问题，这样回退：
```bash
cp /usr/local/bin/caddy-naive.bak /usr/local/bin/caddy-naive
systemctl restart naiveproxy
```
### 另外两点
- 客户端也要一起升级。 官方建议客户端保持最新版，这样流量特征才和当前的 Chrome 一致。
- acme.sh 偶尔升级一下，执行 /root/.acme.sh/acme.sh --upgrade。证书续期是自动的，不用手动操作。
### 生成新密码
```bash
NEW=$(openssl rand -hex 16)
sed -i -E "s/^( *basic_auth +[^ ]+ +).*/\1$NEW/" /etc/naiveproxy/Caddyfile
sed -i -E "s#(//[^:]+:)[^@]+@#\1$NEW@#" /root/naive-client.json
systemctl restart naiveproxy && echo "新密码: $NEW"
```
然后在v2rayN里面把密码改成新密码即可！
