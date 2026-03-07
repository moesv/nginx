#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "请用 root 运行"
  exit 1
fi

SCRIPT_VERSION="v2.1.1"
CERT_DIR="/etc/ssl/certs"
KEY_DIR="/etc/ssl/private"
BACKUP_DIR="/etc/nginx/.menu-backups"

mkdir -p "$BACKUP_DIR"

port_owner() {
  local p="$1"
  ss -lntup 2>/dev/null | awk -v port=":${p}" '$0 ~ port {print $0}' || true
}

check_443_reuse_mode() {
  local lines
  lines="$(port_owner 443)"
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
    read -rp "仍继续吗？[y/N]: " ans
    [[ "${ans:-N}" == "y" || "${ans:-N}" == "Y" ]] || return 1
  else
    echo "[OK] 域名解析检查通过：${domain} -> ${dns_ip}"
  fi
  return 0
}

backup_site_file() {
  local domain="$1"
  local src="/etc/nginx/sites-available/${domain}"
  if [[ -f "$src" ]]; then
    cp -a "$src" "$BACKUP_DIR/${domain}.$(date +%Y%m%d-%H%M%S).bak"
  fi
}

rollback_last_backup() {
  read -rp "输入要回滚的域名: " DOMAIN
  [[ -n "${DOMAIN:-}" ]] || { echo "域名不能为空"; return; }
  local last
  last="$(ls -1t "$BACKUP_DIR/${DOMAIN}".*.bak 2>/dev/null | head -n 1 || true)"
  if [[ -z "$last" ]]; then
    echo "未找到该域名的备份"
    return 1
  fi

  cp -a "$last" "/etc/nginx/sites-available/${DOMAIN}"
  ln -sfn "/etc/nginx/sites-available/${DOMAIN}" "/etc/nginx/sites-enabled/${DOMAIN}"
  nginx -t && systemctl reload nginx
  echo "✅ 已回滚到: $last"
}

print_cert_mode_tip() {
  cat <<'EOF'
[证书模式提示]
- Cloudflare Origin 证书：仅适合 Cloudflare 回源链路（橙云代理场景）。
- 公网受信证书（Let's Encrypt 等）：适合浏览器直连访问。
- 如果你会直连源站，请优先用公网受信证书。
EOF
}

print_access_tips() {
  local domain="$1" mode="$2" upstream="$3"
  echo "------ 访问建议 ------"
  case "$mode" in
    80) echo "建议访问: http://${domain}" ;;
    443) echo "建议访问: https://${domain}" ;;
    both) echo "建议访问: https://${domain}（80会跳转）" ;;
  esac
  echo "反代目标: ${upstream}"
  echo "如访问异常，优先排查：DNS -> 端口占用 -> 防火墙 -> upstream服务"
}

install_nginx() {
  echo "[1/4] 安装 Nginx..."
  apt update -y
  apt install -y nginx curl ca-certificates ufw openssl certbot || apt install -y nginx curl ca-certificates ufw openssl
  systemctl enable --now nginx

  echo "[2/4] 放行防火墙 80/443..."
  ufw allow 80/tcp || true
  ufw allow 443/tcp || true

  echo "[3/4] 纯反代模式：不创建默认静态页"
  echo "[4/4] 检查并重载..."
  nginx -t
  systemctl reload nginx
  echo "✅ 安装完成"
}

save_cert_from_path() {
  local domain="$1"
  read -rp "输入证书文件路径(.crt/.pem): " CRT_PATH
  read -rp "输入私钥文件路径(.key): " KEY_PATH
  [[ -n "$CRT_PATH" && -n "$KEY_PATH" ]] || { echo "输入不能为空"; return 1; }
  [[ -f "$CRT_PATH" && -f "$KEY_PATH" ]] || { echo "证书或私钥文件不存在"; return 1; }

  mkdir -p "$CERT_DIR" "$KEY_DIR"
  install -m 644 "$CRT_PATH" "${CERT_DIR}/${domain}.crt"
  install -m 600 "$KEY_PATH" "${KEY_DIR}/${domain}.key"
  check_cert_key_match "${CERT_DIR}/${domain}.crt" "${KEY_DIR}/${domain}.key"
}

save_cert_from_paste() {
  local domain="$1"
  local crt_file="${CERT_DIR}/${domain}.crt"
  local key_file="${KEY_DIR}/${domain}.key"
  mkdir -p "$CERT_DIR" "$KEY_DIR"

  echo "请粘贴公钥证书内容（含 BEGIN/END），结束输入 Ctrl+D："
  cat > "$crt_file"
  echo "请粘贴私钥内容（含 BEGIN/END），结束输入 Ctrl+D："
  cat > "$key_file"
  chmod 644 "$crt_file"
  chmod 600 "$key_file"
  check_cert_key_match "$crt_file" "$key_file"
}

