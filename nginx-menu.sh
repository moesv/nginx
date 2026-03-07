#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "请用 root 运行"
  exit 1
fi

SCRIPT_VERSION="v1.4.0"
WEBROOT="/var/www/html"
CERT_DIR="/etc/ssl/certs"
KEY_DIR="/etc/ssl/private"

port_443_owner() {
  ss -lntup 2>/dev/null | awk '/:443\b/ {print $0}' || true
}

check_443_reuse_mode() {
  local lines
  lines="$(port_443_owner)"
  if [[ -z "$lines" ]]; then
    echo "[INFO] 443 当前空闲，可直接签发 HTTPS"
    return 0
  fi

  if echo "$lines" | grep -qi nginx; then
    echo "[INFO] 443 已由 Nginx 占用，进入复用模式（多域名共用 443）"
    return 0
  fi

  echo "[ERROR] 443 被其他程序占用，无法由 Nginx 复用："
  echo "$lines"
  echo "请先释放 443，或把该程序迁移端口后再继续。"
  return 1
}

check_domain_points_here() {
  local domain="$1"
  local local_ip dns_ip
  local_ip="$(curl -4 -s ifconfig.me || true)"
  dns_ip="$(getent ahostsv4 "$domain" 2>/dev/null | awk 'NR==1{print $1}')"

  if [[ -z "$local_ip" || -z "$dns_ip" ]]; then
    echo "[WARN] 无法完成域名解析预检查（网络或DNS异常），将继续执行。"
    return 0
  fi

  if [[ "$local_ip" != "$dns_ip" ]]; then
    echo "[WARN] 域名解析与本机IP不一致："
    echo "       ${domain} -> ${dns_ip}"
    echo "       本机公网IP -> ${local_ip}"
    read -rp "仍继续申请证书吗？[y/N]: " ans
    [[ "${ans:-N}" == "y" || "${ans:-N}" == "Y" ]] || return 1
  else
    echo "[OK] 域名解析检查通过：${domain} -> ${dns_ip}"
  fi
  return 0
}

install_nginx() {
  echo "[1/4] 安装 Nginx..."
  apt update -y
  apt install -y nginx curl ca-certificates ufw openssl
  systemctl enable --now nginx

  echo "[2/4] 放行防火墙 80/443..."
  ufw allow 80/tcp || true
  ufw allow 443/tcp || true

  echo "[3/4] 写默认首页..."
  mkdir -p "$WEBROOT"
  cat > "$WEBROOT/index.html" <<EOF
<!doctype html>
<html>
<head><meta charset="utf-8"><title>Nginx OK</title></head>
<body style="font-family:Arial;padding:40px;">
<h1>Nginx 部署成功 ✅</h1>
<p>Host: $(hostname)</p>
<p>Time: $(date '+%F %T %Z')</p>
</body>
</html>
EOF

  echo "[4/4] 检查并重载..."
  nginx -t
  systemctl reload nginx
  echo "✅ 安装完成"
}

add_site() {
  read -rp "输入域名（如 blog.example.com）: " DOMAIN
  [[ -n "${DOMAIN:-}" ]] || { echo "域名不能为空"; return; }

  read -rp "输入反代地址（可留空=静态站，如 http://127.0.0.1:3000）: " UPSTREAM

  CONF="/etc/nginx/sites-available/${DOMAIN}"
  if [[ -n "${UPSTREAM:-}" ]]; then
    cat > "$CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};

    location / {
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_pass ${UPSTREAM};
    }
}
EOF
    ln -sfn "$CONF" "/etc/nginx/sites-enabled/${DOMAIN}"
    nginx -t && systemctl reload nginx
    echo "✅ 站点已添加（反代模式）: https://${DOMAIN} -> ${UPSTREAM}"
  else
    cat > "$CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};
    root ${WEBROOT};
    index index.html;
    location / { try_files \$uri \$uri/ /index.html; }
}
EOF
    ln -sfn "$CONF" "/etc/nginx/sites-enabled/${DOMAIN}"
    nginx -t && systemctl reload nginx
    echo "✅ 站点已添加（静态模式）: https://${DOMAIN}"
  fi
}

enable_https() {
  read -rp "输入域名（已解析到本机）: " DOMAIN
  [[ -n "${DOMAIN:-}" ]] || { echo "域名不能为空"; return; }

  if ! check_443_reuse_mode; then
    return 1
  fi
  if ! check_domain_points_here "$DOMAIN"; then
    echo "已取消 HTTPS 申请"
    return 1
  fi

  apt install -y certbot python3-certbot-nginx
  certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email --redirect
  nginx -t && systemctl reload nginx
  echo "✅ HTTPS 已启用: https://${DOMAIN}"
}

check_cert_key_match() {
  local crt="$1" key="$2"

  if ! openssl x509 -in "$crt" -noout >/dev/null 2>&1; then
    echo "[ERROR] 证书文件格式无效: $crt"
    return 1
  fi
  if ! openssl pkey -in "$key" -noout >/dev/null 2>&1; then
    echo "[ERROR] 私钥文件格式无效: $key"
    return 1
  fi

  local cert_pub key_pub
  cert_pub="$(openssl x509 -in "$crt" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform pem 2>/dev/null || true)"
  key_pub="$(openssl pkey -in "$key" -pubout -outform pem 2>/dev/null || true)"

  if [[ -z "$cert_pub" || -z "$key_pub" || "$cert_pub" != "$key_pub" ]]; then
    echo "[ERROR] 证书和私钥不匹配"
    return 1
  fi

  echo "[OK] 证书和私钥匹配"
  return 0
}

