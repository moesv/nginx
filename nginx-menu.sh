#!/bin/bash

# ==========================================
#              一点科技 Nginx 哪吒脚本
# ==========================================
# 作者：1点科技
# 网站：https://1keji.net
# YouTube：https://www.youtube.com/@1keji_net
# GitHub：https://github.com/1keji
# ==========================================

# 检查是否以root权限运行
if [ "$EUID" -ne 0 ]; then
  echo "请以root用户运行此脚本。"
  exit 1
fi

# -------------------------------
# 检测是否安装宝塔面板
# -------------------------------
if [ -d "/www/server/panel" ]; then
  echo "检测到宝塔面板，使用宝塔面板的 Nginx 配置目录。"
  # 宝塔面板的 Nginx 虚拟主机配置通常存放在该目录下，且配置文件名需以 .conf 结尾
  NGX_CONF_DIR="/www/server/nginx/conf/vhost"
  NGX_ENABLED_DIR=""   # 宝塔环境下无需单独建立启用目录
  NGX_CONFIG_EXT=".conf"
  BAOTA=true
else
  NGX_CONF_DIR="/etc/nginx/sites-available"
  NGX_ENABLED_DIR="/etc/nginx/sites-enabled"
  NGX_CONFIG_EXT=""
  BAOTA=false
fi

# 定义需要打开的端口
REQUIRED_PORTS=(80 443)

# -------------------------------
# 封装 Nginx 配置测试及重载函数
# -------------------------------
reload_nginx() {
  if [ "$BAOTA" = true ]; then
      /www/server/nginx/sbin/nginx -t
      if [ $? -ne 0 ]; then
          echo "宝塔面板中的 Nginx 配置测试失败，请检查配置文件。"
          return 1
      fi
      /www/server/nginx/sbin/nginx -s reload
  else
      nginx -t
      if [ $? -ne 0 ]; then
          echo "Nginx 配置测试失败，请检查配置文件。"
          return 1
      fi
      systemctl reload nginx
  fi
}

# -------------------------------
# 检测并开放防火墙端口
# -------------------------------
configure_firewall() {
  echo "检测并配置防火墙以开放必要的端口..."

  # 检查 ufw
  if command -v ufw >/dev/null 2>&1; then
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

  # 检查 firewalld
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

  # 检查 iptables
  if command -v iptables >/dev/null 2>&1; then
    echo "检测到 iptables 防火墙。"
    for port in "${REQUIRED_PORTS[@]}"; do
      if ! iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
        echo "允许端口 $port ..."
        iptables -I INPUT -p tcp --dport "$port" -j ACCEPT
      else
        echo "端口 $port 已经开放。"
      fi
    done
    # 保存规则（根据系统不同可能需要调整）
    if command -v netfilter-persistent >/dev/null 2>&1; then
      netfilter-persistent save
    elif command -v service >/dev/null 2>&1; then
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
  if ! command -v certbot >/dev/null 2>&1; then
    echo "正在安装 Certbot..."
    apt update
    apt install -y certbot python3-certbot-nginx
    if [ $? -ne 0 ]; then
      echo "安装 Certbot 失败。请手动安装 Certbot 并重试。"
      exit 1
    fi
    echo "Certbot 安装完成。"
  else
    echo "Certbot 已经安装。"
  fi
}

# -------------------------------
# 安装 Nginx（若宝塔已安装，则跳过此步骤）
# -------------------------------
install_nginx() {
  if [ "$BAOTA" = true ]; then
    echo "检测到宝塔面板，跳过 Nginx 安装，由宝塔面板管理 Nginx。"
  else
    echo "更新系统包..."
    apt update && apt upgrade -y

    echo "安装 Nginx..."
    apt install -y nginx

    echo "配置防火墙以开放必要端口..."
    configure_firewall

    echo "确保 Nginx 配置目录存在..."
    mkdir -p "$NGX_CONF_DIR"
    mkdir -p "$NGX_ENABLED_DIR"

    echo "启动并启用 Nginx 服务..."
    systemctl start nginx
    systemctl enable nginx

    echo "Nginx 安装完成。"
  fi
}