ensure_certbot_available() {
  if command -v certbot >/dev/null 2>&1; then
    return 0
  fi

  echo "[INFO] 尝试通过 snap 安装 certbot..."
  apt install -y snapd || true
  systemctl enable --now snapd || true
  snap install core || true
  snap refresh core || true
  snap install --classic certbot || true
  ln -sf /snap/bin/certbot /usr/bin/certbot || true

  command -v certbot >/dev/null 2>&1
}

issue_cert_standalone() {
  local domain="$1"
  ensure_certbot_available || { echo "[ERROR] certbot 不可用，请改用手动证书"; return 1; }

  # standalone 需要占用 80
  systemctl stop nginx || true
  certbot certonly --standalone -d "$domain" --non-interactive --agree-tos --register-unsafely-without-email
  systemctl start nginx || true

  mkdir -p "$CERT_DIR" "$KEY_DIR"
  install -m 644 "/etc/letsencrypt/live/${domain}/fullchain.pem" "${CERT_DIR}/${domain}.crt"
  install -m 600 "/etc/letsencrypt/live/${domain}/privkey.pem" "${KEY_DIR}/${domain}.key"
  check_cert_key_match "${CERT_DIR}/${domain}.crt" "${KEY_DIR}/${domain}.key"
}

ensure_cert_for_domain() {
  local domain="$1"
  local crt="${CERT_DIR}/${domain}.crt"
  local key="${KEY_DIR}/${domain}.key"

  print_cert_mode_tip

  if [[ -f "$crt" && -f "$key" ]]; then
    echo "检测到已有证书: $crt"
    read -rp "使用现有证书吗？[Y/n]: " use_old
    if [[ "${use_old:-Y}" != "n" && "${use_old:-Y}" != "N" ]]; then
      check_cert_key_match "$crt" "$key"
      return 0
    fi
  fi

  echo "选择证书来源：1) certbot自动签发  2) 手动文件路径  3) 手动粘贴"
  read -rp "输入 [1-3]: " cert_mode
  case "$cert_mode" in
    1)
      check_443_reuse_mode
      check_domain_points_here "$domain"
      issue_cert_standalone "$domain"
      ;;
    2) save_cert_from_path "$domain" ;;
    3) save_cert_from_paste "$domain" ;;
    *) echo "无效证书选项"; return 1 ;;
  esac

  # certbot后再确认文件存在
  [[ -f "$crt" && -f "$key" ]] || { echo "证书文件未就绪: $crt / $key"; return 1; }
  check_cert_key_match "$crt" "$key"
}

add_site() {
  read -rp "输入域名（如 api.example.com）: " DOMAIN
  [[ -n "${DOMAIN:-}" ]] || { echo "域名不能为空"; return; }

  read -rp "输入反代地址（如 http://127.0.0.1:3000）: " UPSTREAM
  [[ -n "${UPSTREAM:-}" ]] || { echo "反代地址不能为空"; return; }

  echo "选择模式：1) 仅80  2) 仅443  3) 80+443"
  read -rp "输入 [1-3]: " MODE_SEL
  case "$MODE_SEL" in
    1) MODE="80" ;;
    2) MODE="443" ;;
    3) MODE="both" ;;
    *) echo "无效模式"; return 1 ;;
  esac

  echo "[INFO] 当前模式: $MODE"

  if [[ "$MODE" == "443" || "$MODE" == "both" ]]; then
    echo "[INFO] 进入 443 证书流程..."
    ensure_cert_for_domain "$DOMAIN" || { echo "[ERROR] 证书流程失败，未写入 443 配置"; return 1; }
  fi

  backup_site_file "$DOMAIN"

  local CONF="/etc/nginx/sites-available/${DOMAIN}"
  local TMP_CONF
  TMP_CONF="$(mktemp)"

  if [[ "$MODE" == "80" || "$MODE" == "both" ]]; then
    {
      echo "server {"
      echo "    listen 80;"
      echo "    listen [::]:80;"
      echo "    server_name ${DOMAIN};"
      if [[ "$MODE" == "both" ]]; then
        echo "    return 301 https://\$host\$request_uri;"
      else
        echo "    location / {"
        echo "        proxy_set_header Host \$host;"
        echo "        proxy_set_header X-Real-IP \$remote_addr;"
        echo "        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
        echo "        proxy_set_header X-Forwarded-Proto \$scheme;"
        echo "        proxy_pass ${UPSTREAM};"
        echo "    }"
      fi
      echo "}"
      echo
    } >> "$TMP_CONF"
  fi

  if [[ "$MODE" == "443" || "$MODE" == "both" ]]; then
    check_443_reuse_mode || { echo "[ERROR] 443 不可用，未写入 443 配置"; rm -f "$TMP_CONF"; return 1; }

    {
      echo "server {"
      echo "    listen 443 ssl;"
      echo "    listen [::]:443 ssl;"
      echo "    server_name ${DOMAIN};"
      echo "    ssl_certificate ${CERT_DIR}/${DOMAIN}.crt;"
      echo "    ssl_certificate_key ${KEY_DIR}/${DOMAIN}.key;"
      echo "    location / {"
      echo "        proxy_set_header Host \$host;"
      echo "        proxy_set_header X-Real-IP \$remote_addr;"
      echo "        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
      echo "        proxy_set_header X-Forwarded-Proto \$scheme;"
      echo "        proxy_pass ${UPSTREAM};"
      echo "    }"
      echo "}"
    } >> "$TMP_CONF"
  fi

  install -m 644 "$TMP_CONF" "$CONF"
  rm -f "$TMP_CONF"

  ln -sfn "$CONF" "/etc/nginx/sites-enabled/${DOMAIN}"
  nginx -t && systemctl reload nginx
  echo "✅ 站点已添加"
  print_access_tips "$DOMAIN" "$MODE" "$UPSTREAM"
}

