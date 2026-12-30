#!/usr/bin/env bash
# Run as the desktop user. Only opening the uinput device requires elevation.
set -euo pipefail
session=$(loginctl show-seat seat0 -p ActiveSession --value)
[[ -n $session && $(loginctl show-session "$session" -p User --value) == "$UID" && $UID != 0 ]]
display=(org.gnome.Mutter.DisplayConfig /org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig PowerSaveMode)
power() { busctl --user get-property "${display[@]}"; }
locked() {
    [[ $(loginctl show-session "$session" -p LockedHint --value) == yes &&
       $(busctl --user call org.gnome.ScreenSaver /org/gnome/ScreenSaver org.gnome.ScreenSaver GetActive) == 'b true' ]]
}
[[ $(power) == 'i 0' && $(loginctl show-session "$session" -p LockedHint --value) == no ]]
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc -Wall -Wextra -Werror "$(dirname "$0")/test-gnome-wake.c" -o "$tmp/probe"
auth=()
if [[ ! -w /dev/uinput ]]; then
    if [[ -t 0 ]]; then sudo -v; auth=(sudo -n); else auth=(pkexec --disable-internal-agent); fi
fi
coproc PROBE { "${auth[@]}" "$tmp/probe"; }
pid=$PROBE_PID
read -r -t 60 ready <&"${PROBE[0]}" && [[ $ready == READY ]] || { echo 'Không mở được uinput. Máy chưa bị khóa.'; exit 1; }
echo 'Đã tạo bàn phím thử. Đang khóa GNOME…'
trap 'busctl --user set-property "${display[@]}" i 0; rm -rf "$tmp"' EXIT
loginctl lock-session "$session"
for i in {1..50}; do locked && break; sleep .2; done
locked || exit 1
sleep 3
if [[ $(power) == 'i 0' ]]; then busctl --user set-property "${display[@]}" i 3; fi
sleep 2
echo "Trước Shift $(power)"
locked && [[ $(power) == 'i 3' ]] || exit 1
printf W >&"${PROBE[1]}"
wait "$pid"
for i in {1..30}; do [[ $(power) == 'i 0' ]] && break; sleep .2; done
echo "Sau Shift $(power)"
locked && [[ $(power) == 'i 0' ]] || exit 1
echo 'GNOME vẫn khóa, màn hình đã bật sau phím Shift.'
