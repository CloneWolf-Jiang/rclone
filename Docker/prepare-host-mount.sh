#!/bin/sh
set -eu

fail() {
    echo "错误：$*" >&2
    exit 1
}

[ "$#" -eq 1 ] || fail "请提供一个环境配置文件"
[ -r "$1" ] || fail "无法读取环境配置文件：$1"

if ! ALIST_HOST_DIR="$(awk '
    /^ALIST_HOST_DIR=/ {
        count++
        value = substr($0, length("ALIST_HOST_DIR=") + 1)
    }
    END {
        if (count != 1 || value == "") exit 1
        print value
    }
' "$1")"; then
    fail "环境配置文件必须包含且仅包含一个非空的 ALIST_HOST_DIR"
fi

case "$ALIST_HOST_DIR" in
    /*) ;;
    *) fail "ALIST_HOST_DIR 必须是绝对路径" ;;
esac
case "$ALIST_HOST_DIR" in
    /|*/|*//*|*/.|*/..|*/./*|*/../*)
        fail "ALIST_HOST_DIR 必须是规范的非根目录路径"
        ;;
esac
case "$ALIST_HOST_DIR" in
    *'$'*|*'#'*|*'"'*|*"'"*|*\\*|*" "*|*"	"*)
        fail "ALIST_HOST_DIR 包含共享环境配置文件不支持的字符"
        ;;
esac
if printf '%s' "$ALIST_HOST_DIR" | LC_ALL=C grep -q '[[:cntrl:]]'; then
    fail "ALIST_HOST_DIR 包含控制字符"
fi
volume_part="${ALIST_HOST_DIR#/}"
volume_part="${volume_part%%/*}"
case "$volume_part" in
    volume*)
        volume_number="${volume_part#volume}"
        case "$volume_number" in
            *[!0-9]*|"") ;;
            *)
                [ "$ALIST_HOST_DIR" != "/$volume_part" ] ||
                    fail "ALIST_HOST_DIR 不能是存储卷的根目录"
                if ! awk -v path="/$volume_part" '
                    $5 == path {
                        count++
                        for (i = 6; i <= NF && $i != "-"; i++) {}
                        fs = $(i + 1)
                    }
                    END {
                        if (count != 1 || (fs != "btrfs" && fs != "ext4" && fs != "xfs")) exit 1
                    }
                ' /proc/self/mountinfo; then
                    fail "存储卷未挂载或使用了不支持的本地文件系统：/$volume_part"
                fi
                ;;
        esac
        ;;
esac
export ALIST_HOST_DIR

inspect_mounts() {
    awk '
        BEGIN {
            path = ENVIRON["ALIST_HOST_DIR"]
            for (i = 1; i <= length(path); i++) {
                c = substr(path, i, 1)
                if (c == "\\") encoded = encoded "\\134"
                else if (c == " ") encoded = encoded "\\040"
                else if (c == "\t") encoded = encoded "\\011"
                else if (c == "\n") encoded = encoded "\\012"
                else encoded = encoded c
            }
        }
        $5 == "/" || $5 == encoded || index($5, encoded "/") == 1 ||
            index(encoded, $5 "/") == 1 {
            for (i = 6; i <= NF && $i != "-"; i++) {}
            fs = $(i + 1)
            if ($5 == encoded) {
                count++
                target_fs = fs
                for (j = 6; j < i; j++)
                    if ($j ~ /^shared:[0-9]+$/) shared = 1
            } else if (index($5, encoded "/") == 1) {
                nested = 1
            } else if (length($5) > ancestor_length) {
                ancestor_length = length($5)
                ancestor_fs = fs
            }
        }
        END {
            if (nested || count > 1) exit 1
            fs = count ? target_fs : ancestor_fs
            if (fs != "btrfs" && fs != "ext4" && fs != "xfs") exit 1
            if (!count) print "bind"
            else if (shared) print "ready"
            else print "share"
        }
    ' /proc/self/mountinfo
}

if ! state="$(inspect_mounts)"; then
    fail "挂载点不受支持，或存在叠加、嵌套挂载：$ALIST_HOST_DIR"
fi

existing="$ALIST_HOST_DIR"
while [ ! -e "$existing" ] && [ ! -L "$existing" ]; do
    existing="${existing%/*}"
    [ -n "$existing" ] || existing=/
done
[ -d "$existing" ] && [ ! -L "$existing" ] ||
    fail "已存在的路径不是实际目录：$existing"
physical="$(cd "$existing" && pwd -P)"
[ "$physical" = "$existing" ] ||
    fail "ALIST_HOST_DIR 中不允许使用符号链接"

if [ ! -d "$ALIST_HOST_DIR" ]; then
    mkdir -p -- "$ALIST_HOST_DIR" ||
        fail "无法创建目录：$ALIST_HOST_DIR"
fi

if ! current_state="$(inspect_mounts)" || [ "$current_state" != "$state" ]; then
    fail "准备目录时挂载状态发生变化：$ALIST_HOST_DIR"
fi

if [ "$state" = bind ]; then
    mount --bind "$ALIST_HOST_DIR" "$ALIST_HOST_DIR" ||
        fail "无法执行绑定挂载：$ALIST_HOST_DIR"
fi

if [ "$state" != ready ]; then
    mount --make-shared "$ALIST_HOST_DIR" ||
        fail "无法将挂载点设置为 shared：$ALIST_HOST_DIR"
fi

if ! state="$(inspect_mounts)" || [ "$state" != ready ]; then
    fail "shared 挂载验证失败：$ALIST_HOST_DIR"
fi
echo "shared 挂载已就绪：$ALIST_HOST_DIR"
