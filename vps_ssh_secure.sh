#!/bin/bash

# ==========================================
# VPS SSH 安全加固脚本
# 功能：开启密钥登录、随机高位端口、关闭密码登录
# 安全：密钥写入并验证成功后才会关闭密码登录
# ==========================================

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERR]${NC} $*"; }

SSHD_CONFIG="/etc/ssh/sshd_config"
BACKUP_DIR="/root/.ssh_secure_backup"
TS="$(date +%Y%m%d_%H%M%S)"

# -------------------------------
# 基础检查
# -------------------------------
if [ "$EUID" -ne 0 ]; then
  err "请以 root 用户运行此脚本"
  exit 1
fi

if [ ! -f "$SSHD_CONFIG" ]; then
  err "未找到 $SSHD_CONFIG，无法继续"
  exit 1
fi

if ! command -v sshd >/dev/null 2>&1; then
  err "未检测到 sshd，请先安装 openssh-server"
  exit 1
fi

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# -------------------------------
# 选择目标用户
# -------------------------------
echo
info "请选择要配置密钥登录的用户："
echo "  1) root（默认）"
echo "  2) 其他已存在用户"
read -rp "选项 [1-2，默认 1]: " USER_CHOICE
USER_CHOICE="${USER_CHOICE:-1}"

if [ "$USER_CHOICE" = "2" ]; then
  read -rp "请输入用户名: " TARGET_USER
  if ! id "$TARGET_USER" >/dev/null 2>&1; then
    err "用户 $TARGET_USER 不存在"
    exit 1
  fi
else
  TARGET_USER="root"
fi

TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
  err "无法获取用户 $TARGET_USER 的主目录"
  exit 1
fi
SSH_DIR="$TARGET_HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"

ok "目标用户：$TARGET_USER（主目录：$TARGET_HOME）"

# -------------------------------
# 公钥来源
# -------------------------------
echo
info "请选择公钥来源："
echo "  1) 粘贴已有公钥（推荐，您应已在本地生成密钥对）"
echo "  2) 在服务器上生成新的密钥对（私钥需立即下载并妥善保存）"
read -rp "选项 [1-2，默认 1]: " KEY_CHOICE
KEY_CHOICE="${KEY_CHOICE:-1}"

PUBKEY=""
GENERATED_PRIVKEY=""

if [ "$KEY_CHOICE" = "2" ]; then
  TMP_KEY="$(mktemp -d)"
  chmod 700 "$TMP_KEY"
  info "正在生成 ed25519 密钥对..."
  ssh-keygen -t ed25519 -N "" -f "$TMP_KEY/id_ed25519" -C "${TARGET_USER}@$(hostname)-${TS}" >/dev/null
  PUBKEY="$(cat "$TMP_KEY/id_ed25519.pub")"
  GENERATED_PRIVKEY="$TMP_KEY/id_ed25519"
  ok "密钥已生成"
else
  echo
  info "请粘贴公钥内容（单行，以 ssh-rsa / ssh-ed25519 / ecdsa- 等开头），回车结束："
  read -r PUBKEY
fi

# 公钥格式校验
PUBKEY="$(echo "$PUBKEY" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
if [ -z "$PUBKEY" ]; then
  err "公钥为空，已中止"
  exit 1
fi
if ! echo "$PUBKEY" | grep -Eq '^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-[a-z0-9-]+|sk-(ssh-ed25519|ecdsa-sha2-nistp256))@?[a-z0-9.-]* '; then
  err "公钥格式不合法，已中止"
  exit 1
fi

# 用 ssh-keygen 二次校验
TMP_PUB="$(mktemp)"
echo "$PUBKEY" > "$TMP_PUB"
if ! ssh-keygen -l -f "$TMP_PUB" >/dev/null 2>&1; then
  rm -f "$TMP_PUB"
  err "ssh-keygen 校验公钥失败，已中止"
  exit 1
fi
KEY_FP="$(ssh-keygen -l -f "$TMP_PUB" 2>/dev/null)"
rm -f "$TMP_PUB"
ok "公钥校验通过：$KEY_FP"

