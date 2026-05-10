#!/bin/bash

# ==========================================
#        Nginx 反向代理管理脚本
# ==========================================

if [ "$EUID" -ne 0 ]; then
  echo "请以root用户运行此脚本。"
  exit 1
fi

have() { command -v "$1" >/dev/null 2>&1; }

# -------------------------------
# 检测是否安装宝塔面板
# -------------------------------
if [ -d "/www/server/panel" ]; then
  echo "检测到宝塔面板，使用宝塔面板的 Nginx 配置目录。"
  NGX_CONF_DIR="/www/server/nginx/conf/vhost"
  NGX_ENABLED_DIR=""
  NGX_CONFIG_EXT=".conf"
  BAOTA=true
else
  NGX_CONF_DIR="/etc/nginx/sites-available"
  NGX_ENABLED_DIR="/etc/nginx/sites-enabled"
  NGX_CONFIG_EXT=""
  BAOTA=false
fi

REQUIRED_PORTS=(80 443)

# -------------------------------
# 测试并重载 Nginx 配置
# -------------------------------
reload_nginx() {
  if [ "$BAOTA" = true ]; then
    if ! /www/server/nginx/sbin/nginx -t; then
      echo "宝塔面板中的 Nginx 配置测试失败，请检查配置文件。"
      return 1
    fi
    /www/server/nginx/sbin/nginx -s reload
  else
    if ! nginx -t; then
      echo "Nginx 配置测试失败，请检查配置文件。"
      return 1
    fi
    systemctl reload nginx
  fi
}

# -------------------------------
# 站点路径与启用辅助函数
# -------------------------------
enabled_path_for() {
  if [ "$BAOTA" = true ]; then
    echo "$NGX_CONF_DIR/$1$NGX_CONFIG_EXT"
  else
    echo "$NGX_ENABLED_DIR/$1$NGX_CONFIG_EXT"
  fi
}

enable_site() {
  # $1=config_path  $2=enabled_path
  if [ "$BAOTA" = false ]; then
    rm -f "$2"
    ln -s "$1" "$2"
  fi
}

# -------------------------------
# 检测并开放防火墙端口
# -------------------------------
configure_firewall() {
  echo "检测并配置防火墙以开放必要的端口..."

  if have ufw; then
    echo "检测到 ufw 防火墙。"
    for port in "${REQUIRED_PORTS[@]}"; do
      if ! ufw status | grep -qw "$port"; then
        echo "允许端口 $port ..."
        ufw allow "$port"
      else
        echo "端口 $port 已经开放。"
      fi
    done
    echo "防火墙配置完成。"
    return
  fi

  if systemctl is-active --quiet firewalld; then
    echo "检测到 firewalld 防火墙。"
    for port in "${REQUIRED_PORTS[@]}"; do
      if ! firewall-cmd --list-ports | grep -qw "${port}/tcp"; then
        echo "允许端口 $port ..."
        firewall-cmd --permanent --add-port=${port}/tcp
      else
        echo "端口 $port 已经开放。"
      fi
    done
    firewall-cmd --reload
    echo "防火墙配置完成。"
    return
  fi

  if have iptables; then
    echo "检测到 iptables 防火墙。"
    for port in "${REQUIRED_PORTS[@]}"; do
      if ! iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
        echo "允许端口 $port ..."
        iptables -I INPUT -p tcp --dport "$port" -j ACCEPT
      else
        echo "端口 $port 已经开放。"
      fi
    done
    if have netfilter-persistent; then
      netfilter-persistent save
    elif have service; then
      service iptables save
    fi
    echo "防火墙配置完成。"
    return
  fi

  echo "未检测到已知的防火墙工具（ufw、firewalld、iptables）。请手动确保端口 ${REQUIRED_PORTS[*]} 已开放。"
}

# -------------------------------
# 安装 Certbot
# -------------------------------
install_certbot() {
  if have certbot; then
    echo "Certbot 已经安装。"
    return
  fi
  echo "正在安装 Certbot..."
  apt update
  if ! apt install -y certbot python3-certbot-nginx; then
    echo "安装 Certbot 失败。请手动安装 Certbot 并重试。"
    exit 1
  fi
  echo "Certbot 安装完成。"
}

