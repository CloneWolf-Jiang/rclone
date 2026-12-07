#!/bin/sh
set -eu

export MOUNT_DIR="${MOUNT_DIR:-/Alist}"

# 检查目录是否为绝对路径
case "$MOUNT_DIR" in
    /*) ;;
    *)
        echo "ERROR: MOUNT_DIR 必须是绝对路径"
        exit 1
        ;;
esac

# 检查是否存在
mkdir -p "$MOUNT_DIR"

MOUNT_DIR_CANONICAL="$(cd "$MOUNT_DIR" && pwd -P)"
export MOUNT_DIR_CANONICAL
if [ "$MOUNT_DIR_CANONICAL" = "/" ]; then
    echo "ERROR: MOUNT_DIR 不能是根目录"
    exit 1
fi

# 仅在明确允许时接受共享本地绑定挂载，并拒绝嵌套挂载。
if ! awk '
    BEGIN {
        path = ENVIRON["MOUNT_DIR_CANONICAL"]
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
        if ($5 != encoded && index(encoded, $5 "/") == 1 || $5 == "/") {
            if (length($5) > ancestor_length) {
                ancestor_length = length($5)
                ancestor_fs = fs
            }
            next
        }
        if ($5 != encoded) {
            print "ERROR: mount directory contains another mount; refusing cleanup" > "/dev/stderr"
            failed = 1
            next
        }
        count++
        shared = 0
        for (i = 6; i <= NF && $i != "-"; i++) {
            if ($i ~ /^shared:[0-9]+$/) shared = 1
        }
        if (ENVIRON["MOUNT_DIR_ALLOW_BIND"] != "1" || !shared ||
            (fs != "btrfs" && fs != "ext4" && fs != "xfs")) {
            print "ERROR: mount directory is already mounted; refusing cleanup" > "/dev/stderr"
            failed = 1
        }
    }
    END {
        if (count == 0 && ENVIRON["MOUNT_DIR_ALLOW_BIND"] == "1") {
            print "ERROR: expected shared bind mount is missing" > "/dev/stderr"
            failed = 1
        }
        if (count == 0 && ancestor_fs != "overlay" && ancestor_fs != "btrfs" &&
            ancestor_fs != "ext4" && ancestor_fs != "xfs" && ancestor_fs != "tmpfs") {
            print "ERROR: unsupported parent filesystem; refusing cleanup" > "/dev/stderr"
            failed = 1
        }
        if (count > 1 || failed) exit 1
    }
' /proc/self/mountinfo; then
    exit 1
fi

echo "清理挂载目录: $MOUNT_DIR"

# 清理目录，包括隐藏文件
find "$MOUNT_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +

echo "目录清理完成"

set --
if [ "${MOUNT_DIR_ALLOW_BIND:-}" = "1" ]; then
    set -- --allow-non-empty
fi

# 启动 rclone
exec rclone mount alist:/ "$MOUNT_DIR" \
    "$@" \
    --config=/config/rclone/rclone.conf \
    --allow-other \
    --vfs-cache-mode full \
    --cache-dir /cache \
    --buffer-size 16M \
    --vfs-read-ahead 256M \
    --vfs-cache-max-size 100G \
    --vfs-cache-min-free-space 20G \
    --vfs-cache-max-age 8h \
    --dir-cache-time 1h \
    --log-level INFO \
    --log-file /config/rclone/mount.log