manual_cert_by_path() {
  read -rp "输入域名: " DOMAIN
  read -rp "输入证书文件路径(.crt/.pem): " CRT_PATH
  read -rp "输入私钥文件路径(.key): " KEY_PATH
  [[ -n "$DOMAIN" && -n "$CRT_PATH" && -n "$KEY_PATH" ]] || { echo "输入不能为空"; return; }
  [[ -f "$CRT_PATH" && -f "$KEY_PATH" ]] || { echo "证书或私钥文件不存在"; return; }

  mkdir -p "$CERT_DIR" "$KEY_DIR"
  install -m 644 "$CRT_PATH" "${CERT_DIR}/${DOMAIN}.crt"
  install -m 600 "$KEY_PATH" "${KEY_DIR}/${DOMAIN}.key"

  if ! check_cert_key_match "${CERT_DIR}/${DOMAIN}.crt" "${KEY_DIR}/${DOMAIN}.key"; then
    return 1
  fi

  cat > "/etc/nginx/sites-available/${DOMAIN}-ssl" <<EOF
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${DOMAIN};

    ssl_certificate ${CERT_DIR}/${DOMAIN}.crt;
    ssl_certificate_key ${KEY_DIR}/${DOMAIN}.key;

    location / {
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_pass http://127.0.0.1:3000;
    }
}
EOF
  ln -sfn "/etc/nginx/sites-available/${DOMAIN}-ssl" "/etc/nginx/sites-enabled/${DOMAIN}-ssl"
  nginx -t && systemctl reload nginx
  echo "✅ 手动证书已应用: https://${DOMAIN}"
}

manual_cert_by_paste() {
  read -rp "输入域名: " DOMAIN
  [[ -n "$DOMAIN" ]] || { echo "域名不能为空"; return; }

  CRT_FILE="${CERT_DIR}/${DOMAIN}.crt"
  KEY_FILE="${KEY_DIR}/${DOMAIN}.key"
  mkdir -p "$CERT_DIR" "$KEY_DIR"

  echo "请粘贴公钥证书内容（含 BEGIN/END），结束输入 Ctrl+D："
  cat > "$CRT_FILE"
  echo "请粘贴私钥内容（含 BEGIN/END），结束输入 Ctrl+D："
  cat > "$KEY_FILE"
  chmod 600 "$CRT_FILE" "$KEY_FILE"

  if ! check_cert_key_match "$CRT_FILE" "$KEY_FILE"; then
    return 1
  fi

  cat > "/etc/nginx/sites-available/${DOMAIN}-ssl" <<EOF
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${DOMAIN};

    ssl_certificate ${CRT_FILE};
    ssl_certificate_key ${KEY_FILE};

    location / {
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto \$scheme;
      proxy_pass http://127.0.0.1:3000;
    }
}
EOF
  ln -sfn "/etc/nginx/sites-available/${DOMAIN}-ssl" "/etc/nginx/sites-enabled/${DOMAIN}-ssl"
  nginx -t && systemctl reload nginx
  echo "✅ 粘贴证书已应用: https://${DOMAIN}"
}

show_status() {
  echo "------ Nginx 状态 ------"
  systemctl status nginx --no-pager || true
  echo "------ 监听端口 ------"
  ss -lntup | grep nginx || true
  echo "------ 443 占用情况 ------"
  if ! check_443_reuse_mode; then true; fi
  echo "------ 已启用站点 ------"
  ls -1 /etc/nginx/sites-enabled || true
}

delete_site() {
  read -rp "输入要删除的域名（如 blog.example.com）: " DOMAIN
  [[ -n "${DOMAIN:-}" ]] || { echo "域名不能为空"; return; }

  rm -f "/etc/nginx/sites-enabled/${DOMAIN}"
  rm -f "/etc/nginx/sites-available/${DOMAIN}"
  rm -f "/etc/nginx/sites-enabled/${DOMAIN}-ssl"
  rm -f "/etc/nginx/sites-available/${DOMAIN}-ssl"
  nginx -t && systemctl reload nginx
  echo "✅ 站点已删除: ${DOMAIN}"
}

menu() {
  while true; do
    cat <<EOF

============= Nginx 管理菜单 ${SCRIPT_VERSION} =============
1) 安装/修复 Nginx
2) 新增站点（静态/反代合并）
3) 启用 HTTPS（certbot）
4) 查看状态
5) 删除站点
6) 手动证书（文件路径）
7) 手动证书（粘贴公钥/私钥）
0) 退出
============================================================
EOF
    read -rp "输入编号 [0-7]: " n
    case "$n" in
      1) install_nginx ;;
      2) add_site ;;
      3) enable_https ;;
      4) show_status ;;
      5) delete_site ;;
      6) manual_cert_by_path ;;
      7) manual_cert_by_paste ;;
      0) echo "已退出"; exit 0 ;;
      *) echo "无效选项" ;;
    esac
  done
}

menu
