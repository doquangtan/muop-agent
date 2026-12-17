#!/usr/bin/env bash
# Cài Mướp Agent theo lựa chọn: máy chủ (muop-agent-server), ứng dụng (muop-agent-ui), hoặc cả hai.
# Bắt buộc chọn ít nhất một. Gói đã cài nhưng KHÔNG được chọn sẽ bị gỡ (apt remove, giữ dữ liệu
# ~/.local/share/muop-agent). Đặt script cạnh các file .deb trong build/deb/.
#
# Dùng:
#   sudo ./install-muop-agent.sh                    # hỏi từng thành phần trong terminal
#   sudo ./install-muop-agent.sh --server           # chỉ máy chủ, không hỏi
#   sudo ./install-muop-agent.sh --ui               # chỉ ứng dụng
#   sudo ./install-muop-agent.sh --server --ui      # cả hai
#   ./install-muop-agent.sh --dry-run --server      # chỉ in các lệnh sẽ chạy, không đổi gì
set -euo pipefail
# Tham số gốc, giữ lại để chạy lại bằng sudo (vòng while bên dưới làm rỗng "$@")
ORIG_ARGS=("$@")

SERVER_PKG="muop-agent-server"
UI_PKG="muop-agent-ui"
# Gói gộp của các bản trước (server + ứng dụng trong một gói): luôn gỡ khi cài bản tách này
LEGACY_PKG="muop-agent"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"

want_server=0
want_ui=0
dry_run=0
asked_flags=0

usage() {
    sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --server) want_server=1; asked_flags=1 ;;
        --ui) want_ui=1; asked_flags=1 ;;
        --dry-run) dry_run=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Tham số không hợp lệ: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# Cần quyền root để apt cài/gỡ (dry-run thì không cần)
if [ "$dry_run" = 0 ] && [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Cần chạy bằng root (sudo)." >&2
        exit 1
    fi
    # Đã thử nâng quyền mà vẫn không phải root: dừng, tránh gọi sudo lặp vô hạn
    if [ -n "${MUOP_ELEVATED:-}" ]; then
        echo "Không lấy được quyền root qua sudo." >&2
        exit 1
    fi
    # Giữ nguyên tham số khi chạy lại bằng sudo. Gọi qua bash: file tải về không có quyền thực thi.
    exec sudo -- env MUOP_ELEVATED=1 bash "$0" "${ORIG_ARGS[@]}"
fi

# Chọn thành phần: nếu không truyền cờ thì hỏi, và không cho đi tiếp khi chưa chọn gì
if [ "$asked_flags" = 0 ]; then
    if [ ! -t 0 ]; then
        echo "Không có terminal tương tác: truyền --server và/hoặc --ui." >&2
        exit 2
    fi
    echo "Chọn thành phần cài đặt Mướp Agent (phải chọn ít nhất một):"
    while :; do
        read -r -p "  Cài máy chủ (muop-agent-server, dịch vụ nền cổng 8787 và bản web cổng 8788)? [y/n]: " ans
        case "$ans" in y|Y) want_server=1 ;; *) want_server=0 ;; esac
        read -r -p "  Cài ứng dụng (muop-agent-ui, giao diện Linux desktop)? [y/n]: " ans
        case "$ans" in y|Y) want_ui=1 ;; *) want_ui=0 ;; esac
        if [ "$want_server" = 0 ] && [ "$want_ui" = 0 ]; then
            echo "Chưa chọn thành phần nào. Chọn ít nhất một để tiếp tục." >&2
            continue
        fi
        break
    done
fi

if [ "$want_server" = 0 ] && [ "$want_ui" = 0 ]; then
    echo "Phải chọn ít nhất một thành phần: --server hoặc --ui." >&2
    exit 2
fi

# Gói .deb mới nhất có trong thư mục script (theo phiên bản)
find_deb() {
    local pkg="$1" found
    found="$(ls -1 "$HERE/${pkg}_"*"_${ARCH}.deb" 2>/dev/null | sort -V | tail -n1 || true)"
    printf '%s' "$found"
}

is_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

# Kế hoạch: gỡ trước (gói đã cài nhưng bỏ chọn, và gói gộp cũ "muop-agent"), rồi cài gói được chọn
remove_list=()
install_list=()
if is_installed "$LEGACY_PKG"; then
    remove_list+=("$LEGACY_PKG")
fi
for pair in "$SERVER_PKG:$want_server" "$UI_PKG:$want_ui"; do
    pkg="${pair%%:*}"
    selected="${pair##*:}"
    if [ "$selected" = 1 ]; then
        deb="$(find_deb "$pkg")"
        if [ -z "$deb" ]; then
            echo "Không tìm thấy ${pkg}_*_${ARCH}.deb cạnh script ($HERE)." >&2
            exit 1
        fi
        install_list+=("$deb")
    elif is_installed "$pkg"; then
        remove_list+=("$pkg")
    fi
done

echo "Kế hoạch:"
for pkg in "${remove_list[@]}"; do
    if [ "$pkg" = "$LEGACY_PKG" ]; then
        echo "  - Gỡ bản gộp cũ $pkg (được thay bằng hai gói mới; dữ liệu ~/.local/share/muop-agent được giữ)"
    else
        echo "  - Gỡ $pkg (đã cài nhưng không được chọn; dữ liệu ~/.local/share/muop-agent được giữ)"
    fi
done
for deb in "${install_list[@]}"; do
    echo "  - Cài $(basename "$deb")"
done
if [ "${#remove_list[@]}" = 0 ] && [ "${#install_list[@]}" = 0 ]; then
    echo "  (không có thay đổi)"
    exit 0
fi

# Hỏi xác nhận lần cuối khi chạy tương tác (có gỡ gói thì luôn hỏi)
if [ "$asked_flags" = 0 ] || [ "${#remove_list[@]}" -gt 0 ]; then
    if [ "$dry_run" = 0 ] && [ -t 0 ]; then
        read -r -p "Tiếp tục? [y/N]: " go
        case "$go" in y|Y) ;; *) echo "Đã hủy."; exit 0 ;; esac
    fi
fi

run() {
    if [ "$dry_run" = 1 ]; then
        printf '[dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

export DEBIAN_FRONTEND=noninteractive
for pkg in "${remove_list[@]}"; do
    run apt-get remove -y "$pkg"
done
for deb in "${install_list[@]}"; do
    run apt-get install -y "$deb"
done

if [ "$dry_run" = 0 ]; then
    echo "✅ Xong."
    if [ "$want_server" = 1 ]; then
        echo "   Máy chủ chạy qua systemd --user (đăng nhập lại nếu chưa thấy biểu tượng khay)."
    fi
fi
