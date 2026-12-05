#!/usr/bin/env bash
# Run without sudo. The only network path is replaced with an intentionally invalid archive.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cat > "$tmp/curl" <<'EOF'
#!/bin/bash
while (($#)); do
    if [[ $1 == -o ]]; then echo bad > "$2"; exit 0; fi
    shift
done
exit 1
EOF
chmod +x "$tmp/curl"
export PATH="$tmp:$PATH"
reject() {
    if bash install.sh --check "$@" > "$tmp/output" 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}
bash -n install.sh
bash install.sh --help >/dev/null
for port in 80 1023 65536 08000 '8000;id'; do
    reject --port "$port"
    grep -q '端口范围' "$tmp/output"
done
for domain in localhost 127.0.0.1 'http://abc.org' '-a.org' 'a..org' $'a.org\nfoo'; do
    reject --domain "$domain"
    grep -q '完整域名' "$tmp/output"
done
reject --domain letters.example.com
grep -q '示例域名' "$tmp/output"
reject --port 8001 --domain letters.github.io
grep -q 'SHA-256 不符' "$tmp/output"
echo 'install.sh checks passed'