# -------------------------------
# 配置反向代理（支持已有证书、手动粘贴、自动申请 Let's Encrypt 或暂不启用 HTTPS）
# -------------------------------
configure_reverse_proxy() {
  # 收集基本信息
  read -p "请输入你的域名（例如 example.com 或 sub.example.com，如无域名可留空）： " DOMAIN
  echo "请选择证书获取/使用方式："
  echo "1. 使用系统已有证书文件"
  echo "2. 粘贴证书和密钥"
  echo "3. 自动申请 Let's Encrypt 证书"
  echo "4. 暂不配置 HTTPS"
  echo "5. 生成自签名证书（无域名或测试用）"
  read -p "请输入选项 [1-5]: " ssl_option

  echo "请选择反向代理的目标地址类型："
  echo "1. HTTP"
  echo "2. HTTPS"
  read -p "请输入选项 [1-2]: " proxy_type

  read -p "请输入反向代理的目标地址（例如 http://localhost:3000 或 https://localhost:3000）： " TARGET

  # 上传文件大小（默认2M）
  read -p "请输入允许上传文件的最大大小（例如 10M，默认 2M）： " UPLOAD_SIZE
  UPLOAD_SIZE=${UPLOAD_SIZE:-2M}

  # 配置文件路径（宝塔下需以 .conf 结尾）
  CONFIG_PATH="$NGX_CONF_DIR/$DOMAIN$NGX_CONFIG_EXT"
  if [ "$BAOTA" = false ]; then
    ENABLED_PATH="$NGX_ENABLED_DIR/$DOMAIN$NGX_CONFIG_EXT"
  else
    ENABLED_PATH="$CONFIG_PATH"
  fi

  # 根据是否启用 HTTPS 设置 HTTP 配置
  if [ "$ssl_option" == "4" ]; then
    echo "正在写入 HTTP 反向代理配置（未启用 HTTPS）..."
    cat > "$CONFIG_PATH" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    client_max_body_size $UPLOAD_SIZE;

    location / {
        proxy_pass $TARGET;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400;
    }
}
EOF
  else
    echo "检测到将启用 HTTPS，HTTP 请求将自动重定向至 HTTPS..."
    cat > "$CONFIG_PATH" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}
