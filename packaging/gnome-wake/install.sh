#!/bin/bash
# Run as the desktop user, with sudo or pkexec for installation only.
set -euo pipefail
cd "$(dirname "$0")"
uid=$(id -u)
[[ $uid != 0 && -c /dev/uinput ]] || { echo 'Chạy bằng tài khoản desktop có thiết bị /dev/uinput.'; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc -Wall -Wextra -Werror -O2 muop-wake.c -o "$tmp/muop-wake"
sed "s/@UID@/$uid/g" muop-wake.socket > "$tmp/muop-wake.socket"
auth=(sudo)
if [[ ! -t 0 ]]; then auth=(pkexec --disable-internal-agent); fi
"${auth[@]}" /bin/bash -ec '
    install -Dm755 "$1/muop-wake" /usr/local/libexec/muop-wake
    install -m644 "$1/muop-wake.socket" "$2/muop-wake@.service" /etc/systemd/system/
    systemctl daemon-reload
    systemctl enable muop-wake.socket
    systemctl restart muop-wake.socket
' bash "$tmp" "$PWD"
echo '✓ Đã cài đặt dịch vụ uinput mở khóa màn hình (muop-wake.socket).'
