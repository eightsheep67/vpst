#!/usr/bin/env bash
set -euo pipefail

SCRIPT_VERSION="1.0.0"

APP_DIR="/opt/oci-panel"
PUBLIC_DIR="${APP_DIR}/public"
LOG_DIR="${APP_DIR}/logs"
CONFIG_FILE="${APP_DIR}/config.json"
NODES_FILE="${APP_DIR}/nodes.json"
ENV_FILE="${APP_DIR}/.env"
ROLE_FILE="${APP_DIR}/.role"
SHORTCUT_PATH="/usr/local/bin/vpst"

PANEL_SERVICE="oci-panel"
AGENT_SERVICE="oci-agent"
PANEL_UNIT="/etc/systemd/system/${PANEL_SERVICE}.service"
AGENT_UNIT="/etc/systemd/system/${AGENT_SERVICE}.service"

DEFAULT_PANEL_PORT="${DEFAULT_PANEL_PORT:-8088}"
DEFAULT_AGENT_PORT="${DEFAULT_AGENT_PORT:-9001}"

GITHUB_REPO="${GITHUB_REPO:-eightsheep67/vpst}"
REPO_BRANCH="${REPO_BRANCH:-main}"
REPO_RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/${GITHUB_REPO}/${REPO_BRANCH}}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_err()   { echo -e "${RED}[ERR]${NC} $*" >&2; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    log_err "请使用 root 权限运行此脚本（例如: sudo bash install.sh）"
    exit 1
  fi
}

is_valid_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

check_port_in_use() {
  local port="$1"

  if command -v ss >/dev/null 2>&1; then
    if ss -tulpn 2>/dev/null | grep -E "[:.]${port}[[:space:]]" >/dev/null 2>&1; then
      return 0
    fi
  fi

  if command -v lsof >/dev/null 2>&1; then
    if lsof -iTCP:"$port" -sTCP:LISTEN -t >/dev/null 2>&1; then
      return 0
    fi
  fi

  if command -v node >/dev/null 2>&1; then
    if ! node -e "
      const net = require('net');
      const s = net.createServer();
      s.once('error', () => process.exit(1));
      s.once('listening', () => { s.close(); process.exit(0); });
      s.listen(${port}, '0.0.0.0');
    " >/dev/null 2>&1; then
      return 0
    fi
  elif command -v python3 >/dev/null 2>&1; then
    if ! python3 -c "
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind(('0.0.0.0', ${port}))
    sys.exit(0)
except OSError:
    sys.exit(1)
finally:
    s.close()
" >/dev/null 2>&1; then
      return 0
    fi
  fi

  return 1
}

show_port_occupants() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tulpn 2>/dev/null | grep -E "[:.]${port}[[:space:]]" >&2 || true
  elif command -v lsof >/dev/null 2>&1; then
    lsof -iTCP:"$port" -sTCP:LISTEN >&2 || true
  fi
}

prompt_available_port() {
  local label="$1"
  local default_port="$2"
  local chosen=""

  while true; do
    read -r -p "请输入${label}监听端口 [默认 ${default_port}]: " input_port </dev/tty
    chosen="${input_port:-$default_port}"

    if ! is_valid_port "$chosen"; then
      log_warn "端口无效，请输入 1-65535 之间的数字"
      continue
    fi

    if check_port_in_use "$chosen"; then
      log_warn "端口 ${chosen} 已被占用！"
      show_port_occupants "$chosen"
      read -r -p "是否仍要使用端口 ${chosen}？[y/N，选 N 可重新输入]: " force_use </dev/tty
      case "${force_use:-N}" in
        y|Y|yes|YES)
          log_warn "已选择继续使用被占用的端口 ${chosen}，请确保冲突进程已停止或不会抢占端口"
          break
          ;;
        *)
          continue
          ;;
      esac
    else
      log_ok "端口 ${chosen} 空闲可用"
      break
    fi
  done

  printf '%s\n' "$chosen"
}