EOF
  fi

  # 非宝塔环境下建立符号链接
  if [ "$BAOTA" = false ]; then
    if [ -L "$ENABLED_PATH" ] || [ -e "$ENABLED_PATH" ]; then
      rm -f "$ENABLED_PATH"
    fi
    ln -s "$CONFIG_PATH" "$ENABLED_PATH"
  fi

  echo "测试 Nginx 配置..."
  reload_nginx
  if [ $? -ne 0 ]; then
    echo "Nginx 配置测试失败，请检查配置文件。"
    [ "$BAOTA" = false ] && rm -f "$ENABLED_PATH"
    return
  fi

  echo "重新加载 Nginx..."
  reload_nginx

  # 若暂不配置 HTTPS，则结束
  if [ "$ssl_option" == "4" ]; then
    echo "已选择暂不配置 HTTPS。"
    echo "反向代理配置完成！你的网站现在可以通过 http://$DOMAIN 访问。"
    return
  fi

  # 处理 SSL 相关选项
  if [ "$ssl_option" == "1" ]; then
    read -p "请输入已有证书文件的路径 (例如 /etc/nginx/ssl/$DOMAIN.crt): " CERT_PATH
    read -p "请输入已有密钥文件的路径 (例如 /etc/nginx/ssl/$DOMAIN.key): " KEY_PATH

    echo "正在写入 HTTPS 配置..."
    cat >> "$CONFIG_PATH" <<EOF

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;

    client_max_body_size $UPLOAD_SIZE;

    ssl_certificate $CERT_PATH;
    ssl_certificate_key $KEY_PATH;

    location / {
        proxy_pass $TARGET;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400;
    }
}
EOF

  elif [ "$ssl_option" == "2" ]; then
    echo "请直接粘贴证书（包含 -----BEGIN CERTIFICATE----- 和 -----END CERTIFICATE-----），结束输入请按 Ctrl+D："
    PASTED_CERT=$(cat)
    echo "请直接粘贴私钥（包含 -----BEGIN PRIVATE KEY----- 和 -----END PRIVATE KEY-----），结束输入请按 Ctrl+D："
    PASTED_KEY=$(cat)

    mkdir -p /etc/nginx/ssl
    CERT_PATH="/etc/nginx/ssl/${DOMAIN}.crt"
    KEY_PATH="/etc/nginx/ssl/${DOMAIN}.key"

    echo "$PASTED_CERT" > "$CERT_PATH"
    echo "$PASTED_KEY" > "$KEY_PATH"

    echo "正在写入 HTTPS 配置..."
    cat >> "$CONFIG_PATH" <<EOF

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;

    client_max_body_size $UPLOAD_SIZE;

    ssl_certificate $CERT_PATH;
    ssl_certificate_key $KEY_PATH;

    location / {
        proxy_pass $TARGET;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400;
    }
}
EOF

  elif [ "$ssl_option" == "3" ]; then
    read -p "请输入你的邮箱地址（用于 Let's Encrypt 通知）： " EMAIL

    echo "安装 Certbot 以申请 TLS 证书..."
    install_certbot

    echo "申请 Let's Encrypt TLS 证书..."
    certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
    if [ $? -ne 0 ]; then
      echo "Certbot 申请证书失败。请检查域名的 DNS 设置是否正确。"
      return
    fi

    echo "设置自动续期..."
    systemctl enable certbot.timer
    systemctl start certbot.timer

  elif [ "$ssl_option" == "5" ]; then
    mkdir -p /etc/nginx/ssl
    CERT_PATH="/etc/nginx/ssl/${DOMAIN}.crt"
    KEY_PATH="/etc/nginx/ssl/${DOMAIN}.key"

    echo "正在生成自签名证书..."
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
      -keyout "$KEY_PATH" \
      -out "$CERT_PATH" \
      -subj "/CN=$DOMAIN"

    echo "正在写入自签名 HTTPS 配置..."
    cat >> "$CONFIG_PATH" <<EOF

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;

    client_max_body_size $UPLOAD_SIZE;

    ssl_certificate $CERT_PATH;
    ssl_certificate_key $KEY_PATH;

    location / {
        proxy_pass $TARGET;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400;
    }
}
EOF
  fi

  echo "测试 Nginx 配置..."
  reload_nginx
  if [ $? -ne 0 ]; then
    echo "Nginx 配置测试失败，请检查配置文件。"
    return
  fi

  echo "重新加载 Nginx..."
  reload_nginx

  if [ "$ssl_option" == "3" ]; then
    echo "反向代理配置完成！"
    echo "你的网站现在可以通过 https://$DOMAIN 访问。"
  elif [ "$ssl_option" == "5" ]; then
    echo "反向代理配置完成！"
    echo "你的网站现在可以通过 https://$DOMAIN 访问（使用自签名证书）。"
  else
    echo "反向代理配置完成！"
    echo "你的网站现在可以通过 https://$DOMAIN 访问（使用你提供的证书）。"
    echo "若在 Cloudflare 中使用 Full (strict) 模式，请确保证书文件包含完整链，以免出现 526 错误。"
  fi
}

