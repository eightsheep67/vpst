#!/usr/bin/env bash
set -euo pipefail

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

log_info()  { echo -e "${BLUE}[INFO]${NC}$*" >&2; }
log_ok()    { echo -e "${GREEN}[OK]${NC}$*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}$*" >&2; }
log_err()   { echo -e "${RED}[ERR]${NC}$*" >&2; }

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

# 返回 0 表示端口已被占用，返回 1 表示未被占用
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

# 交互输入端口并检测占用；仅通过 stdout 输出最终纯数字端口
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
exec bash "${APP_DIR}/install.sh" "\
