#!/usr/bin/env bash
# Standalone iPhone/web deployment. No WeChat credentials or database required.
set -euo pipefail
export LC_ALL=C.UTF-8
umask 022

readonly base=/opt/jiashu-mobile units=/etc/systemd/system
readonly web=jiashu-mobile.service proxy=jiashu-https.service
readonly release=v0.3.15 archive=jiashu-mobile-0.1.0.zip
readonly digest=ba80b9fb50a9e9870bd093b427ecd0b7ebb0f752006d830cfcd651e32c921c6b
port=8000 domain='' check=0 tmp='' created=0
installed=()

die() { echo "家书安装失败：$*" >&2; exit 1; }

args() {
    while (($#)); do
        case "$1" in
            --check) check=1; shift ;;
            --port) port=${2:?请提供端口}; shift 2 ;;
            --domain) domain=${2:?请提供域名}; shift 2 ;;
            --help|-h)
                echo '用法：bash install.sh [--port 8000] [--domain 你的域名] [--check]'
                echo '默认只监听本机。--domain 会用独立 Caddy 服务接管空闲的 80、443 端口。'
                echo '--check 只下载和校验 ZIP，不安装服务。'
                exit 0 ;;
            *) die "未知选项 $1" ;;
        esac
    done
    if ! [[ $port =~ ^[1-9][0-9]{3,4}$ ]] || ((port < 1024 || port > 65535)); then
        die '端口范围是 1024–65535'
    fi
    if [[ $domain ]]; then
        domain=${domain,,}
        local dns='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
        [[ ${#domain} -le 253 && $domain =~ $dns ]] || die '请填写完整域名，不含协议、路径或端口'
        case "$domain" in
            example.com|*.example.com|example.org|*.example.org|*.invalid|*.local|*.test|*.localhost)
                die '请将示例域名替换成自己已解析的公网域名' ;;
        esac
    fi
}

fetch() {
    local owner
    for owner in nickfox395 Loshop-Studio; do
        if curl -qfsSL --proto '=https' --proto-redir '=https' --retry 2 \
            --connect-timeout 15 --max-time 120 -o "$tmp/package.zip" \
            "https://github.com/$owner/jiashu/releases/download/$release/$archive"; then
            (cd "$tmp"; echo "$digest  package.zip" | sha256sum -c -) || die 'SHA-256 不符，已停止'
            return
        fi
    done
    die '下载失败，请确认服务器能访问 GitHub Releases'
}

cleanup() {
    local rc=$? unit
    trap - EXIT
    if ((rc && created)); then
        for unit in "${installed[@]}"; do
            systemctl disable --now "$unit" >/dev/null 2>&1 || true
            rm -f -- "$units/$unit"
        done
        systemctl daemon-reload || true
        rm -rf -- "$base"
        echo '已移除本次创建的家书应用和服务文件。系统依赖与证书目录保留。' >&2
    fi
    [[ ! $tmp ]] || rm -rf -- "$tmp"
    exit "$rc"
}

free_port() {
    local sockets
    sockets=$(ss -H -ltn "sport = :$1")
    [[ ! $sockets ]] || die "TCP $1 已占用，请换端口或使用现有 HTTPS 反向代理"
}

health() {
    local url="http://127.0.0.1:$port" code
    systemctl is-active --quiet "$web" || return 1
    curl -qfsS --noproxy '*' --max-time 3 "$url/" -o "$tmp/index" 2>/dev/null || return 1
    cmp -s "$tmp/index" "$base/uniapp/dist/build/h5/index.html" || return 1
    code=$(curl -qsS --noproxy '*' --max-time 3 -o /dev/null -w '%{http_code}' "$url/api/messages") || return 1
    [[ $code == 401 ]]
}

summary() {
    echo "家书网页与 API 已就绪：http://127.0.0.1:$port"
    if [[ $domain ]]; then
        echo "Safari 地址 https://$domain 。证书由 Caddy 自动申请，请确认域名解析及外网 TCP 80、443。"
        echo "证书和连接状态：sudo journalctl -u $proxy -n 40"
    else
        echo "请将现有 HTTPS 站点反向代理到 127.0.0.1:$port，再用 Safari 打开域名。"
    fi
}

dependencies() {
    local pkg
    local -a missing=()
    for pkg in python3-venv fonts-wqy-zenhei ca-certificates; do
        if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) != 'install ok installed' ]]; then
            missing+=("$pkg")
        fi
    done
    if ((${#missing[@]})) || [[ $domain ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        if ((${#missing[@]})); then
            apt-get install -y --no-install-recommends "${missing[@]}" </dev/null
        fi
    fi
    if [[ $domain ]]; then
        # Extract the signed distro package without touching the system Caddy service.
        (cd "$tmp"; apt-get download caddy; dpkg-deb -x caddy_*.deb caddy)
        "$tmp/caddy/usr/bin/caddy" version
    fi
}

write_units() {
    cat > "$tmp/$web" <<EOF
[Unit]
Description=Jiashu web and mobile API
After=network.target
[Service]
DynamicUser=yes
WorkingDirectory=$base
ExecStart=$base/venv/bin/python -B -m uvicorn app.mobile:app --app-dir wechat_server --host 127.0.0.1 --port $port --workers 1 --limit-concurrency 32 --no-access-log
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
[Install]
WantedBy=multi-user.target
EOF
    if [[ $domain ]]; then
        install -m 755 "$tmp/caddy/usr/bin/caddy" "$base/caddy"
        cat > "$base/Caddyfile" <<EOF
{
    admin off
}
$domain {
    reverse_proxy 127.0.0.1:$port
}
EOF
        "$base/caddy" adapt --adapter caddyfile --config "$base/Caddyfile" >/dev/null
        cat > "$tmp/$proxy" <<EOF
[Unit]
Description=Jiashu HTTPS
After=network-online.target $web
Wants=network-online.target
[Service]
DynamicUser=yes
StateDirectory=jiashu-https
StateDirectoryMode=0700
Environment=HOME=/var/lib/jiashu-https
ExecStart=$base/caddy run --adapter caddyfile --config $base/Caddyfile
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
[Install]
WantedBy=multi-user.target
EOF
    fi
}

main() {
    args "$@"
    tmp=$(mktemp -d)
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if ((check)); then fetch; echo "已核验 $archive，未安装。"; return; fi
    ((EUID == 0)) || die '请用 sudo bash 运行安装'
    [[ -d /run/systemd/system ]] || die '需要正在运行 systemd 的 Linux 服务器'
    # shellcheck source=/dev/null
    . /etc/os-release
    case "$ID:$VERSION_ID" in
        debian:12|ubuntu:24.04) ;;
        *) die '一键安装支持 Debian 12 和 Ubuntu 24.04，其他系统请参考手动部署教程' ;;
    esac
    command -v ss >/dev/null || die '请先安装 iproute2'
    local config="$digest:$port:$domain" unit i
    local -a wanted=("$web")
    if [[ $domain ]]; then wanted+=("$proxy"); fi
    if [[ -e $base || -L $base ]]; then
        [[ ! -L $base && -f $base/installed && $(cat "$base/installed") == "$config" ]] ||
            die "$base 已存在或配置不同，未覆盖已有文件"
        for unit in "${wanted[@]}"; do
            systemctl is-active --quiet "$unit" || die "服务未运行，请检查 systemctl status $unit"
        done
        health || die '已安装的服务未通过检查，请查看日志'
        summary
        return
    fi
    for unit in "${wanted[@]}"; do
        [[ $(systemctl show -p LoadState --value "$unit") == not-found &&
           ! -e $units/$unit && ! -L $units/$unit && ! -e $units/$unit.d ]] ||
            die "已有 $unit 服务，未修改"
    done
    free_port "$port"
    if [[ $domain ]]; then
        free_port 80
        free_port 443
        getent ahosts "$domain" >/dev/null || die '域名尚未解析，请先配置 DNS'
    fi
    fetch
    dependencies
    mkdir -- "$base"
    created=1
    /usr/bin/python3 -m zipfile -e "$tmp/package.zip" "$base"
    /usr/bin/python3 -m venv "$base/venv"
    "$base/venv/bin/python" -m pip install --only-binary=:all: --disable-pip-version-check \
        -r "$base/wechat_server/mobile-requirements.txt" </dev/null
    (cd "$base/wechat_server"; "$base/venv/bin/python" -B -c \
        'from app.mobile import app, ROOT; from app.renderer import require_cjk_font; from app.zhongyu import load_native_templates; require_cjk_font(); load_native_templates(ROOT / "assets/native_note")')
    write_units
    for unit in "${wanted[@]}"; do
        (set -C; cat "$tmp/$unit" > "$units/$unit")
        installed+=("$unit")
    done
    systemctl daemon-reload
    systemctl enable --now "$web"
    for ((i=0; i<30; i++)); do
        if health; then break; fi
        sleep 1
    done
    ((i < 30)) || die "启动失败，请查看 journalctl -u $web"
    if [[ $domain ]]; then
        systemctl enable --now "$proxy"
        sleep 2
        systemctl is-active --quiet "$proxy" || die "HTTPS 启动失败，请查看 journalctl -u $proxy"
    fi
    echo "$config" > "$base/installed"
    created=0
    summary
}

main "$@"