# -------------------------------
# 配置复杂反向代理（包含 gRPC 和 WebSocket 支持）
# -------------------------------
configure_complex_reverse_proxy() {
  echo "==============================="
  echo "       哪吒复杂反向代理"
  echo "==============================="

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

  if [ "$http2_option" == "1" ]; then
    HTTP2_CONFIG="ssl http2"
  else
    HTTP2_CONFIG=""
  fi

  SSL_PROTOCOLS="TLSv1.2 TLSv1.3"
  SSL_SESSION_CACHE="shared:SSL:10m"

  echo "是否使用 CDN 回源（如 Cloudflare）？"
  echo "1. 是"
  echo "2. 否"
  read -p "请输入选项 [1-2]: " cdn_option

  if [ "$cdn_option" == "1" ]; then
    while true; do
      read -p "请输入你的 CDN 回源 IP 地址段（例如 0.0.0.0/0）： " CDN_IP_RANGE
      if [[ -z "$CDN_IP_RANGE" ]]; then
        echo "CDN 回源 IP 地址段不能为空，请重新输入。"
      else
        break
      fi
    done

    while true; do
      read -p "请输入 CDN 提供的私有 Header 名称（例如 CF-Connecting-IP）： " CDN_HEADER
      if [[ -z "$CDN_HEADER" ]]; then
        echo "CDN 私有 Header 名称不能为空，请重新输入。"
      else
        break
      fi
    done

    REAL_IP_CONFIG="
    set_real_ip_from $CDN_IP_RANGE;
    real_ip_header $CDN_HEADER;
    "
  else
    REAL_IP_CONFIG=""
  fi

  echo "是否配置 gRPC 服务？"
  echo "1. 是"
  echo "2. 否"
  read -p "请输入选项 [1-2]: " grpc_option
  if [ "$grpc_option" == "1" ]; then
    GRPC_ENABLED=true
  else
    GRPC_ENABLED=false
  fi

  echo "是否配置 WebSocket 服务？"
  echo "1. 是"
  echo "2. 否"
  read -p "请输入选项 [1-2]: " ws_option
  if [ "$ws_option" == "1" ]; then
    WS_ENABLED=true
  else
    WS_ENABLED=false
  fi

  if [ "$ssl_option" == "1" ]; then
    read -p "请输入已有证书文件的路径 (例如 /data/letsencrypt/fullchain.pem): " CERT_PATH
    read -p "请输入已有密钥文件的路径 (例如 /data/letsencrypt/key.pem): " KEY_PATH
  elif [ "$ssl_option" == "2" ]; then
    echo "请直接粘贴证书（包含 -----BEGIN CERTIFICATE----- 和 -----END CERTIFICATE-----），结束输入请按 Ctrl+D："
    PASTED_CERT=$(cat)
    echo "请直接粘贴私钥（包含 -----BEGIN PRIVATE KEY----- 和 -----END PRIVATE KEY-----），结束输入请按 Ctrl+D："
    PASTED_KEY=$(cat)
    mkdir -p /data/letsencrypt
    CERT_PATH="/data/letsencrypt/${DOMAIN}.crt"
    KEY_PATH="/data/letsencrypt/${DOMAIN}.key"
    echo "$PASTED_CERT" > "$CERT_PATH"
    echo "$PASTED_KEY" > "$KEY_PATH"
  elif [ "$ssl_option" == "3" ]; then
    read -p "请输入你的邮箱地址（用于 Let's Encrypt 通知）： " EMAIL
    echo "安装 Certbot 以申请 TLS 证书..."
    install_certbot
    echo "申请 Let's Encrypt TLS 证书..."
    certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --redirect
    if [ $? -ne 0 ]; then
      echo "Certbot 申请证书失败。请检查域名的 DNS 设置是否正确。"
      return
    fi
    echo "设置自动续期..."
    systemctl enable certbot.timer
    systemctl start certbot.timer
    CERT_PATH="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
    KEY_PATH="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
  elif [ "$ssl_option" == "4" ]; then
    echo "返回主菜单。"
    return
  else
    echo "无效的选项。"
    return
  fi

  CONFIG_PATH="$NGX_CONF_DIR/$DOMAIN$NGX_CONFIG_EXT"
  if [ "$BAOTA" = false ]; then
    ENABLED_PATH="$NGX_ENABLED_DIR/$DOMAIN$NGX_CONFIG_EXT"
  else
    ENABLED_PATH="$CONFIG_PATH"
  fi

  echo "正在写入复杂的 Nginx 配置..."
  cat > "$CONFIG_PATH" <<EOF
server {
    listen 443 ssl $HTTP2_CONFIG;
    listen [::]:443 ssl $HTTP2_CONFIG;
    # http2 on; # Nginx > 1.25.1，如需启用请取消注释

    server_name $DOMAIN; # 替换为你的域名
    ssl_certificate          $CERT_PATH; # 域名证书路径
    ssl_certificate_key      $KEY_PATH;    # 域名私钥路径
    ssl_stapling on;
    ssl_session_timeout 1d;
    ssl_session_cache $SSL_SESSION_CACHE;
    ssl_protocols $SSL_PROTOCOLS;

    underscores_in_headers on;
    $REAL_IP_CONFIG
EOF

  if [ "$GRPC_ENABLED" = true ]; then
    cat >> "$CONFIG_PATH" <<EOF
    # grpc 相关
    location ^~ /proto.NezhaService/ {
        grpc_set_header Host \$host;
        grpc_set_header nz-realip \$http_${CDN_HEADER};
        # 如使用最外层 Nginx，请根据情况调整真实 IP 的 header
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
    cat >> "$CONFIG_PATH" <<EOF
    # websocket 相关
    location ~* ^/api/v1/ws/(server|terminal|file)(.*)\$ {
        proxy_set_header Host \$host;
        proxy_set_header nz-realip \$http_${CDN_HEADER};
        proxy_set_header Origin https://\$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_pass http://127.0.0.1:8008;
    }
EOF
  fi

  cat >> "$CONFIG_PATH" <<EOF
    # web
    location / {
        proxy_set_header Host \$host;
        proxy_set_header nz-realip \$http_${CDN_HEADER};
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffer_size 128k;
        proxy_buffers 4 256k;
        proxy_busy_buffers_size 256k;
        proxy_max_temp_file_size 0;
        proxy_pass http://127.0.0.1:8008;
    }
}
EOF

  # 添加 HTTP 重定向配置（自动将 HTTP 请求跳转至 HTTPS）
  cat >> "$CONFIG_PATH" <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}
EOF

  # 定义 upstream
  cat >> "$CONFIG_PATH" <<EOF

upstream dashboard {
    server 127.0.0.1:8008;
    keepalive 512;
}
EOF

  if [ "$BAOTA" = false ]; then
    if [ -L "$ENABLED_PATH" ] || [ -e "$ENABLED_PATH" ]; then
      rm -f "$ENABLED_PATH"
    fi
    ln -s "$CONFIG_PATH" "$ENABLED_PATH"
  fi

  echo "测试 Nginx 配置..."
  reload_nginx
  if [ $? -ne 0 ]; then
    echo "Nginx 配置测试失败，请检查配置文件。"
    [ "$BAOTA" = false ] && rm -f "$ENABLED_PATH"
    return
  fi

  echo "重新加载 Nginx..."
  reload_nginx

  echo "复杂反向代理配置完成！你的网站现在可以通过 https://$DOMAIN 访问，配置已包含 gRPC 和 WebSocket 支持。"
}