# -------------------------------
# 安装 Nginx（若宝塔已安装，则跳过此步骤）
# -------------------------------
install_nginx() {
  if [ "$BAOTA" = true ]; then
    echo "检测到宝塔面板，跳过 Nginx 安装，由宝塔面板管理 Nginx。"
    return
  fi

  echo "更新系统包..."
  apt update && apt upgrade -y

  echo "安装 Nginx..."
  apt install -y nginx

  echo "配置防火墙以开放必要端口..."
  configure_firewall

  echo "确保 Nginx 配置目录存在..."
  mkdir -p "$NGX_CONF_DIR" "$NGX_ENABLED_DIR"

  echo "启动并启用 Nginx 服务..."
  systemctl start nginx
  systemctl enable nginx

  echo "Nginx 安装完成。"
}

# -------------------------------
# 配置片段生成函数（消除重复）
# -------------------------------
write_proxy_location() {
  # $1=target
  cat <<EOF
    location / {
        proxy_pass $1;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400;
    }
EOF
}

write_http_only_server() {
  # $1=domain  $2=upload_size  $3=target
  cat <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $1;

    client_max_body_size $2;

$(write_proxy_location "$3")
}
EOF
}

write_http_redirect_server() {
  # $1=domain
  cat <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $1;
    return 301 https://\$host\$request_uri;
}
EOF
}

write_https_server() {
  # $1=domain  $2=upload_size  $3=cert_path  $4=key_path  $5=target
  cat <<EOF

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $1;

    client_max_body_size $2;

    ssl_certificate $3;
    ssl_certificate_key $4;

$(write_proxy_location "$5")
}
EOF
}