# -------------------------------
# 端口选择
# -------------------------------
gen_random_port() {
  local p
  for _ in $(seq 1 50); do
    p=$(( (RANDOM % (65535 - 10000 + 1)) + 10000 ))
    if ! ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${p}\$"; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

echo
info "请选择 SSH 端口策略："
echo "  1) 随机生成高位端口（10000-65535，推荐）"
echo "  2) 手动输入端口"
read -rp "选项 [1-2，默认 1]: " PORT_CHOICE
PORT_CHOICE="${PORT_CHOICE:-1}"

if [ "$PORT_CHOICE" = "2" ]; then
  read -rp "请输入端口号 (1024-65535): " NEW_PORT
  if ! [[ "$NEW_PORT" =~ ^[0-9]+$ ]] || [ "$NEW_PORT" -lt 1024 ] || [ "$NEW_PORT" -gt 65535 ]; then
    err "端口号无效"
    exit 1
  fi
  if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${NEW_PORT}\$"; then
    err "端口 $NEW_PORT 已被占用"
    exit 1
  fi
else
  NEW_PORT="$(gen_random_port)" || { err "随机端口生成失败"; exit 1; }
fi
ok "新 SSH 端口：$NEW_PORT"

# -------------------------------
# 当前端口
# -------------------------------
CURRENT_PORT="$(grep -Ei '^[[:space:]]*Port[[:space:]]+[0-9]+' "$SSHD_CONFIG" | tail -n1 | awk '{print $2}')"
CURRENT_PORT="${CURRENT_PORT:-22}"
info "当前 SSH 端口：$CURRENT_PORT"

# -------------------------------
# 备份
# -------------------------------
cp -a "$SSHD_CONFIG" "$BACKUP_DIR/sshd_config.$TS"
if [ -f "$AUTH_KEYS" ]; then
  cp -a "$AUTH_KEYS" "$BACKUP_DIR/authorized_keys.${TARGET_USER}.$TS"
fi
ok "已备份至 $BACKUP_DIR"

# -------------------------------
# 写入公钥
# -------------------------------
install -d -m 700 -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" "$SSH_DIR"
touch "$AUTH_KEYS"
chown "$TARGET_USER":"$(id -gn "$TARGET_USER")" "$AUTH_KEYS"
chmod 600 "$AUTH_KEYS"

if grep -qxF "$PUBKEY" "$AUTH_KEYS"; then
  ok "公钥已存在，无需重复写入"
else
  echo "$PUBKEY" >> "$AUTH_KEYS"
  ok "公钥已写入 $AUTH_KEYS"
fi

# -------------------------------
# 关键检测：公钥写入验证
# -------------------------------
verify_key_written() {
  [ -f "$AUTH_KEYS" ] || return 1
  [ "$(stat -c '%a' "$AUTH_KEYS")" = "600" ] || return 2
  [ "$(stat -c '%U' "$AUTH_KEYS")" = "$TARGET_USER" ] || return 3
  grep -qxF "$PUBKEY" "$AUTH_KEYS" || return 4
  [ "$(stat -c '%a' "$SSH_DIR")" = "700" ] || return 5
  return 0
}

if verify_key_written; then
  ok "密钥写入校验通过（文件、权限、属主、内容均正确）"
else
  rc=$?
  err "密钥写入校验失败 (code=$rc)，中止操作以避免锁死"
  exit 1
fi

# -------------------------------
# 修改 sshd_config（先只开启密钥+端口，暂不关闭密码）
# -------------------------------
update_sshd_directive() {
  local key="$1" value="$2"
  if grep -Eiq "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+" "$SSHD_CONFIG"; then
    sed -ri "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+.*|${key} ${value}|I" "$SSHD_CONFIG"
  else
    echo "${key} ${value}" >> "$SSHD_CONFIG"
  fi
}

# 移除已有 Port 行后添加新端口（保留旧端口监听以防回滚）
sed -ri '/^[[:space:]]*#?[[:space:]]*Port[[:space:]]+[0-9]+/Id' "$SSHD_CONFIG"
{
  echo "Port $NEW_PORT"
  if [ "$CURRENT_PORT" != "$NEW_PORT" ]; then
    echo "Port $CURRENT_PORT"
  fi
} >> "$SSHD_CONFIG"

update_sshd_directive "PubkeyAuthentication" "yes"
update_sshd_directive "AuthorizedKeysFile" ".ssh/authorized_keys"
# 注意：此阶段先不动 PasswordAuthentication / PermitRootLogin，等验证通过再改

# 校验 sshd 配置
if ! sshd -t 2>/tmp/sshd_test.err; then
  err "sshd 配置测试失败："
  cat /tmp/sshd_test.err
  warn "正在回滚 sshd_config..."
  cp -a "$BACKUP_DIR/sshd_config.$TS" "$SSHD_CONFIG"
  exit 1
fi
ok "sshd 配置语法校验通过"

# -------------------------------
# 防火墙开放新端口
# -------------------------------
open_firewall_port() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${port}/tcp" >/dev/null && ok "ufw 已放行 ${port}/tcp"
  fi
  if systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null
    firewall-cmd --reload >/dev/null
    ok "firewalld 已放行 ${port}/tcp"
  fi
  if command -v iptables >/dev/null 2>&1; then
    if ! iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; then
      iptables -I INPUT -p tcp --dport "$port" -j ACCEPT
      ok "iptables 已放行 ${port}/tcp（注意：如未配置持久化将在重启后失效）"
    fi
  fi
}
open_firewall_port "$NEW_PORT"