install_shortcut() {
  local self_path
  self_path="$(readlink -f "$0" 2>/dev/null || echo "$0")"
  mkdir -p "$APP_DIR"
  if [ "$self_path" != "${APP_DIR}/install.sh" ] && [ -f "$self_path" ]; then
    cp -f "$self_path" "${APP_DIR}/install.sh"
    chmod +x "${APP_DIR}/install.sh"
  fi

  cat > "$SHORTCUT_PATH" <<EOF
#!/usr/bin/env bash
exec bash "${APP_DIR}/install.sh" "\$@"
EOF
  chmod +x "$SHORTCUT_PATH"
  log_ok "快捷口令已就绪：随时输入 ${GREEN}vpst${NC} 即可打开菜单（当前版本 v${SCRIPT_VERSION}）"
}

ensure_base_deps() {
  log_info "检查基础依赖（curl / jq / iproute2 / ca-certificates / Node.js / nexttrace / mtr）..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null
    apt-get install -y --no-install-recommends curl ca-certificates jq tar procps iproute2 mtr-tiny >/dev/null 2>&1 || \
      apt-get install -y --no-install-recommends curl ca-certificates jq tar procps iproute2 mtr >/dev/null 2>&1 || true
  fi

  if ! command -v node >/dev/null 2>&1; then
    log_info "未检测到 Node.js，正在安装 Node.js 20.x LTS..."
    if command -v apt-get >/dev/null 2>&1; then
      curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null 2>&1 || true
      apt-get install -y nodejs >/dev/null 2>&1 || apt-get install -y nodejs npm >/dev/null 2>&1
    fi
  fi

  if ! command -v nexttrace >/dev/null 2>&1; then
    log_info "尝试安装 nexttrace..."
    bash <(curl -fsSL nxtrace.org/nt) >/dev/null 2>&1 || log_warn "nexttrace 自动安装跳过，可稍后手动安装"
  fi

  if command -v node >/dev/null 2>&1; then
    log_ok "Node.js 版本: $(node -v)"
  else
    log_err "Node.js 安装失败，请手动安装后再试"
    exit 1
  fi
}

download_file() {
  local rel_path="$1"
  local dest_path="$2"
  local tmp_path="${dest_path}.tmp.$$"
  mkdir -p "$(dirname "$dest_path")"
  if curl -fsSL "${REPO_RAW_BASE}/${rel_path}" -o "$tmp_path"; then
    mv -f "$tmp_path" "$dest_path"
    return 0
  else
    rm -f "$tmp_path"
    return 1
  fi
}

sync_repo_files() {
  local mode="${1:-all}"
  local stamp
  stamp="$(date +%Y%m%d_%H%M%S)"
  mkdir -p "$APP_DIR" "$PUBLIC_DIR" "$LOG_DIR"

  download_file "VERSION" "${APP_DIR}/VERSION" >/dev/null 2>&1 || true

  local files=()
  case "$mode" in
    vps)
      files=("agent.js" "package.json")
      ;;
    panel)
      files=("server.js" "public/index.html" "package.json")
      ;;
    all|*)
      files=("agent.js" "server.js" "public/index.html" "package.json")
      ;;
  esac

  for f in "${files[@]}"; do
    local target="${APP_DIR}/${f}"
    if [ -f "$target" ]; then
      cp -a "$target" "${target}.bak.${stamp}"
    fi
    log_info "从 ${REPO_RAW_BASE}/${f} 拉取..."
    if download_file "$f" "$target"; then
      log_ok "已更新 ${f}"
    else
      if [ -f "${target}.bak.${stamp}" ]; then
        mv -f "${target}.bak.${stamp}" "$target"
        log_warn "拉取 ${f} 失败，已回退至本地备份"
      else
        log_err "拉取 ${f} 失败，且本地无该文件"
        return 1
      fi
    fi
  done
}

ensure_node_deps() {
  cd "$APP_DIR"
  if [ ! -f "${APP_DIR}/package.json" ]; then
    cat > "${APP_DIR}/package.json" <<'EOF'
{
  "name": "oci-panel",
  "version": "1.0.0",
  "private": true,
  "dependencies": {
    "express": "^4.19.2"
  }
}
EOF
  fi
  if [ ! -d "${APP_DIR}/node_modules/express" ]; then
    log_info "安装 Node.js 依赖..."
    npm install --omit=dev >/dev/null 2>&1
  fi
}