# -------------------------------
# 配置反向代理（支持已有证书、手动粘贴、自动申请 Let's Encrypt 或暂不启用 HTTPS）
# -------------------------------
configure_reverse_proxy() {
  read -p "请输入你的域名（例如 example.com 或 sub.example.com，如无域名可留空）： " DOMAIN
  echo "请选择证书获取/使用方式："
  echo "1. 使用系统已有证书文件"
  echo "2. 粘贴证书和密钥"
  echo "3. 自动申请 Let's Encrypt 证书"
  echo "4. 暂不配置 HTTPS"
  echo "5. 生成自签名证书（无域名或测试用）"
  read -p "请输入选项 [1-5]: " ssl_option

  read -p "请输入反向代理的目标地址（例如 http://localhost:3000 或 https://localhost:3000）： " TARGET

  read -p "请输入允许上传文件的最大大小（例如 10M，默认 2M）： " UPLOAD_SIZE
  UPLOAD_SIZE=${UPLOAD_SIZE:-2M}

  local config_path="$NGX_CONF_DIR/$DOMAIN$NGX_CONFIG_EXT"
  local enabled_path
  enabled_path=$(enabled_path_for "$DOMAIN")

  # 写入 HTTP 段：未启用 HTTPS 时直接代理，否则跳转 HTTPS
  if [ "$ssl_option" = "4" ]; then
    echo "正在写入 HTTP 反向代理配置（未启用 HTTPS）..."
    write_http_only_server "$DOMAIN" "$UPLOAD_SIZE" "$TARGET" > "$config_path"
  else
    echo "检测到将启用 HTTPS，HTTP 请求将自动重定向至 HTTPS..."
    write_http_redirect_server "$DOMAIN" > "$config_path"
  fi

  # 处理 SSL 选项：除选项 4 外都需要追加 HTTPS server 块
  case "$ssl_option" in
    1)
      read -p "请输入已有证书文件的路径 (例如 /etc/nginx/ssl/$DOMAIN.crt): " CERT_PATH
      read -p "请输入已有密钥文件的路径 (例如 /etc/nginx/ssl/$DOMAIN.key): " KEY_PATH
      echo "正在写入 HTTPS 配置..."
      write_https_server "$DOMAIN" "$UPLOAD_SIZE" "$CERT_PATH" "$KEY_PATH" "$TARGET" >> "$config_path"
      ;;
    2)
      mkdir -p /etc/nginx/ssl
      CERT_PATH="/etc/nginx/ssl/${DOMAIN}.crt"
      KEY_PATH="/etc/nginx/ssl/${DOMAIN}.key"
      echo "请粘贴证书内容，结束后按 Ctrl+D："
      cat > "$CERT_PATH"
      echo "请粘贴密钥内容，结束后按 Ctrl+D："
      cat > "$KEY_PATH"
      echo "正在写入 HTTPS 配置..."
      write_https_server "$DOMAIN" "$UPLOAD_SIZE" "$CERT_PATH" "$KEY_PATH" "$TARGET" >> "$config_path"
      ;;
    3)
      read -p "请输入你的邮箱地址（用于 Let's Encrypt 通知）： " EMAIL
      echo "安装 Certbot 以申请 TLS 证书..."
      install_certbot
      enable_site "$config_path" "$enabled_path"
      echo "申请 Let's Encrypt TLS 证书..."
      if ! certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect; then
        echo "Certbot 申请证书失败。请检查域名的 DNS 设置是否正确。"
        return
      fi
      echo "设置自动续期..."
      systemctl enable certbot.timer
      systemctl start certbot.timer
      echo "反向代理配置完成！你的网站现在可以通过 https://$DOMAIN 访问。"
      return
      ;;
    4) ;;
    5)
      mkdir -p /etc/nginx/ssl
      CERT_PATH="/etc/nginx/ssl/${DOMAIN}.crt"
      KEY_PATH="/etc/nginx/ssl/${DOMAIN}.key"
      echo "正在生成自签名证书..."
      openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout "$KEY_PATH" -out "$CERT_PATH" -subj "/CN=$DOMAIN"
      echo "正在写入自签名 HTTPS 配置..."
      write_https_server "$DOMAIN" "$UPLOAD_SIZE" "$CERT_PATH" "$KEY_PATH" "$TARGET" >> "$config_path"
      ;;
    *)
      echo "无效的选项。"
      rm -f "$config_path"
      return
      ;;
  esac

  enable_site "$config_path" "$enabled_path"

  echo "测试并重新加载 Nginx..."
  if ! reload_nginx; then
    [ "$BAOTA" = false ] && rm -f "$enabled_path"
    return
  fi

  case "$ssl_option" in
    4) echo "反向代理配置完成！你的网站现在可以通过 http://$DOMAIN 访问。" ;;
    5) echo "反向代理配置完成！你的网站现在可以通过 https://$DOMAIN 访问（使用自签名证书）。" ;;
    *)
      echo "反向代理配置完成！你的网站现在可以通过 https://$DOMAIN 访问（使用你提供的证书）。"
      echo "若在 Cloudflare 中使用 Full (strict) 模式，请确保证书文件包含完整链，以免出现 526 错误。"
      ;;
  esac
}

