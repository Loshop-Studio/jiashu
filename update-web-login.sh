#!/usr/bin/env bash
# Update an existing install.sh deployment to the December 2026 web login fix.
set -euo pipefail
umask 077

readonly base=/opt/jiashu-mobile
readonly unit=jiashu-mobile.service
readonly app="$base/wechat_server/app"
readonly revision=6cc237d407237c3a3655a4c98c3e0a2966249eec
readonly previous_zhongyu=d05933c6b3a6b354261cb1249dc7ab22e5ebd232edb325288bcf8badcb737d4d
files=(mobile.py zhongyu.py)
old=(f53760caa1cefe3aaf2260758b8426f0b3da466c6b6dcaa1e29f4839f119e47e 22809dc1878c7cf282fdae6a5434c34a9bc6dfedcf43e97f44b550ed02473323)
new=(7b9b520874c0a6be8de5a3ae17f27e9151989372efd5a4164546ca27a32bb6ac 6d67e42459619207d8988c7538e4dac51506193ec8ca10eac0db3231be542d5f)
stage='' backup='' port='' restore=0

die() { echo "家书更新失败：$*" >&2; exit 1; }

health() {
    local url="http://127.0.0.1:$port" code
    for ((attempt=0; attempt<20; attempt++)); do
        if systemctl is-active --quiet "$unit" &&
            curl -qfsS --noproxy '*' --max-time 2 "$url/" -o "$stage/index" 2>/dev/null &&
            cmp -s "$stage/index" "$base/uniapp/dist/build/h5/index.html" &&
            code=$(curl -qsS --noproxy '*' --max-time 2 -o /dev/null -w '%{http_code}' "$url/api/messages") &&
            [[ $code == 401 ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

finish() {
    local rc=$? name
    trap - EXIT
    if ((restore)); then
        echo '正在恢复更新前的服务文件。' >&2
        for name in "${files[@]}"; do
            if ! cp -p -- "$backup/$name" "$stage/$name" || ! mv -fT -- "$stage/$name" "$app/$name"; then
                echo "恢复失败，请检查备份 $backup" >&2
                exit 1
            fi
        done
        if systemctl restart "$unit" && health; then
            echo '已恢复更新前版本，网页和 API 检查通过。' >&2
        else
            echo "已恢复文件，请检查日志：journalctl -u $unit -n 50" >&2
        fi
    fi
    [[ -z $stage ]] || rm -rf -- "$stage"
    exit "$rc"
}

fetch() {
    local name=$1 hash=$2 owner
    for owner in Loshop-Studio nickfox395; do
        if curl -qfsSL --proto '=https' --proto-redir '=https' --retry 2 \
            --connect-timeout 10 --max-time 60 -o "$stage/$name" \
            "https://raw.githubusercontent.com/$owner/jiashu/$revision/wechat_server/app/$name"; then
            (cd "$stage"; echo "$hash  $name" | sha256sum -c -) || die "$name 校验失败"
            chmod 0644 "$stage/$name"
            return
        fi
    done
    die "两个仓库都无法下载 $name"
}

main() {
    ((EUID == 0)) || die '请在部署家书的服务器上用 sudo bash 运行'
    [[ -f $base/installed && -x $base/venv/bin/python &&
        $(systemctl show "$unit" -p WorkingDirectory --value) == "$base" ]] ||
        die '未找到原一键安装脚本创建的家书网页服务'
    local stamp i current changed=0
    IFS=: read -r stamp port _ < "$base/installed"
    [[ $stamp == ba80b9fb50a9e9870bd093b427ecd0b7ebb0f752006d830cfcd651e32c921c6b &&
        $port =~ ^[1-9][0-9]{3,4}$ ]] || die '安装版本或端口记录不匹配'
    exec 9>"$base/.update.lock"
    flock -n 9 || die '另一个更新正在运行'
    stage=$(mktemp -d "$base/.login-update.XXXXXXXX")
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for i in "${!files[@]}"; do
        local name=${files[i]}
        [[ -f $app/$name && ! -L $app/$name ]] || die "程序文件缺失或为符号链接：$name"
        current=$(sed 's/\r$//' "$app/$name" | sha256sum | cut -d' ' -f1)
        [[ $current == "${old[i]}" || $current == "${new[i]}" ||
            ( $name == zhongyu.py && $current == "$previous_zhongyu" ) ]] ||
            die "$name 含其他版本或本地修改，请先核对"
        if [[ $current != "${new[i]}" ]]; then changed=1; fi
    done
    if ((changed)); then
        for i in "${!files[@]}"; do fetch "${files[i]}" "${new[i]}"; done
        "$base/venv/bin/python" -I -m py_compile "$stage/mobile.py" "$stage/zhongyu.py"
        backup=$(mktemp -d "$base/login-backup.XXXXXXXX")
        for name in "${files[@]}"; do cp -p -- "$app/$name" "$backup/$name"; done
        echo "原文件已备份到 $backup"
        restore=1
        for name in "${files[@]}"; do mv -fT -- "$stage/$name" "$app/$name"; done
    fi
    systemctl restart "$unit"
    health || die "服务启动后未通过检查，请查看 journalctl -u $unit -n 50"
    restore=0
    echo '网页登录修复已生效。请刷新页面，再点「进入家书」。'
}

main "$@"