write_systemd_units() {
  local panel_port="$1"
  local agent_port="$2"

  cat > "$PANEL_UNIT" <<EOF
[Unit]
Description=OCI Trace Panel (v${SCRIPT_VERSION})
After=network.target

[Service]
Type=simple
WorkingDirectory=${APP_DIR}
Environment=PORT=${panel_port}
EnvironmentFile=-${ENV_FILE}
ExecStart=/usr/bin/node ${APP_DIR}/server.js
StandardOutput=append:${LOG_DIR}/panel.log
StandardError=append:${LOG_DIR}/panel.log
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  cat > "$AGENT_UNIT" <<EOF
[Unit]
Description=OCI Trace Agent (v${SCRIPT_VERSION})
After=network.target

[Service]
Type=simple
WorkingDirectory=${APP_DIR}
EnvironmentFile=-${ENV_FILE}
ExecStart=/usr/bin/node ${APP_DIR}/agent.js
StandardOutput=append:${LOG_DIR}/agent.log
StandardError=append:${LOG_DIR}/agent.log
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
}

install_vps() {
  require_root
  ensure_base_deps
  sync_repo_files vps
  ensure_node_deps

  local cur_port="$DEFAULT_AGENT_PORT"
  local cur_token=""
  if [ -f "$ENV_FILE" ]; then
    cur_port="$(grep -E '^PORT=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || echo "$DEFAULT_AGENT_PORT")"
    cur_token="$(grep -E '^TRACE_TOKEN=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
  fi

  local agent_port
  agent_port="$(prompt_available_port "VPS 探针" "${cur_port:-$DEFAULT_AGENT_PORT}")"
  read -r -p "请输入探针认证 Token [当前: ${cur_token:-无}，回车保持]: " input_token </dev/tty
  local final_token="${input_token:-$cur_token}"

  cat > "$ENV_FILE" <<EOF
PORT=${agent_port}
TRACE_TOKEN=${final_token}
EOF

  node -c "${APP_DIR}/agent.js"
  echo "vps" > "$ROLE_FILE"
  write_systemd_units "$DEFAULT_PANEL_PORT" "$agent_port"
  install_shortcut

  systemctl enable --now "$AGENT_SERVICE"
  systemctl restart "$AGENT_SERVICE"
  sleep 1
  systemctl status "$AGENT_SERVICE" --no-pager -l || true
  log_ok "VPS 探针端 v${SCRIPT_VERSION} 安装完成（端口: ${agent_port}，口令: vpst）"
}

install_panel() {
  require_root
  ensure_base_deps
  sync_repo_files panel
  ensure_node_deps

  local cur_port="$DEFAULT_PANEL_PORT"
  local cur_token=""
  if [ -f "$ENV_FILE" ]; then
    cur_port="$(grep -E '^PORT=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || echo "$DEFAULT_PANEL_PORT")"
    cur_token="$(grep -E '^TRACE_TOKEN=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
  fi

  local panel_port
  panel_port="$(prompt_available_port "面板服务" "${cur_port:-$DEFAULT_PANEL_PORT}")"
  read -r -p "请输入连接探针的 Token [当前: ${cur_token:-无}，回车保持]: " input_token </dev/tty
  local final_token="${input_token:-$cur_token}"
  read -r -p "请输入自动探测间隔（分钟）[默认 5]: " input_interval </dev/tty
  local interval_min="${input_interval:-5}"
  read -r -p "请输入日志保留天数 [默认 30]: " input_days </dev/tty
  local ret_days="${input_days:-30}"

  cat > "$ENV_FILE" <<EOF
PORT=${panel_port}
TRACE_TOKEN=${final_token}
EOF

  if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" <<EOF
{
  "retentionDays": ${ret_days},
  "intervalMinutes": ${interval_min},
  "probeId": "local",
  "destIp": ""
}
EOF
  fi

  if [ ! -f "$NODES_FILE" ]; then
    echo "[]" > "$NODES_FILE"
  fi

  node -c "${APP_DIR}/server.js"
  echo "panel" > "$ROLE_FILE"
  write_systemd_units "$panel_port" "$DEFAULT_AGENT_PORT"
  install_shortcut

  systemctl enable --now "$PANEL_SERVICE"
  systemctl restart "$PANEL_SERVICE"
  sleep 1
  systemctl status "$PANEL_SERVICE" --no-pager -l || true
  log_ok "面板服务器 v${SCRIPT_VERSION} 安装完成（端口: ${panel_port}，口令: vpst）"
}