# 云厂商安全组提醒
warn "请同时在云厂商控制台的安全组/防火墙放行 TCP 端口 ${NEW_PORT}，否则可能无法连接！"

# -------------------------------
# 重启 sshd
# -------------------------------
SSHD_SERVICE="ssh"
if systemctl list-unit-files 2>/dev/null | grep -q '^sshd\.service'; then
  SSHD_SERVICE="sshd"
fi

info "重启 $SSHD_SERVICE 服务..."
if ! systemctl restart "$SSHD_SERVICE"; then
  err "$SSHD_SERVICE 重启失败，正在回滚..."
  cp -a "$BACKUP_DIR/sshd_config.$TS" "$SSHD_CONFIG"
  systemctl restart "$SSHD_SERVICE" || true
  exit 1
fi
sleep 1
if ! ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${NEW_PORT}\$"; then
  err "新端口 $NEW_PORT 未监听，回滚配置"
  cp -a "$BACKUP_DIR/sshd_config.$TS" "$SSHD_CONFIG"
  systemctl restart "$SSHD_SERVICE" || true
  exit 1
fi
ok "$SSHD_SERVICE 已重启，新端口 $NEW_PORT 正在监听"

# 如果是脚本生成的密钥，输出私钥
if [ -n "$GENERATED_PRIVKEY" ] && [ -f "$GENERATED_PRIVKEY" ]; then
  echo
  warn "================ 请立即复制并妥善保存以下私钥 ================"
  echo "保存为本地文件（如 ~/.ssh/vps_${TS}），并执行 chmod 600"
  echo "------------------------------------------------------------"
  cat "$GENERATED_PRIVKEY"
  echo "------------------------------------------------------------"
  warn "脚本结束后该私钥文件将被删除：$GENERATED_PRIVKEY"
fi

# -------------------------------
# 关键检测：让用户在新会话中验证密钥登录
# -------------------------------
SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
echo
warn "===================== 重要：请勿关闭当前 SSH 会话 ====================="
echo "请新开一个终端，使用密钥登录测试新端口（不要断开本会话）："
echo
echo "  ssh -i <你的私钥路径> -p ${NEW_PORT} ${TARGET_USER}@${SERVER_IP:-<服务器IP>}"
echo
echo "确认能成功登录后，再回到此处确认关闭密码登录。"
echo "如果新会话登录失败，请直接选 N，本脚本将保留密码登录以便您排查。"
echo "======================================================================="
echo

