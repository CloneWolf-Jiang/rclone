#!/bin/sh
set -u

STATE_FILE="${STATE_FILE:-/state/alist_state}"
WAIT_LIMIT=600
INTERVAL=5
RETRY_DELAY=30
waited=0

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*"
}

alist_identity() {
    docker inspect -f '{{if eq .State.Status "running"}}{{.Id}} {{.State.StartedAt}}{{end}}' alist 2>/dev/null
}

health() {
    docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null
}

save_state() {
    if ! printf '%s %s %s\n' "$current_id" "$current_started" "$1" > "$STATE_FILE.tmp" ||
       ! mv -f "$STATE_FILE.tmp" "$STATE_FILE"; then
        log "ERROR: 无法保存监控状态，停止操作"
        exit 1
    fi
    stage="$1"
    waited=0
}

while :; do
    identity="$(alist_identity)" || identity=""
    if [ -z "$identity" ]; then
        log "Alist 未运行或 Docker 不可用，等待恢复"
        sleep "$RETRY_DELAY"
        continue
    fi
    current_id="${identity%% *}"
    current_started="${identity#* }"
    if [ "$current_id" = "$current_started" ]; then
        log "ERROR: 无法读取 Alist 启动时间"
        sleep "$RETRY_DELAY"
        continue
    fi

    if [ -e "$STATE_FILE" ]; then
        if ! read -r saved_id saved_started stage < "$STATE_FILE" ||
           [ -z "$saved_id" ] || [ -z "$saved_started" ]; then
            log "ERROR: 监控状态文件无效，停止操作"
            exit 1
        fi
        case "$stage" in
            wait_rclone|restart_rclone|restart_jellyfin|done) ;;
            *)
                log "ERROR: 未知监控阶段，停止操作: $stage"
                exit 1
                ;;
        esac
        if [ "$current_id" != "$saved_id" ] || [ "$current_started" != "$saved_started" ]; then
            log "检测到 Alist 重启或重建，等待其健康后重启 rclone"
            save_state restart_rclone
        fi
    else
        log "首次启动：等待现有 rclone 挂载，再重启 Jellyfin 以刷新绑定"
        save_state wait_rclone
    fi

    if [ "$stage" = done ]; then
        sleep "$INTERVAL"
        continue
    fi

    alist_health="$(health alist)" || alist_health=""
    if [ "$alist_health" != healthy ]; then
        log "等待 Alist 健康，当前状态: ${alist_health:-不可用}"
        sleep "$RETRY_DELAY"
        continue
    fi
    identity_check="$(alist_identity)" || identity_check=""
    if [ "$identity_check" != "$identity" ]; then
        log "Alist 状态已变化，重新检查"
        sleep "$INTERVAL"
        continue
    fi

    case "$stage" in
        restart_rclone)
            log "重启 rclone"
            if docker restart rclone >/dev/null; then
                save_state wait_rclone
            else
                log "ERROR: rclone 重启失败，将重试"
                sleep "$RETRY_DELAY"
            fi
            ;;
        wait_rclone)
            rclone_health="$(health rclone)" || rclone_health=""
            if [ "$rclone_health" = healthy ]; then
                log "rclone 挂载健康"
                save_state restart_jellyfin
            else
                log "等待 rclone 挂载健康，当前状态: ${rclone_health:-不可用}"
                sleep "$RETRY_DELAY"
                waited=$((waited + RETRY_DELAY))
                if [ "$waited" -ge "$WAIT_LIMIT" ]; then
                    log "rclone 等待超时，将重新尝试重启"
                    save_state restart_rclone
                fi
            fi
            ;;
        restart_jellyfin)
            rclone_health="$(health rclone)" || rclone_health=""
            if [ "$rclone_health" != healthy ]; then
                log "rclone 不再健康，继续等待"
                save_state wait_rclone
            elif docker restart jellyfin >/dev/null &&
                 [ "$(docker inspect -f '{{.State.Status}}' jellyfin 2>/dev/null)" = running ]; then
                log "Jellyfin 已重启，级联操作完成"
                save_state done
            else
                log "ERROR: Jellyfin 重启失败，将重试"
                sleep "$RETRY_DELAY"
            fi
            ;;
    esac
done