reinstall_role() {
  require_root
  local cur_role=""
  [ -f "$ROLE_FILE" ] && cur_role="$(cat "$ROLE_FILE")"

  echo "请选择要重新安装的角色："
  echo "  1) VPS 探针端"
  echo "  2) 面板服务器版本"
  [ -n "$cur_role" ] && echo "  回车) 保持当前角色 (${cur_role})"
  read -r -p "输入选项: " choice </dev/tty

  case "${choice:-$cur_role}" in
    1|vps) install_vps ;;
    2|panel) install_panel ;;
    *) log_warn "已取消重新安装" ;;
  esac
}

update_scripts() {
  require_root
  local tmp_sh="/tmp/vpst_install_latest.sh"
  local tmp_ver="/tmp/vpst_version_latest.txt"

  if [ "${1:-}" != "--no-self-pull" ]; then
    local remote_ver=""
    if curl -fsSL "${REPO_RAW_BASE}/VERSION" -o "$tmp_ver"; then
      remote_ver="$(tr -d '[:space:]' < "$tmp_ver")"
      rm -f "$tmp_ver"
    fi

    if [ -n "$remote_ver" ]; then
      log_info "版本检查：当前 v${SCRIPT_VERSION} -> 远端 v${remote_ver}"
    else
      log_info "当前版本 v${SCRIPT_VERSION}，正在检查远端 install.sh..."
    fi

    if curl -fsSL "${REPO_RAW_BASE}/install.sh" -o "$tmp_sh"; then
      chmod +x "$tmp_sh"
      exec bash "$tmp_sh" --apply-synced-update
    else
      log_warn "拉取最新 install.sh 失败，使用当前本地脚本继续更新文件..."
    fi
  fi

  local role=""
  [ -f "$ROLE_FILE" ] && role="$(cat "$ROLE_FILE")"
  sync_repo_files "${role:-all}"
  ensure_node_deps

  local panel_port="$DEFAULT_PANEL_PORT"
  local agent_port="$DEFAULT_AGENT_PORT"
  if [ -f "$ENV_FILE" ]; then
    panel_port="$(grep -E '^PORT=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || echo "$DEFAULT_PANEL_PORT")"
    agent_port="$panel_port"
  fi

  write_systemd_units "$panel_port" "$agent_port"
  install_shortcut

  if [ "$role" = "panel" ] || systemctl is-active --quiet "$PANEL_SERVICE" 2>/dev/null; then
    node -c "${APP_DIR}/server.js"
    systemctl restart "$PANEL_SERVICE"
    log_ok "已重启 ${PANEL_SERVICE}（当前版本 v${SCRIPT_VERSION}）"
  fi
  if [ "$role" = "vps" ] || systemctl is-active --quiet "$AGENT_SERVICE" 2>/dev/null; then
    node -c "${APP_DIR}/agent.js"
    systemctl restart "$AGENT_SERVICE"
    log_ok "已重启 ${AGENT_SERVICE}（当前版本 v${SCRIPT_VERSION}）"
  fi
}

show_realtime_logs() {
  local role=""
  [ -f "$ROLE_FILE" ] && role="$(cat "$ROLE_FILE")"
  if [ "$role" = "vps" ] && [ -f "${LOG_DIR}/agent.log" ]; then
    log_info "正在跟踪 VPS 实时日志 (${LOG_DIR}/agent.log)，按 Ctrl+C 退出..."
    tail -f "${LOG_DIR}/agent.log"
  elif [ -f "${LOG_DIR}/panel.log" ]; then
    log_info "正在跟踪面板实时日志 (${LOG_DIR}/panel.log)，按 Ctrl+C 退出..."
    tail -f "${LOG_DIR}/panel.log"
  else
    log_info "正在跟踪 systemd 日志，按 Ctrl+C 退出..."
    journalctl -u "$PANEL_SERVICE" -u "$AGENT_SERVICE" -f -o short-iso
  fi
}