CONFIRMED=""
for i in 1 2 3; do
  read -rp "新会话密钥登录测试是否成功？关闭密码登录？[y/N]: " CONFIRMED
  CONFIRMED="${CONFIRMED:-N}"
  case "$CONFIRMED" in
    y|Y) CONFIRMED="Y"; break ;;
    n|N) CONFIRMED="N"; break ;;
    *) warn "请输入 y 或 n（剩余尝试 $((3-i)) 次）" ;;
  esac
done

if [ "$CONFIRMED" != "Y" ]; then
  warn "已保留密码登录。当前状态："
  echo "  - 新端口：$NEW_PORT（已监听）"
  echo "  - 旧端口：$CURRENT_PORT（仍监听，便于回滚）"
  echo "  - 密钥登录：已开启"
  echo "  - 密码登录：仍开启"
  echo "确认无误后可重新运行此脚本完成最后一步。"
  exit 0
fi

# -------------------------------
# 二次密钥校验（防止 authorized_keys 被意外清空）
# -------------------------------
if ! verify_key_written; then
  err "二次校验密钥失败，拒绝关闭密码登录！"
  exit 1
fi
ok "二次密钥校验通过"

# -------------------------------
# 关闭密码登录 + 移除旧端口
# -------------------------------
update_sshd_directive "PasswordAuthentication" "no"
update_sshd_directive "ChallengeResponseAuthentication" "no"
update_sshd_directive "KbdInteractiveAuthentication" "no"
update_sshd_directive "UsePAM" "yes"
if [ "$TARGET_USER" = "root" ]; then
  update_sshd_directive "PermitRootLogin" "prohibit-password"
fi

# 移除 50-cloud-init.conf 等可能覆盖配置的 drop-in 中的 PasswordAuthentication yes
if [ -d /etc/ssh/sshd_config.d ]; then
  for f in /etc/ssh/sshd_config.d/*.conf; do
    [ -f "$f" ] || continue
    if grep -Eiq '^[[:space:]]*PasswordAuthentication[[:space:]]+yes' "$f"; then
      cp -a "$f" "$BACKUP_DIR/$(basename "$f").$TS"
      sed -ri 's|^[[:space:]]*PasswordAuthentication[[:space:]]+yes|PasswordAuthentication no|I' "$f"
      ok "已修正 $f 中的 PasswordAuthentication"
    fi
  done
fi

# 仅保留新端口
sed -ri '/^[[:space:]]*Port[[:space:]]+[0-9]+/d' "$SSHD_CONFIG"
echo "Port $NEW_PORT" >> "$SSHD_CONFIG"

if ! sshd -t 2>/tmp/sshd_test.err; then
  err "sshd 配置测试失败，回滚到密钥已开启但密码仍开启状态"
  cp -a "$BACKUP_DIR/sshd_config.$TS" "$SSHD_CONFIG"
  systemctl restart "$SSHD_SERVICE" || true
  cat /tmp/sshd_test.err
  exit 1
fi

systemctl restart "$SSHD_SERVICE"
sleep 1

# -------------------------------
# 最终状态展示
# -------------------------------
echo
ok "========== SSH 加固完成 =========="
echo "  端口：           $NEW_PORT"
echo "  密钥登录：       已开启"
echo "  密码登录：       已关闭"
echo "  目标用户：       $TARGET_USER"
echo "  公钥指纹：       $KEY_FP"
echo "  配置备份：       $BACKUP_DIR"
echo
warn "如需回滚，执行： cp $BACKUP_DIR/sshd_config.$TS $SSHD_CONFIG && systemctl restart $SSHD_SERVICE"

# 清理生成的私钥临时文件
if [ -n "$GENERATED_PRIVKEY" ] && [ -f "$GENERATED_PRIVKEY" ]; then
  shred -u "$GENERATED_PRIVKEY" 2>/dev/null || rm -f "$GENERATED_PRIVKEY"
  rm -rf "$(dirname "$GENERATED_PRIVKEY")"
fi

exit 0
