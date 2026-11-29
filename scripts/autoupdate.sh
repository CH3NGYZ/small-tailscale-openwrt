#!/bin/sh

. /etc/tailscale/tools.sh || exit 1
safe_source "$INST_CONF" || exit 1

case "$#:${1:-}" in
    0:) [ "$AUTO_UPDATE" = "true" ] || exit 0 ;;
    1:--manual|1:--restore) ;;
    *) log_error "❌  用法：$0 [--manual|--restore]" >&2; exit 1 ;;
esac

binary_path=$(tailscaled_path "$MODE") || exit 1
(umask 077; mkdir -p "$RUNTIME_DIR") || exit 1
exec 8>"$RUNTIME_DIR/update.lock" || exit 1
if [ "${1:-}" = "--restore" ]; then
    if ! flock -w 75 8; then
        log_error "❌  等待 Tailscale 安装任务超时" >&2
        exit 1
    fi
elif ! flock -n 8; then
    log_info "⏳  另一个 Tailscale 更新任务正在运行"
    exit 0
fi

recorded=""
[ ! -s "$VERSION_FILE" ] || recorded=$(cat "$VERSION_FILE")

if [ "${1:-}" = "--restore" ]; then
    [ ! -x "$binary_path" ] || exit 0
    if is_release_version "$recorded"; then
        target_version="$recorded"
    elif is_release_version "$VERSION"; then
        target_version="$VERSION"
    else
        log_error "❌  未记录可恢复的版本，请用菜单重新安装 Tailscale" >&2
        exit 1
    fi
    log_info "⚙️  正在恢复 Tailscale $target_version"
    exec "$CONFIG_DIR/fetch_and_install.sh" --version="$target_version" --mode="$MODE" --mirror-list="$VALID_MIRRORS"
fi

if ! target_version=$("$CONFIG_DIR/fetch_and_install.sh" --dry-run); then
    log_error "❌  获取最新版本失败，已跳过更新" >&2
    exit 1
fi
if [ "$target_version" = "$recorded" ] && [ -x "$binary_path" ]; then
    log_info "✅  本地已是最新版 $target_version，无需更新"
    exit 0
fi

if ! "$CONFIG_DIR/fetch_and_install.sh" --version="$target_version" --mode="$MODE" --mirror-list="$VALID_MIRRORS"; then
    log_error "❌  更新 Tailscale $target_version 失败" >&2
    if should_notify "emergency"; then
        send_notify "❌  Tailscale 更新失败" "无法安装 $target_version，请检查日志"
    fi
    exit 1
fi

log_info "🛠️  已安装 Tailscale $target_version，正在重启服务..."
exec 8>&-
if ! /etc/init.d/tailscale restart; then
    log_error "❌  已安装 $target_version，但 Tailscale 服务重启失败" >&2
    exit 1
fi
if should_notify "update"; then
    send_notify "✅  Tailscale 已更新" "版本更新至 $target_version"
fi