show_current_config() {
  local role="未设置"
  [ -f "$ROLE_FILE" ] && role="$(cat "$ROLE_FILE")"
  local repo_ver="未拉取"
  [ -f "${APP_DIR}/VERSION" ] && repo_ver="$(tr -d '[:space:]' < "${APP_DIR}/VERSION")"

  echo ""
  echo "================ 当前配置与状态 ================"
  echo "脚本版本 : v${SCRIPT_VERSION}（仓库版本记录: ${repo_ver}）"
  echo "仓库地址 : https://github.com/${GITHUB_REPO} (${REPO_BRANCH})"
  echo "角色类型 : ${role}"
  echo "安装目录 : ${APP_DIR}"
  echo "快捷口令 : vpst -> ${SHORTCUT_PATH}"

  if [ -f "$ENV_FILE" ]; then
    echo "--- .env ---"
    cat "$ENV_FILE"
  fi

  if [ -f "$CONFIG_FILE" ]; then
    echo "--- config.json ---"
    cat "$CONFIG_FILE"
  fi

  if [ -f "$NODES_FILE" ]; then
    echo "--- nodes.json ---"
    cat "$NODES_FILE"
  fi

  echo "--- 服务状态 ---"
  systemctl is-active "$PANEL_SERVICE" 2>/dev/null && echo "${PANEL_SERVICE}: active" || echo "${PANEL_SERVICE}: inactive/not installed"
  systemctl is-active "$AGENT_SERVICE" 2>/dev/null && echo "${AGENT_SERVICE}: active" || echo "${AGENT_SERVICE}: inactive/not installed"
  echo "================================================"
  echo ""
}

uninstall_all() {
  require_root
  read -r -p "确认卸载并删除 ${APP_DIR} 及服务与快捷口令 vpst 吗？[y/N]: " ans </dev/tty
  case "$ans" in
    y|Y|yes|YES)
      systemctl stop "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || true
      systemctl disable "$PANEL_SERVICE" "$AGENT_SERVICE" 2>/dev/null || true
      rm -f "$PANEL_UNIT" "$AGENT_UNIT" "$SHORTCUT_PATH"
      systemctl daemon-reload
      rm -rf "$APP_DIR"
      log_ok "已完整卸载并清理残留文件"
      ;;
    *)
      log_info "已取消卸载"
      ;;
  esac
}

if [ "${1:-}" = "--apply-synced-update" ]; then
  update_scripts --no-self-pull
  exit 0
fi

show_menu() {
  clear 2>/dev/null || true
  echo "=========================================="
  echo "     OCI Trace Panel 管理脚本 (v${SCRIPT_VERSION})"
  echo "     仓库: ${GITHUB_REPO} (${REPO_BRANCH})"
  echo "     快捷呼出口令: vpst"
  echo "=========================================="
  echo "  1. 安装 VPS 版本"
  echo "  2. 安装面板服务器版本"
  echo "  3. 重新安装"
  echo "  4. 更新脚本"
  echo "  5. 显示实时日志"
  echo "  6. 显示当前配置"
  echo "  9. 卸载"
  echo "  0. 退出"
  echo "=========================================="
}

main() {
  while true; do
    show_menu
    read -r -p "请选择操作 [0-9]: " opt </dev/tty
    case "$opt" in
      1) install_vps; read -r -p "按回车返回菜单..." _ </dev/tty ;;
      2) install_panel; read -r -p "按回车返回菜单..." _ </dev/tty ;;
      3) reinstall_role; read -r -p "按回车返回菜单..." _ </dev/tty ;;
      4) update_scripts; read -r -p "按回车返回菜单..." _ </dev/tty ;;
      5) show_realtime_logs ;;
      6) show_current_config; read -r -p "按回车返回菜单..." _ </dev/tty ;;
      9) uninstall_all; read -r -p "按回车返回菜单..." _ </dev/tty ;;
      0) echo "已退出"; exit 0 ;;
      *) log_warn "无效选项，请重新输入"; sleep 1 ;;
    esac
  done
}

main
