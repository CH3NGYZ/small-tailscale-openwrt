#!/bin/sh

set -e

. /etc/tailscale/tools.sh || exit 1
safe_source "$INST_CONF" >&2 || exit 1
ensure_arch || exit 1
apply_github_mode

GITHUB_API_LATEST_RELEASE_URL_SUFFIX="repos/CH3NGYZ/small-tailscale-openwrt/releases/latest"

latest_retry_at() {
    local headers="$1" now="$2" retry_after reset_at date_value=""

    retry_after=$(awk '
        /^[ \t]*HTTP\// { value = "" }
        tolower($1) == "retry-after:" { sub(/^[^:]*:[ \t]*/, ""); sub(/\r$/, ""); value = $0 }
        END { print value }
    ' "$headers")
    reset_at=$(awk '
        /^[ \t]*HTTP\// { remaining = ""; reset = "" }
        tolower($1) == "x-ratelimit-remaining:" { remaining = $2; sub(/\r$/, "", remaining) }
        tolower($1) == "x-ratelimit-reset:" && $2 ~ /^[0-9]+\r?$/ && length($2) <= 12 { reset = $2 + 0 }
        END { if (remaining == "0" && reset > 0) printf "%.0f\n", reset }
    ' "$headers")
    if [ -n "$retry_after" ]; then
        date_value=$(printf '%s\n' "$retry_after" | awk '
            /^[0-9]+$/ && length($0) <= 9 { printf "%.0f\n", $0 + now; next }
            NF == 6 && $6 == "GMT" {
                split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", months, " ")
                for (month = 1; month <= 12; month++)
                    if (months[month] == $3) printf "%04d-%02d-%02d %s\n", $4, month, $2, $5
            }
        ' now="$now")
        case "$date_value" in
            '') ;;
            *' '*) date_value=$(date -u -d "$date_value" +%s 2>/dev/null) || date_value="" ;;
        esac
    fi
    printf '%s\n' "$retry_after" "$date_value" "$reset_at" | awk -v now="$now" '
        NR == 1 { if ($0 != "") retry = now; next }
        /^[0-9]+$/ && $0 + 0 > retry { retry = $0 + 0 }
        END { if (retry > 0) printf "%.0f\n", retry }
    '
}

get_latest_version() (
    umask 077
    local api_url="${CUSTOM_API_PROXY}/${GITHUB_API_LATEST_RELEASE_URL_SUFFIX}"
    local cache="$RUNTIME_DIR/latest-${GITHUB_DIRECT:-false}"
    local temp_dir expires cached_version now version retry_at attempt=1 rate_limit_delay=30

    mkdir -p "$RUNTIME_DIR" || return 1
    exec 9>"$cache.lock" || return 1
    if ! flock -w "$((2 * TIME_OUT + rate_limit_delay + 15))" 9; then
        log_error "❌  等待最新版本查询超时" >&2
        return 1
    fi

    now=$(date +%s)
    if [ -r "$cache" ] && read -r expires cached_version < "$cache" && [ "$expires" -gt "$now" ]; then
        if is_release_version "$cached_version"; then
            printf '%s\n' "$cached_version"
            return 0
        fi
        log_warn "⚠️  最新版本查询暂缓，请稍后重试" >&2
        return 1
    fi

    temp_dir=$(mktemp -d "$RUNTIME_DIR/latest.XXXXXX") || return 1
    trap 'rm -f "$temp_dir/body" "$temp_dir/headers" "$temp_dir/state"; rmdir "$temp_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    while :; do
        : > "$temp_dir/headers"
        if webget "$temp_dir/body" "$api_url" "echooff" "" "$temp_dir/headers"; then
            if command -v jq >/dev/null 2>&1; then
                version=$(jq -er '.tag_name | strings' < "$temp_dir/body" 2>/dev/null) || version=""
            else
                version=$(grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' "$temp_dir/body" \
                    | sed 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/' | head -n1)
            fi
            if is_release_version "$version"; then
                printf '%s %s\n' "$(($(date +%s) + 300))" "$version" > "$temp_dir/state" &&
                    mv -f "$temp_dir/state" "$cache" || return 1
                printf '%s\n' "$version"
                return 0
            fi
            log_error "❌  API 响应缺少有效版本号" >&2
            retry_at=$(($(date +%s) + 60))
            break
        fi

        now=$(date +%s)
        retry_at=$(latest_retry_at "$temp_dir/headers" "$now")
        log_warn "⚠️  查询最新版本失败（HTTP ${WEBGET_HTTP_CODE:-未知}，下载退出码 $WEBGET_EXIT_CODE）" >&2
        if [ "$WEBGET_HTTP_CODE" = 403 ] || [ "$WEBGET_HTTP_CODE" = 429 ]; then
            if [ "$attempt" -eq 1 ] && [ "${retry_at:-0}" -le "$((now + rate_limit_delay))" ]; then
                log_warn "⚠️  ${rate_limit_delay} 秒后重试最新版本查询一次" >&2
                attempt=2
                sleep "$rate_limit_delay"
                continue
            fi
            retry_at=${retry_at:-$((now + 300))}
        fi
        if [ -n "$retry_at" ]; then
            [ "${retry_at:-0}" -gt "$now" ] || retry_at=$((now + 300))
            break
        fi

        case "$WEBGET_HTTP_CODE:$WEBGET_EXIT_CODE" in
            5??:*|*:124|*:28)
                if [ "$attempt" -eq 1 ]; then
                    attempt=2
                    sleep $((2 + $$ % 3))
                    continue
                fi
                ;;
        esac
        retry_at=$((now + 60))
        break
    done

    printf '%s\n' "$retry_at" > "$temp_dir/state" && mv -f "$temp_dir/state" "$cache"
    return 1
)

