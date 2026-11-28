#!/usr/bin/env bash

set -euo pipefail

readonly repository_api=https://api.github.com/repos/shmily2-1/ddns-go
readonly release=ddns-installer-v1.0.0
readonly installer_url="$repository_api/contents/install.sh?ref=codex%2Fddns-go-installer"
readonly service=ddns-go.service
readonly binary=/usr/local/bin/ddns-go
readonly manager=/usr/local/bin/ddns
readonly config_dir=/etc/ddns-go
readonly config_file=$config_dir/config.yaml
readonly tls_cert=$config_dir/web.crt
readonly tls_key=$config_dir/web.key
readonly unit_file=/etc/systemd/system/$service
readonly interval=300
readonly web_port=9876
readonly managed='# Managed by ddns-go install.sh (shmily2-1/ddns-go)'

fail() {
    printf 'ddns: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
用法：
  sudo bash install.sh
  sudo bash install.sh -- '<Cloudflare API Token>' 'example.com,www.example.com'
  sudo ddns install

填写 Cloudflare API Token 和 IPv4 域名后自动安装。
支持单个域名，多个域名用逗号分隔，默认仅 DNS（proxied=false）。
需要开启代理的域名单独写成 www.example.com?proxied=true。
EOF
}

parse_domains() {
    local domain host domain_list=$1
    local -a entries
    local -A seen=()
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    local pattern="^($label\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\?proxied=(true|false))?$"
    domain_list=${domain_list//，/,}
    [[ $domain_list != *$'\n'* && $domain_list != *$'\r'* ]] || fail '域名列表必须在一行'
    [[ -n $domain_list && $domain_list != *, ]] || fail '域名列表含空项'
    IFS=, read -r -a entries <<< "$domain_list"
    domains=()
    for domain in "${entries[@]}"; do
        domain=${domain#"${domain%%[![:blank:]]*}"}
        domain=${domain%"${domain##*[![:blank:]]}"}
        [[ -n $domain ]] || fail '域名列表含空项'
        host=${domain%%\?*}
        [[ ${#host} -le 253 && $domain =~ $pattern ]] || fail "IPv4 域名格式无效：$domain"
        host=${host,,}
        [[ -z ${seen[$host]:-} ]] || fail "IPv4 域名重复：$host"
        seen[$host]=1
        if [[ $domain != *\?* ]]; then
            domain+='?proxied=false'
        fi
        domains+=("$host?${domain#*\?}")
    done
}

parse_args() {
    cloudflare_token=${CF_API_TOKEN:-}
    if (( $# == 2 )); then
        cloudflare_token=$1
        shift
    fi
    [[ $# -eq 1 ]] || fail '请提供一个 IPv4 域名列表，多个域名用英文逗号分隔'
    [[ -n $cloudflare_token ]] || fail '缺少 Cloudflare API Token（CF_API_TOKEN）'
    [[ $cloudflare_token =~ ^[A-Za-z0-9_-]+$ ]] || fail 'Cloudflare API Token 格式无效'
    parse_domains "$1"
    unset CF_API_TOKEN
}

ensure_dependencies() {
    local -a packages=()
    command -v curl >/dev/null || packages+=(curl)
    command -v flock >/dev/null || packages+=(util-linux)
    if [[ ${1:-} == tls ]] && ! command -v openssl >/dev/null; then
        packages+=(openssl)
    fi
    if (( ${#packages[@]} == 0 )); then
        return
    fi

    packages+=(ca-certificates)
    printf '安装缺少的依赖：%s\n' "${packages[*]}"
    if command -v apt-get >/dev/null; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${packages[@]}"
    elif command -v dnf >/dev/null; then
        dnf install -y "${packages[@]}"
    elif command -v yum >/dev/null; then
        yum install -y "${packages[@]}"
    else
        fail "未找到 apt-get、dnf 或 yum，请先安装：${packages[*]}"
    fi
    local dependency
    for dependency in curl flock; do
        command -v "$dependency" >/dev/null || fail "安装后仍缺少依赖：$dependency"
    done
}

download_binary() {
    local arch archive checksum asset_id
    case $(uname -m) in
        x86_64)
            arch=amd64
            asset_id=804694461
            checksum=8a8879f9a82507af235beb12622e34c75e489e9dc8f3b51d8d8d9fdad452c111 ;;
        aarch64|arm64)
            arch=arm64
            asset_id=804694997
            checksum=c2d1834a18f34ecf0183cf47205f72614a3be0b386a41e49879a543ef31e67f4 ;;
        armv6l|armv7l)
            arch=armv6
            asset_id=804695299
            checksum=c4f457202dabd3910d0b47782adb072ac03877c043d5c4254803172c665a786f ;;
        i386|i486|i586|i686)
            arch=386
            asset_id=804694210
            checksum=164bb2105297f719bd305d9878335e696f35b6ee95713729b55e91a710f32bb4 ;;
        riscv64)
            arch=riscv64
            asset_id=804695658
            checksum=f0349a7cb9fd641bb65156ae8eab2348a7b44c04db11d57adbf19a6c18544e47 ;;
        *) fail "没有适用于当前架构的预编译包：$(uname -m)" ;;
    esac
    archive=ddns-go-linux-$arch.tar.gz
    printf '下载 ddns-go 预编译包（%s）\n' "$arch"
    curl --proto '=https' -fsSL --connect-timeout 10 --max-time 30 \
        --retry 2 --retry-all-errors --retry-max-time 90 -H 'Accept: application/octet-stream' \
        "$repository_api/releases/assets/$asset_id?version=1.0.0" -o "$work_dir/$archive"
    (cd "$work_dir" && printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check -)
    tar -xzf "$work_dir/$archive" --no-same-owner -C "$work_dir" ddns-go
    revision=$("$work_dir/ddns-go" -v)
    [[ $revision == "$release" ]] || fail "发布包版本不符：$revision"
}

render_config() {
    printf '%s\n' "$cloudflare_token" "${domains[@]}" | "$1" -c "$2" -manage-config apply
}

render_unit() {
    local web_settings='' flags='-noweb'
    if [[ $1 == public ]]; then
        printf -v web_settings 'LoadCredential=web.crt:%s\nLoadCredential=web.key:%s\n' "$tls_cert" "$tls_key"
        flags="-l 0.0.0.0:$web_port -web-cert %d/web.crt -web-key %d/web.key"
    fi
    cat <<EOF
$managed
[Unit]
Description=ddns-go dynamic DNS updater
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
DynamicUser=yes
LoadCredential=config.yaml:$config_file
${web_settings}Environment=DDNS_GO_DAEMON=1
ExecStart=$binary -c %d/config.yaml $flags -f $interval
Restart=on-failure
RestartSec=5s
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

managed_file_or_absent() {
    [[ ! -L $1 ]] || fail "路径是符号链接：$1"
    if [[ -e $1 ]]; then
        [[ -f $1 ]] && grep -Fxq -- "$managed" "$1" || fail "路径已有文件，安装程序无法接管：$1"
    fi
}

deploy_file() {
    local file
    file=$(mktemp "$3.XXXXXX")
    if install -m "$1" -- "$2" "$file" && mv -fT -- "$file" "$3"; then
        return
    fi
    rm -f -- "$file"
    fail "无法安装文件：$3"
}

install_ddns() {
    [[ $(uname -s) == Linux && $EUID -eq 0 ]] || fail '请在 Linux 上以 root 或 sudo 运行'

    command -v systemctl >/dev/null || fail '请使用运行 systemd 的 Linux'
    ensure_dependencies
    lock_management
    local fragment
    fragment=$(systemctl show -p FragmentPath --value "$service")
    [[ -z $fragment || $fragment == "$unit_file" ]] || fail "已有服务定义：$fragment"
    managed_file_or_absent "$config_file"
    managed_file_or_absent "$unit_file"
    [[ ! -L $config_dir && ! -L $binary ]] || fail '安装目录或可执行文件是符号链接'
    [[ ! -e $binary || ( -f $binary && ( -f $config_file || -f $unit_file ) ) ]] || fail "已有文件：$binary"
    [[ ! -L $manager ]] || fail "路径是符号链接：$manager"
    if [[ -e $manager ]]; then
        [[ -f $manager ]] && grep -Fq -- 'readonly ddns_manager_script=1' "$manager" || fail "已有命令：$manager"
    fi

    prepare_work_dir
    umask 077
    download_binary
    curl --proto '=https' -fsSL --connect-timeout 10 --max-time 60 -H 'Accept: application/vnd.github.raw+json' \
        "$installer_url" -o "$work_dir/install.sh"
    bash -n "$work_dir/install.sh"
    grep -Fxq -- 'readonly ddns_manager_script=1' "$work_dir/install.sh" || fail '下载的文件不是 ddns 管理脚本'
    if [[ -f $config_file ]]; then
        install -m 0600 -- "$config_file" "$work_dir/config.yaml"
    fi
    render_config "$work_dir/ddns-go" "$work_dir/config.yaml"
    "$work_dir/ddns-go" -c "$work_dir/config.yaml" -manage-config web-disable </dev/null
    render_unit off > "$work_dir/$service"

    install -d -m 0700 -- "$config_dir"
    install -d -m 0755 -- "$(dirname -- "$binary")"
    deploy_file 0600 "$work_dir/config.yaml" "$config_file"
    deploy_file 0755 "$work_dir/ddns-go" "$binary"
    deploy_file 0644 "$work_dir/$service" "$unit_file"
    deploy_file 0755 "$work_dir/install.sh" "$manager"

    systemctl daemon-reload
    systemctl enable "$service"
    restart_managed_service restart
    systemctl is-active "$service"
    printf 'ddns-go %s 已启动。公网管理已关闭，输入 ddns 打开菜单。\n' "$revision"
}

readonly ddns_manager_script=1

run_install() {
    if [[ ${1:-} == -- ]]; then
        shift
    fi
    if (( $# > 0 )); then
        parse_args "$@"
        install_ddns
        return
    fi

    local terminal token_input domains_input
    exec {terminal}<>/dev/tty || fail '交互安装需要终端'
    printf '第 1/2 步 · 输入 Cloudflare API Token（输入隐藏）: ' >&"$terminal"
    IFS= read -rs -u "$terminal" token_input
    printf '\n第 2/2 步 · 输入 IPv4 域名（多个用逗号分隔）: ' >&"$terminal"
    IFS= read -r -u "$terminal" domains_input
    parse_args "$token_input" "$domains_input"
    unset token_input
    exec {terminal}>&-
    install_ddns
}

prepare_work_dir() {
    work_dir=$(mktemp -d)
    trap 'rm -rf -- "$work_dir"' EXIT
}

lock_management() {
    exec 9>/run/ddns-go-install.lock
    flock -n 9 || fail '另一项 ddns 管理操作正在运行'
}

require_installation() {
    managed_file_or_absent "$config_file"
    managed_file_or_absent "$unit_file"
    [[ -x $binary && -f $config_file && -f $unit_file && ! -L $config_dir && ! -L $binary ]] ||
        fail '尚未安装，或安装文件不完整。请运行 ddns install'
    local fragment
    fragment=$(systemctl show -p FragmentPath --value "$service")
    [[ $fragment == "$unit_file" ]] || fail 'systemd 服务不属于 ddns'
}

configure_ddns() {
    local domains_input
    read -rsp 'Cloudflare API Token（回车保留）: ' cloudflare_token
    printf '\n'
    read -rp 'IPv4 域名，逗号分隔（回车保留）: ' domains_input
    [[ -z $cloudflare_token || $cloudflare_token =~ ^[A-Za-z0-9_-]+$ ]] || fail 'Cloudflare API Token 格式无效'
    domains=()
    if [[ -n $domains_input ]]; then
        parse_domains "$domains_input"
    fi
    if [[ -n $cloudflare_token || -n $domains_input ]]; then
        render_config "$binary" "$config_file"
        restart_managed_service try-restart
        printf '配置已保存。\n'
    fi
}

configure_tls() {
    local public_host san
    read -rp '访问 Web 使用的公网域名或 IPv4: ' public_host
    if [[ $public_host =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octet
        local -a octets
        IFS=. read -r -a octets <<< "$public_host"
        for octet in "${octets[@]}"; do
            [[ $octet == 0 || $octet != 0* ]] && (( 10#$octet <= 255 )) || fail 'IPv4 格式无效'
        done
        san=IP:$public_host
    else
        parse_domains "$public_host"
        [[ ${#domains[@]} -eq 1 && $public_host != *\?* ]] || fail '请输入一个公网域名或 IPv4'
        public_host=${domains[0]%%\?*}
        san=DNS:$public_host
    fi
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj '/CN=ddns-go' \
        -addext "subjectAltName=$san" -keyout "$work_dir/web.key" -out "$work_dir/web.crt" 2>"$work_dir/openssl.log" ||
        { cat "$work_dir/openssl.log" >&2; fail '证书生成失败'; }
    web_host=$public_host
}

toggle_web() {
    local mode=$1
    prepare_work_dir
    install -m 0600 -- "$config_file" "$work_dir/config.yaml"
    if [[ $mode == public ]]; then
        local username password confirmation
        read -rp '公网管理用户名: ' username
        read -rsp '公网管理密码（至少 12 字节）: ' password
        printf '\n'
        read -rsp '再次输入密码: ' confirmation
        printf '\n'
        [[ -n $password && $password == "$confirmation" ]] || fail '两次输入的密码不一致'
        printf '%s\n' "$username" "$password" | "$binary" -c "$work_dir/config.yaml" -manage-config web-enable
        unset password confirmation
        ensure_dependencies tls
        configure_tls
        deploy_file 0600 "$work_dir/web.key" "$tls_key"
        deploy_file 0644 "$work_dir/web.crt" "$tls_cert"
    else
        "$binary" -c "$work_dir/config.yaml" -manage-config web-disable </dev/null
    fi
    render_unit "$mode" > "$work_dir/$service"
    deploy_file 0644 "$work_dir/$service" "$unit_file"
    deploy_file 0600 "$work_dir/config.yaml" "$config_file"
    systemctl daemon-reload
    restart_managed_service try-restart
    if [[ $mode == public ]]; then
        printf '公网 HTTPS 已配置：https://%s:%s（自签名证书）。\n' "$web_host" "$web_port"
    else
        printf '公网 Web 管理已关闭。\n'
    fi
}

uninstall_ddns() {
    local confirmation
    [[ $# -eq 0 || ( $# -eq 1 && $1 == --yes ) ]] || fail '用法：ddns uninstall [--yes]'
    if [[ ${1:-} != --yes ]]; then
        read -rp '删除服务、配置和证书，保留 ddns 菜单。输入 yes 继续: ' confirmation
        [[ $confirmation == yes ]] || return 0
    fi
    systemctl disable --now "$service"
    rm -f -- "$unit_file" "$binary" "$config_file" "$tls_cert" "$tls_key"
    systemctl daemon-reload
    printf 'ddns-go 已卸载。重新安装请运行 sudo ddns install。\n'
}

manager_usage() {
    printf '%s\n' '用法：sudo ddns [install|start|stop|restart|status|config|public-on|public-off|uninstall]'
}

restart_managed_service() {
    # A manual management action starts a fresh systemd start-limit window.
    systemctl reset-failed "$service"
    systemctl "$1" "$service"
}

dispatch() {
    local action=$1
    shift
    case $action in
        install) run_install "$@"; return ;;
        start|stop|restart|status|config|public-on|public-off|uninstall) ;;
        *) manager_usage >&2; exit 2 ;;
    esac

    if [[ $action != uninstall && $# -ne 0 ]]; then
        manager_usage >&2
        exit 2
    fi
    lock_management
    require_installation
    case $action in
        start|restart) restart_managed_service "$action" ;;
        stop) systemctl stop "$service" ;;
        status)
            systemctl show "$service" -p ActiveState -p SubState -p UnitFileState
            printf '公网 Web 状态：%s\n' "$("$binary" -c "$config_file" -manage-config web-state)" ;;
        config) configure_ddns ;;
        public-on) toggle_web public ;;
        public-off) toggle_web off ;;
        uninstall) uninstall_ddns "$@" ;;
    esac
}

manager_menu() {
    local choice action result
    while true; do
        printf '\n%s\n' 'ddns-go 管理'
        printf '%s\n' \
            '1) 安装 / 更新' '2) 启动' '3) 停止' '4) 重启' '5) 状态' \
            '6) 修改 Cloudflare Token 和域名' '7) 开启公网 Web' '8) 关闭公网 Web' \
            '9) 卸载' '0) 退出'
        read -rp '请选择: ' choice || break
        case $choice in
            1) action=install ;; 2) action=start ;; 3) action=stop ;;
            4) action=restart ;; 5) action=status ;; 6) action=config ;;
            7) action=public-on ;; 8) action=public-off ;; 9) action=uninstall ;;
            0) break ;; *) printf '请输入菜单中的编号。\n'; continue ;;
        esac
        set +e
        (set -e; dispatch "$action")
        result=$?
        set -e
        if (( result != 0 )); then printf '操作失败（退出码 %s）。\n' "$result" >&2; fi
    done
}

main() {
    if [[ ${0##*/} == ddns ]]; then
        case ${1:-} in -h|--help) manager_usage; return ;; esac
        if (( EUID != 0 )); then exec sudo -- "$0" "$@"; fi
        if (( $# == 0 )); then manager_menu; else dispatch "$@"; fi
    else
        case ${1:-} in -h|--help) usage; return ;; esac
        run_install "$@"
    fi
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    main "$@"
fi
