#!/usr/bin/env bash

set -euo pipefail

readonly repository=https://github.com/shmily2-1/ddns-go.git
readonly branch=master
readonly service=ddns-go.service
readonly binary=/usr/local/bin/ddns-go
readonly config_dir=/etc/ddns-go
readonly config_file=$config_dir/config.yaml
readonly unit_file=/etc/systemd/system/$service
readonly interval=300
readonly ipv4_url=https://ipv4.icanhazip.com
readonly patched_go_version=1.26.11
readonly managed='# Managed by ddns-go install.sh (shmily2-1/ddns-go)'

fail() {
    printf 'ddns-go install: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
用法：
  sudo bash install.sh '<Cloudflare API Token>' 'example.com,www.example.com'
  sudo --preserve-env=CF_API_TOKEN bash install.sh 'example.com,www.example.com'

多个 IPv4 域名用英文逗号分隔，默认仅 DNS（proxied=false）。
需要开启代理的域名单独写成 www.example.com?proxied=true。
EOF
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

    local domain host domain_list=$1
    local -a entries
    local -A seen=()
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    local pattern="^($label\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\?proxied=(true|false))?$"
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
    unset CF_API_TOKEN
}

ensure_dependencies() {
    local -a packages=()
    command -v curl >/dev/null || packages+=(curl)
    command -v git >/dev/null || packages+=(git)
    command -v flock >/dev/null || packages+=(util-linux)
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
    for dependency in curl git flock; do
        command -v "$dependency" >/dev/null || fail "安装后仍缺少依赖：$dependency"
    done
}

prepare_source() {
    source_dir=$work_dir/source
    GIT_TERMINAL_PROMPT=0 git clone --depth=1 --single-branch --branch "$branch" "$repository" "$source_dir"
    revision=$(git -C "$source_dir" rev-parse --short HEAD)
}

ensure_go() {
    local go_version installed_go output arch archive url checksum
    go_version=$(awk '$1 == "go" { sub(/\r$/, "", $2); print $2; exit }' "$source_dir/go.mod")
    [[ $go_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail '无法读取 go.mod 中的 Go 版本'
    go_version=$(printf '%s\n%s\n' "$go_version" "$patched_go_version" | sort -V | tail -n 1)
    if command -v go >/dev/null; then
        output=$(GOTOOLCHAIN=local go version)
        read -r _ _ installed_go _ <<< "$output"
        if [[ $installed_go =~ ^go([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]] &&
            [[ $(printf '%s\n%s\n' "$go_version" "${BASH_REMATCH[1]}" | sort -V | tail -n 1) == "${BASH_REMATCH[1]}" ]]; then
            return
        fi
    fi
    case $(uname -m) in
        x86_64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        armv6l|armv7l) arch=armv6l ;;
        i386|i686) arch=386 ;;
        riscv64) arch=riscv64 ;;
        *) fail "当前架构需要预先安装 Go：$(uname -m)" ;;
    esac
    archive=go$go_version.linux-$arch.tar.gz
    url=https://dl.google.com/go/$archive
    checksum=$(curl --proto '=https' -fsSL --connect-timeout 10 --max-time 30 "$url.sha256")
    [[ $checksum =~ ^[a-f0-9]{64}$ ]] || fail 'Go 下载校验值格式无效'
    curl --proto '=https' -fsSL --connect-timeout 10 --max-time 300 "$url" -o "$work_dir/$archive"
    (cd "$work_dir" && printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check -)
    tar -xzf "$work_dir/$archive" -C "$work_dir"
    export PATH="$work_dir/go/bin:$PATH"
}

build_binary() {
    cd "$source_dir"
    export GOTOOLCHAIN=local CGO_ENABLED=0
    go version
    go build -mod=readonly -buildvcs=false -trimpath -ldflags "-s -w -X main.version=$revision" -o "$work_dir/ddns-go" .
}

render_config() {
    local domain
    # yaml.v3 maps untagged Go fields to lowercase keys.
    printf '%s\n' "$managed"
    cat <<EOF
dnsconf:
  - name: Cloudflare
    ipv4:
      enable: true
      gettype: url
      url: $ipv4_url
      domains:
EOF
    for domain in "${domains[@]}"; do
        printf "        - '%s'\n" "$domain"
    done
    cat <<EOF
    ipv6:
      enable: false
    dns:
      name: cloudflare
      secret: '$cloudflare_token'
    ttl: '1'
notallowwanaccess: true
EOF
}

render_unit() {
    # Use the program's existing config, listen and interval flags.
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
ExecStart=$binary -c %d/config.yaml -noweb -f $interval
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

main() {
    case ${1:-} in -h|--help) usage; return ;; esac
    parse_args "$@"
    [[ $(uname -s) == Linux && $EUID -eq 0 ]] || fail '请在 Linux 上以 root 或 sudo 运行'

    command -v systemctl >/dev/null || fail '请使用运行 systemd 的 Linux'
    ensure_dependencies
    exec 9>/run/ddns-go-install.lock
    flock -n 9 || fail '另一个 ddns-go 安装正在运行'
    local fragment
    fragment=$(systemctl show -p FragmentPath --value "$service")
    [[ -z $fragment || $fragment == "$unit_file" ]] || fail "已有服务定义：$fragment"
    managed_file_or_absent "$config_file"
    managed_file_or_absent "$unit_file"
    [[ ! -L $config_dir && ! -L $binary ]] || fail '安装目录或可执行文件是符号链接'
    [[ ! -e $binary || ( -f $binary && ( -f $config_file || -f $unit_file ) ) ]] || fail "已有文件：$binary"

    work_dir=$(mktemp -d)
    trap 'rm -rf -- "$work_dir"' EXIT
    umask 077
    curl --ipv4 --noproxy '*' --proto '=https' -fsS --connect-timeout 10 --max-time 20 "$ipv4_url" -o /dev/null
    prepare_source
    ensure_go
    (build_binary)
    render_config > "$work_dir/config.yaml"
    render_unit > "$work_dir/$service"

    install -d -m 0700 -- "$config_dir"
    install -d -m 0755 -- "$(dirname -- "$binary")"
    deploy_file 0600 "$work_dir/config.yaml" "$config_file"
    deploy_file 0755 "$work_dir/ddns-go" "$binary"
    deploy_file 0644 "$work_dir/$service" "$unit_file"

    systemctl daemon-reload
    systemctl enable "$service"
    systemctl restart "$service"
    systemctl is-active "$service"
    printf 'ddns-go %s 已启动，配置 %s\n' "$revision" "$config_file"
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    main "$@"
fi