enable_https() {
  read -rp "输入域名（已解析到本机）: " DOMAIN
  [[ -n "${DOMAIN:-}" ]] || { echo "域名不能为空"; return; }

  print_cert_mode_tip

  if ! check_443_reuse_mode; then
    return 1
  fi
  if ! check_domain_points_here "$DOMAIN"; then
    echo "已取消 HTTPS 申请"
    return 1
  fi

  issue_cert_standalone "$DOMAIN"
  nginx -t && systemctl reload nginx
  echo "✅ HTTPS 已签发并可用于: https://${DOMAIN}"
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
  print_cert_mode_tip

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

  echo "✅ 证书已保存到默认路径："
  echo "   ${CERT_DIR}/${DOMAIN}.crt"
  echo "   ${KEY_DIR}/${DOMAIN}.key"
}

manual_cert_by_paste() {
  print_cert_mode_tip

  read -rp "输入域名: " DOMAIN
  [[ -n "$DOMAIN" ]] || { echo "域名不能为空"; return; }

  CRT_FILE="${CERT_DIR}/${DOMAIN}.crt"
  KEY_FILE="${KEY_DIR}/${DOMAIN}.key"
  mkdir -p "$CERT_DIR" "$KEY_DIR"

  echo "请粘贴公钥证书内容（含 BEGIN/END），结束输入 Ctrl+D："
  cat > "$CRT_FILE"
  echo "请粘贴私钥内容（含 BEGIN/END），结束输入 Ctrl+D："
  cat > "$KEY_FILE"
  chmod 644 "$CRT_FILE"
  chmod 600 "$KEY_FILE"

  if ! check_cert_key_match "$CRT_FILE" "$KEY_FILE"; then
    return 1
  fi

  echo "✅ 证书已保存到默认路径："
  echo "   ${CRT_FILE}"
  echo "   ${KEY_FILE}"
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
  nginx -t && systemctl reload nginx
  echo "✅ 站点已删除: ${DOMAIN}"
}

purge_nginx_all() {
  echo "⚠️ 正在删除 Nginx 及其配置、站点文件、证书文件..."

  systemctl stop nginx 2>/dev/null || true
  systemctl disable nginx 2>/dev/null || true

  # 删除 Nginx 目录与站点目录
  rm -rf /etc/nginx
  rm -rf /var/www/*

  # 删除 Nginx/Certbot 生成的证书目录（不触碰系统 CA 根证书库）
  rm -rf /etc/letsencrypt

  # 删除本脚本写入过的证书命名（<domain>.crt/.key）
  find /etc/ssl/certs -maxdepth 1 -type f -name '*.crt' -print0 2>/dev/null | xargs -0 -I{} sh -c 'test -f "{}" && grep -q "BEGIN CERTIFICATE" "{}" && rm -f "{}"' || true
  find /etc/ssl/private -maxdepth 1 -type f -name '*.key' -print0 2>/dev/null | xargs -0 rm -f || true

  apt purge -y nginx nginx-common nginx-core certbot || true
  apt autoremove -y || true

  echo "✅ 已删除 Nginx 及相关配置/证书文件"
}

menu() {
  while true; do
    cat <<EOF

===============================
   一点科技风格 Nginx 管理面板 ${SCRIPT_VERSION}
===============================
1. 安装(更新) Nginx
2. 反向代理配置管理
3. 站点状态查看
4. 删除指定站点
5. 删除Nginx（配置+站点+证书）
0. 退出
-------------------------------
EOF
    read -rp "请输入选项 [0-5]: " n
    case "$n" in
      1) install_nginx ;;
      2) add_site ;;
      3) show_status ;;
      4) delete_site ;;
      5) purge_nginx_all ;;
      0) echo "已退出"; exit 0 ;;
      *) echo "无效选项" ;;
    esac
  done
}

menu