# -------------------------------
# 配置复杂反向代理（包含 gRPC 和 WebSocket 支持）
# -------------------------------
configure_complex_reverse_proxy() {
  echo "       哪吒复杂反向代理"

  read -p "请输入你的域名（例如 dashboard.example.com）： " DOMAIN
  echo "请选择证书获取/使用方式："
  echo "1. 使用系统已有证书文件"
  echo "2. 粘贴证书和密钥"
  echo "3. 自动申请 Let's Encrypt 证书"
  echo "4. 返回主菜单"
  read -p "请输入选项 [1-4]: " ssl_option

  echo "请选择是否启用 HTTP/2："
  echo "1. 启用 HTTP/2"
  echo "2. 禁用 HTTP/2"
  read -p "请输入选项 [1-2]: " http2_option

  local http2_directive=""
  [ "$http2_option" = "1" ] && http2_directive="http2"

  local ssl_protocols="TLSv1.2 TLSv1.3"
  local ssl_session_cache="shared:SSL:10m"

  echo "是否使用 CDN 回源（如 Cloudflare）？"
  echo "1. 是"
  echo "2. 否"
  read -p "请输入选项 [1-2]: " cdn_option

  local real_ip_config="" proxy_realip_line="" grpc_realip_line=""
  if [ "$cdn_option" = "1" ]; then
    local CDN_IP_RANGE CDN_HEADER
    while :; do
      read -p "请输入你的 CDN 回源 IP 地址段（例如 0.0.0.0/0）： " CDN_IP_RANGE
      [ -n "$CDN_IP_RANGE" ] && break
      echo "CDN 回源 IP 地址段不能为空，请重新输入。"
    done

    while :; do
      read -p "请输入 CDN 提供的私有 Header 名称（例如 CF-Connecting-IP）： " CDN_HEADER
      [ -n "$CDN_HEADER" ] && break
      echo "CDN 私有 Header 名称不能为空，请重新输入。"
    done

    # nginx 的 $http_* 变量名规则：小写且把 - 替换为 _
    local header_var
    header_var=$(echo "$CDN_HEADER" | tr '[:upper:]-' '[:lower:]_')
    real_ip_config="
    set_real_ip_from $CDN_IP_RANGE;
    real_ip_header $CDN_HEADER;
"
    proxy_realip_line="        proxy_set_header nz-realip \$http_${header_var};"
    grpc_realip_line="        grpc_set_header nz-realip \$http_${header_var};"
  fi

  echo "是否配置 gRPC 服务？"
  echo "1. 是"
  echo "2. 否"
  read -p "请输入选项 [1-2]: " grpc_option
  local GRPC_ENABLED=false
  [ "$grpc_option" = "1" ] && GRPC_ENABLED=true

  echo "是否配置 WebSocket 服务？"
  echo "1. 是"
  echo "2. 否"
  read -p "请输入选项 [1-2]: " ws_option
  local WS_ENABLED=false
  [ "$ws_option" = "1" ] && WS_ENABLED=true

  case "$ssl_option" in
    1)
      read -p "请输入已有证书文件的路径 (例如 /data/letsencrypt/fullchain.pem): " CERT_PATH
      read -p "请输入已有密钥文件的路径 (例如 /data/letsencrypt/key.pem): " KEY_PATH
      ;;
    2)
      mkdir -p /data/letsencrypt
      CERT_PATH="/data/letsencrypt/${DOMAIN}.crt"
      KEY_PATH="/data/letsencrypt/${DOMAIN}.key"
      echo "请粘贴证书内容，结束后按 Ctrl+D："
      cat > "$CERT_PATH"
      echo "请粘贴密钥内容，结束后按 Ctrl+D："
      cat > "$KEY_PATH"
      ;;
    3)
      read -p "请输入你的邮箱地址（用于 Let's Encrypt 通知）： " EMAIL
      echo "安装 Certbot 以申请 TLS 证书..."
      install_certbot
      echo "申请 Let's Encrypt TLS 证书..."
      if ! certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect; then
        echo "Certbot 申请证书失败。请检查域名的 DNS 设置是否正确。"
        return
      fi
      echo "设置自动续期..."
      systemctl enable certbot.timer
      systemctl start certbot.timer
      CERT_PATH="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
      KEY_PATH="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
      ;;
    4)
      echo "返回主菜单。"
      return
      ;;
    *)
      echo "无效的选项。"
      return
      ;;
  esac

  local config_path="$NGX_CONF_DIR/$DOMAIN$NGX_CONFIG_EXT"
  local enabled_path
  enabled_path=$(enabled_path_for "$DOMAIN")

  echo "正在写入复杂的 Nginx 配置..."
  {
    cat <<EOF
server {
    listen 443 ssl $http2_directive;
    listen [::]:443 ssl $http2_directive;
    # http2 on; # Nginx > 1.25.1，如需启用请取消注释

    server_name $DOMAIN;
    ssl_certificate          $CERT_PATH;
    ssl_certificate_key      $KEY_PATH;
    ssl_stapling on;
    ssl_session_timeout 1d;
    ssl_session_cache $ssl_session_cache;
    ssl_protocols $ssl_protocols;

    underscores_in_headers on;
$real_ip_config
EOF

    if [ "$GRPC_ENABLED" = true ]; then
      cat <<EOF
    # grpc 相关
    location ^~ /proto.NezhaService/ {
        grpc_set_header Host \$host;
$grpc_realip_line
        grpc_read_timeout 600s;
        grpc_send_timeout 600s;
        grpc_socket_keepalive on;
        client_max_body_size 10m;
        grpc_buffer_size 4m;
        grpc_pass grpc://dashboard;
    }
EOF
    fi

    if [ "$WS_ENABLED" = true ]; then
      cat <<EOF
    # websocket 相关
    location ~* ^/api/v1/ws/(server|terminal|file)(.*)\$ {
        proxy_set_header Host \$host;
$proxy_realip_line
        proxy_set_header Origin https://\$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_pass http://127.0.0.1:8008;
    }
EOF
    fi

    cat <<EOF
    # web
    location / {
        proxy_set_header Host \$host;
$proxy_realip_line
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffer_size 128k;
        proxy_buffers 4 256k;
        proxy_busy_buffers_size 256k;
        proxy_max_temp_file_size 0;
        proxy_pass http://127.0.0.1:8008;
    }
}

server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}

