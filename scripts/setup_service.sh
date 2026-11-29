#!/bin/sh
set -e
[ -f /etc/tailscale/tools.sh ] && . /etc/tailscale/tools.sh

# 加载配置文件
log_info "🛠️  加载服务配置..."
safe_source "$INST_CONF" || { log_error "❌  无法加载配置文件 $INST_CONF"; exit 1; }
tailscaled_path "$MODE" >/dev/null || exit 1

# 生成服务文件
log_info "🛠️  生成服务文件..."
cat > /etc/init.d/tailscale <<"EOF"
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=90
STOP=1

[ -f /etc/tailscale/tools.sh ] && . /etc/tailscale/tools.sh

# 通用 procd 启动函数
start_tailscaled() {
  local bin_path=$1
  "$bin_path" --cleanup > /dev/null 2>&1 || true
  procd_open_instance
  procd_set_param name tailscale
  procd_set_param env TS_DEBUG_FIREWALL_MODE=auto
  procd_set_param command "$bin_path"
  procd_append_param command --port 41641
  procd_append_param command --state /etc/config/tailscaled.state
  procd_set_param respawn
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}

start_service() {
  local binary_path
  safe_source "$INST_CONF" || return 1
  binary_path=$(tailscaled_path "$MODE") || return 1
  if [ ! -x "$binary_path" ]; then
    log_info "🛠️  正在恢复 Tailscale，日志见 /tmp/tailscale_update.log"
    if ! "$CONFIG_DIR/autoupdate.sh" --restore >> /tmp/tailscale_update.log 2>&1 || [ ! -x "$binary_path" ]; then
      log_error "❌  恢复 tailscaled 失败，请检查 /tmp/tailscale_update.log" >&2
      return 1
    fi
  fi
  start_tailscaled "$binary_path"
}

stop_service() {
  log_info "🛑  停止服务..."
  [ -x "/usr/local/bin/tailscaled" ] && /usr/local/bin/tailscaled --cleanup >/dev/null 2>&1 || true
  [ -x "/tmp/tailscaled" ] && /tmp/tailscaled --cleanup >/dev/null 2>&1 || true

  if pgrep tailscaled >/dev/null 2>&1; then
    killall tailscaled >/dev/null 2>&1 || log_warn "⚠️  未能停止 tailscaled 服务"
  else
    log_info "✅  tailscaled 已停止"
  fi
}
EOF

# 设置权限
log_info "🛠️  设置权限..."
chmod +x /etc/init.d/tailscale

# 启用服务
log_info "🛠️  启用服务..."
/etc/init.d/tailscale enable || { log_error "❌  启用服务失败"; exit 1; }

# 启动服务
log_info "🛠️  启动服务..."
/etc/init.d/tailscale restart || { log_error "❌  重启服务失败, 将启动服务"; /etc/init.d/tailscale start > /dev/null 2>&1; }

log_info "🎉  Tailscale 服务已启动!"