# -------------------------------
# 管理已配置的反向代理
# -------------------------------
manage_reverse_proxy() {
  local proxy_sites=()
  for site_file in "$NGX_CONF_DIR"/*; do
    if grep -qE "proxy_pass|grpc_pass" "$site_file" 2>/dev/null; then
      proxy_sites+=("$(basename "$site_file" $NGX_CONFIG_EXT)")
    fi
  done

  if [ ${#proxy_sites[@]} -eq 0 ]; then
    echo "当前没有任何已配置的反向代理。"
    return
  fi

  echo "以下是已配置的反向代理站点列表："
  for i in "${!proxy_sites[@]}"; do
    echo "$((i+1)). ${proxy_sites[$i]}"
  done

  local choice_index
  while true; do
    read -p "请输入要管理的反向代理编号 [1-${#proxy_sites[@]}]: " choice_index
    if [[ $choice_index =~ ^[0-9]+$ ]] && [ $choice_index -ge 1 ] && [ $choice_index -le ${#proxy_sites[@]} ]; then
      break
    else
      echo "无效输入，请输入数字 1-${#proxy_sites[@]}。"
    fi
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

      reload_nginx
      if [ $? -ne 0 ]; then
        echo "Nginx 配置测试失败，请检查配置文件。"
        return
      fi
      reload_nginx
      echo "反向代理目标地址已修改完毕。"
      ;;
    2)
      read -p "确定要删除 $selected_proxy 并移除反向代理站点吗？(y/n): " del_confirm
      if [[ "$del_confirm" =~ ^[Yy]$ ]]; then
        rm -f "$proxy_conf"
        [ "$BAOTA" = false ] && rm -f "$NGX_ENABLED_DIR/$selected_proxy$NGX_CONFIG_EXT"
        reload_nginx
        if [ $? -ne 0 ]; then
          echo "Nginx 配置测试失败，请检查配置文件或手动修复。"
        else
          reload_nginx
          echo "反向代理配置已删除，并重新加载 Nginx。"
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
# 卸载 Nginx 及相关配置
# -------------------------------
uninstall_nginx() {
  read -p "确定要卸载 Nginx 及所有配置吗？(y/n): " CONFIRM
  if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
    echo "取消卸载。"
    return
  fi

  if [ "$BAOTA" = true ]; then
    echo "检测到宝塔面板，请通过宝塔面板卸载或管理 Nginx。脚本将仅尝试移除配置文件。"
    rm -rf "$NGX_CONF_DIR"/*
  else
    echo "停止并禁用 Nginx 服务..."
    systemctl stop nginx
    systemctl disable nginx

    echo "卸载 Nginx 和 Certbot..."
    apt remove --purge -y nginx certbot python3-certbot-nginx

    echo "删除 Nginx 配置文件..."
    rm -rf /etc/nginx/sites-available/
    rm -rf /etc/nginx/sites-enabled/

    echo "删除 Certbot 自动续期定时任务..."
    systemctl disable certbot.timer
    systemctl stop certbot.timer

    echo "移除防火墙中开放的端口..."
    if command -v ufw >/dev/null 2>&1; then
      for port in "${REQUIRED_PORTS[@]}"; do
        if ufw status | grep -qw "$port"; then
          echo "移除 ufw 端口 $port ..."
          ufw delete allow "$port"
        fi
      done
    elif systemctl is-active --quiet firewalld; then
      for port in "${REQUIRED_PORTS[@]}"; do
        if firewall-cmd --list-ports | grep -qw "${port}/tcp"; then
          echo "移除 firewalld 端口 $port ..."
          firewall-cmd --permanent --remove-port=${port}/tcp
        fi
      done
      firewall-cmd --reload
    elif command -v iptables >/dev/null 2>&1; then
      for port in "${REQUIRED_PORTS[@]}"; do
        if iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
          echo "移除 iptables 端口 $port ..."
          iptables -D INPUT -p tcp --dport "$port" -j ACCEPT
        fi
      done
      if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save
      elif command -v service >/dev/null 2>&1; then
        service iptables save
      fi
    else
      echo "未检测到已知的防火墙工具，请手动移除端口 ${REQUIRED_PORTS[*]} 的开放规则。"
    fi
  fi

  echo "卸载已完成。"
}

# -------------------------------
# 主菜单
# -------------------------------
while true; do
  echo "╔═══════════════════════════════════════════════╗"
  echo "║           一点科技 Nginx 哪吒脚本             ║"
  echo "║ 作者：1点科技                                 ║"
  echo "║ 网站：https://1keji.net                       ║"
  echo "║ YouTube：https://www.youtube.com/@1keji_net   ║"
  echo "╚═══════════════════════════════════════════════╝"
  echo "=================================="
  echo "1. 安装 Nginx"
  echo "2. 配置反向代理"
  echo "3. 管理反向代理"
  echo "4. 卸载 Nginx"
  echo "5. 哪吒复杂反向代理"
  echo "0. 退出"
  echo "=================================="
  read -p "请选择一个选项 [0-5]: " choice

  case $choice in
    1)
      install_nginx
      ;;
    2)
      configure_reverse_proxy
      ;;
    3)
      manage_reverse_proxy
      ;;
    4)
      uninstall_nginx
      ;;
    5)
      configure_complex_reverse_proxy
      ;;
    0)
      echo "退出脚本。"
      exit 0
      ;;
    *)
      echo "无效的选项，请重新选择。"
      ;;
  esac

  echo ""
done