get_checksum() {
    local sums_file=$1
    local target_name=$2
    grep "$target_name" "$sums_file" | grep -v "${target_name}.build" | awk '{print $1}'
}

download_file() {
    local url=$1
    local output=$2
    local mirror_list=${3:-}
    local checksum=${4:-}

    if [ "$GITHUB_DIRECT" = "true" ] ; then
        log_info "📄  使用 GitHub 直连: https://github.com/$url"
        if webget "$output" "https://github.com/$url" "echooff"; then
            [ -n "$checksum" ] && verify_checksum "$output" "$checksum"
            return 0
        else
            return 1
        fi
    fi

    if [ -f "$mirror_list" ]; then
        while read -r mirror; do
            mirror=$(echo "$mirror" | sed 's|/*$|/|')
            log_info "🔗  使用代理镜像下载: ${mirror}${url}"
            if webget "$output" "${mirror}${url}" "echooff"; then
                if [ -n "$checksum" ]; then
                    if verify_checksum "$output" "$checksum"; then
                        return 0
                    else
                        log_warn "⚠️  校验失败，尝试下一个镜像..."
                    fi
                else
                    return 0
                fi
            fi
        done < "$mirror_list"
    fi

    log_info "🔗  镜像全部失败，尝试 GitHub 直连: https://github.com/$url"
    if webget "$output" "https://github.com/$url" "echooff"; then
        [ -n "$checksum" ] && verify_checksum "$output" "$checksum"
        return 0
    else
        return 1
    fi
}


# 主安装流程
install_tailscale() {
    local version=$1
    local binary_path=$2
    local mirror_list=$3

    local arch="$ARCH"
    local tailscale_temp_path="/tmp/tailscaled.$$"
    local release_arch_filename="tailscaled-linux-$arch"
    local release_version_suffix="CH3NGYZ/small-tailscale-openwrt/releases/download/$version"

    log_info "🔗  准备校验文件..."
    sha_file="/tmp/SHA256SUMS.$$"
    md5_file="/tmp/MD5SUMS.$$"

    # 下载校验文件
    download_file "${release_version_suffix}/SHA256SUMS.txt" "$sha_file" "$mirror_list" || log_warn "⚠️  无法获取 SHA256 校验文件"
    download_file "${release_version_suffix}/MD5SUMS.txt" "$md5_file" "$mirror_list" || log_warn "⚠️  无法获取 MD5 校验文件"

    sha256=""
    md5=""
    [ -s "$sha_file" ] && sha256=$(get_checksum "$sha_file" "$release_arch_filename")
    [ -s "$md5_file" ] && md5=$(get_checksum "$md5_file" "$release_arch_filename")

    # 下载主程序并校验
    log_info "🔗  正在下载 Tailscale $version ($arch)..."
    if ! download_file "$release_version_suffix/$release_arch_filename" "$tailscale_temp_path" "$mirror_list" "$sha256"; then
        log_warn "⚠️  SHA256 校验失败，尝试使用 MD5..."
        if ! download_file "$release_version_suffix/$release_arch_filename" "$tailscale_temp_path" "$mirror_list" "$md5"; then
            log_error "❌  校验失败，安装中止"
            rm -f "$tailscale_temp_path"
            exit 1
        fi
    fi

    # 安装
    chmod +x "$tailscale_temp_path"
    mkdir -p "${binary_path%/*}"
    mv "$tailscale_temp_path" "$binary_path"
    ln -sf "$binary_path" /usr/bin/tailscaled
    ln -sf "$binary_path" /usr/bin/tailscale
    log_info "✅  已安装到 $binary_path"

    echo "$version" > "$VERSION_FILE"
}

# 参数解析
MODE="local"
VERSION="latest"
MIRROR_LIST=""
DRY_RUN=false

while [ $# -gt 0 ]; do
    case "$1" in
        --mode=*) MODE="${1#*=}"; shift ;;
        --version=*) VERSION="${1#*=}"; shift ;;
        --mirror-list=*) MIRROR_LIST="${1#*=}"; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        *) log_error "未知参数: $1" >&2; exit 1 ;;
    esac
done

binary_path=$(tailscaled_path "$MODE") || exit 1
if [ "$VERSION" = "latest" ]; then
    VERSION=$(get_latest_version) || exit 1
elif ! is_release_version "$VERSION"; then
    log_error "❌  无效的版本号: $VERSION" >&2
    exit 1
fi

# 干跑模式（只输出版本号）
if [ "$DRY_RUN" = "true" ]; then
    echo "$VERSION"
    exit 0
fi

# 执行安装
install_tailscale "$VERSION" "$binary_path" "$MIRROR_LIST"