upstream dashboard {
    server 127.0.0.1:8008;
    keepalive 512;
}
EOF
  } > "$config_path"

  enable_site "$config_path" "$enabled_path"

  echo "测试并重新加载 Nginx..."
  if ! reload_nginx; then
    [ "$BAOTA" = false ] && rm -f "$enabled_path"
    return
  fi

  echo "复杂反向代理配置完成！你的网站现在可以通过 https://$DOMAIN 访问，配置已包含 gRPC 和 WebSocket 支持。"
}

# -------------------------------
# 管理已配置的反向代理
# -------------------------------
manage_reverse_proxy() {
  local proxy_sites=()
  shopt -s nullglob
  for site_file in "$NGX_CONF_DIR"/*; do
    if grep -qE "proxy_pass|grpc_pass" "$site_file" 2>/dev/null; then
      proxy_sites+=("$(basename "$site_file" "$NGX_CONFIG_EXT")")
    fi
  done
  shopt -u nullglob

  if [ ${#proxy_sites[@]} -eq 0 ]; then
    echo "当前没有任何已配置的反向代理。"
    return
  fi

  echo "以下是已配置的反向代理站点列表："
  local i
  for i in "${!proxy_sites[@]}"; do
    echo "$((i+1)). ${proxy_sites[$i]}"
  done

  local choice_index
  while true; do
    read -p "请输入要管理的反向代理编号 [1-${#proxy_sites[@]}]: " choice_index
    if [[ $choice_index =~ ^[0-9]+$ ]] && [ "$choice_index" -ge 1 ] && [ "$choice_index" -le ${#proxy_sites[@]} ]; then
      break
    fi
    echo "无效输入，请输入数字 1-${#proxy_sites[@]}。"
  done

  local selected_proxy="${proxy_sites[$((choice_index-1))]}"
  local proxy_conf="$NGX_CONF_DIR/$selected_proxy$NGX_CONFIG_EXT"
  echo "你选择了：$selected_proxy"

  echo "请选择操作："
  echo "1. 修改反向代理目标地址"
  echo "2. 删除此反向代理配置文件"
  echo "0. 返回主菜单"
  read -p "请输入选项 [0-2]: " sub_choice

  case $sub_choice in
    1)
      if grep -q "proxy_pass" "$proxy_conf"; then
        read -p "请输入新的 HTTP 反向代理目标地址（例如 http://127.0.0.1:3000）： " NEW_TARGET
        sed -i "s|\(proxy_pass\s\+\)\S\+;|\1$NEW_TARGET;|" "$proxy_conf"
        echo "已将 proxy_pass 修改为：$NEW_TARGET"
      fi

      if grep -q "grpc_pass" "$proxy_conf"; then
        read -p "请输入新的 gRPC 反向代理目标地址（例如 grpc://127.0.0.1:3000）： " NEW_GRPC_TARGET
        sed -i "s|\(grpc_pass\s\+\)\S\+;|\1$NEW_GRPC_TARGET;|" "$proxy_conf"
        echo "已将 grpc_pass 修改为：$NEW_GRPC_TARGET"
      fi

      if reload_nginx; then
        echo "反向代理目标地址已修改完毕。"
      fi
      ;;
    2)
      read -p "确定要删除 $selected_proxy 并移除反向代理站点吗？(y/n): " del_confirm
      if [[ "$del_confirm" =~ ^[Yy]$ ]]; then
        rm -f "$proxy_conf"
        [ "$BAOTA" = false ] && rm -f "$NGX_ENABLED_DIR/$selected_proxy$NGX_CONFIG_EXT"
        if reload_nginx; then
          echo "反向代理配置已删除，并重新加载 Nginx。"
        else
          echo "Nginx 配置测试失败，请检查配置文件或手动修复。"
        fi
      else
        echo "操作已取消。"
      fi
      ;;
    0)
      echo "返回主菜单。"
      return
      ;;
    *)
      echo "无效的选项。"
      ;;
  esac
}

# -------------------------------
# 卸载防火墙端口规则
# -------------------------------
remove_firewall_ports() {
  if have ufw; then
    for port in "${REQUIRED_PORTS[@]}"; do
      if ufw status | grep -qw "$port"; then
        echo "移除 ufw 端口 $port ..."
        ufw delete allow "$port"
      fi
    done
    return
  fi

  if systemctl is-active --quiet firewalld; then
    for port in "${REQUIRED_PORTS[@]}"; do
      if firewall-cmd --list-ports | grep -qw "${port}/tcp"; then
        echo "移除 firewalld 端口 $port ..."
        firewall-cmd --permanent --remove-port=${port}/tcp
      fi
    done
    firewall-cmd --reload
    return
  fi

  if have iptables; then
    for port in "${REQUIRED_PORTS[@]}"; do
      if iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
        echo "移除 iptables 端口 $port ..."
        iptables -D INPUT -p tcp --dport "$port" -j ACCEPT
      fi
    done
    if have netfilter-persistent; then
      netfilter-persistent save
    elif have service; then
      service iptables save
    fi
    return
  fi

  echo "未检测到已知的防火墙工具，请手动移除端口 ${REQUIRED_PORTS[*]} 的开放规则。"
}

# -------------------------------
# 卸载 Nginx 及相关配置
# -------------------------------
uninstall_nginx() {
  read -p "确定要卸载 Nginx 及所有配置吗？(y/n): " CONFIRM
  if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "取消卸载。"
    return
  fi

  if [ "$BAOTA" = true ]; then
    echo "检测到宝塔面板，请通过宝塔面板卸载或管理 Nginx。脚本将仅尝试移除配置文件。"
    rm -rf "$NGX_CONF_DIR"/*
    echo "卸载已完成。"
    return
  fi

  echo "停止并禁用 Nginx 服务..."
  systemctl stop nginx
  systemctl disable nginx

  echo "卸载 Nginx 和 Certbot..."
  apt remove --purge -y nginx certbot python3-certbot-nginx

  echo "删除 Nginx 配置文件..."
  rm -rf /etc/nginx/sites-available/ /etc/nginx/sites-enabled/

  echo "删除 Certbot 自动续期定时任务..."
  systemctl disable certbot.timer
  systemctl stop certbot.timer

  echo "移除防火墙中开放的端口..."
  remove_firewall_ports

  echo "卸载已完成。"
}

# -------------------------------
# 主菜单
# -------------------------------
while true; do
  echo "╔═══════════════════════════════════════════════╗"
  echo "║          Nginx 反向代理管理脚本                ║"
  echo "╚═══════════════════════════════════════════════╝"
  echo "1. 安装 Nginx"
  echo "2. 配置反向代理"
  echo "3. 管理反向代理"
  echo "4. 卸载 Nginx"
  echo "0. 退出"
  read -p "请选择一个选项 [0-4]: " choice

  case $choice in
    1) install_nginx ;;
    2) configure_reverse_proxy ;;
    3) manage_reverse_proxy ;;
    4) uninstall_nginx ;;
    0) echo "退出脚本。"; exit 0 ;;
    *) echo "无效的选项，请重新选择。" ;;
  esac

  echo ""
done
