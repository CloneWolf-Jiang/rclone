#!/bin/sh
set -u

STATE_FILE="${STATE_FILE:-/state/alist_state}"
INTERVAL=10
UNHEALTHY_WAIT=30
MAX_RCLONE_RESTARTS=30
waited=0

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*"
}

identity() {
    docker inspect -f '{{if eq .State.Status "running"}}{{.Id}} {{.State.StartedAt}}{{end}}' "$1" 2>/dev/null
}

health() {
    docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null
}

save_state() {
    if ! printf '%s %s %s %s %s %s %s\n' \
        "$alist_id" "$alist_started" "$stage" "$rclone_id" "$rclone_started" "$attempts" "$own_restart" > "$STATE_FILE.tmp" ||
       ! mv -f "$STATE_FILE.tmp" "$STATE_FILE"; then
        log "错误：无法保存监控状态，停止操作"
        exit 1
    fi
}

if [ -e "$STATE_FILE" ]; then
    if ! read -r alist_id alist_started stage rclone_id rclone_started attempts own_restart < "$STATE_FILE" ||
       [ -z "$alist_id" ] || [ -z "$alist_started" ]; then
        log "错误：监控状态文件无效，停止操作"
        exit 1
    fi
    rclone_id="${rclone_id:--}"
    rclone_started="${rclone_started:--}"
    attempts="${attempts:-0}"
    own_restart="${own_restart:--}"
    case "$stage" in
        wait_rclone|restart_rclone|restarting_rclone|restart_jellyfin|exhausted|done) ;;
        *) log "错误：未知监控阶段：$stage"; exit 1 ;;
    esac
    case "$attempts" in
        0|[1-9]|[12][0-9]|30) ;;
        *) log "错误：无效的 rclone 重启次数：$attempts"; exit 1 ;;
    esac
    case "$own_restart" in
        -|own) ;;
        *) log "错误：无效的 rclone 重启状态：$own_restart"; exit 1 ;;
    esac
else
    alist_id=-
    alist_started=-
    stage=wait_rclone
    rclone_id=-
    rclone_started=-
    attempts=0
    own_restart=-
fi

while :; do
    alist_identity="$(identity alist)" || alist_identity=""
    case "$alist_identity" in
        *" "*) ;;
        *)
            log "Alist 未运行或 Docker 不可用，等待恢复"
            sleep "$INTERVAL"
            continue
            ;;
    esac
    current_alist_id="${alist_identity%% *}"
    current_alist_started="${alist_identity#* }"

    rclone_identity="$(identity rclone)" || rclone_identity=""
    case "$rclone_identity" in
        *" "*)
            current_rclone_id="${rclone_identity%% *}"
            current_rclone_started="${rclone_identity#* }"
            ;;
        *)
            current_rclone_id=-
            current_rclone_started=-
            ;;
    esac

    if [ "$alist_id" = - ]; then
        log "首次启动：等待 rclone 健康后重启 Jellyfin"
        alist_id="$current_alist_id"
        alist_started="$current_alist_started"
        rclone_id="$current_rclone_id"
        rclone_started="$current_rclone_started"
        save_state
    elif [ "$alist_id" != "$current_alist_id" ] || [ "$alist_started" != "$current_alist_started" ]; then
        log "检测到 Alist 重启或重建"
        alist_id="$current_alist_id"
        alist_started="$current_alist_started"
        rclone_id="$current_rclone_id"
        rclone_started="$current_rclone_started"
        attempts=0
        own_restart=-
        stage=restart_rclone
        waited=0
        save_state
    elif [ "$current_rclone_id" != - ]; then
        if [ "$rclone_id" = - ]; then
            rclone_id="$current_rclone_id"
            rclone_started="$current_rclone_started"
            if [ "$own_restart" = own ]; then
                own_restart=-
            elif [ "$attempts" -gt 0 ]; then
                log "检测到 rclone 重新运行"
                attempts=0
                stage=wait_rclone
                waited=0
            fi
            save_state
        elif [ "$rclone_id" != "$current_rclone_id" ] || [ "$rclone_started" != "$current_rclone_started" ]; then
            rclone_id="$current_rclone_id"
            rclone_started="$current_rclone_started"
            if [ "$own_restart" = own ]; then
                own_restart=-
                log "已检测到监控器触发的 rclone 重启"
            else
                log "检测到 rclone 重启或重建"
                attempts=0
                if [ "$stage" != restart_rclone ]; then
                    stage=wait_rclone
                fi
            fi
            waited=0
            save_state
        fi
    fi

    if [ "$stage" = restarting_rclone ]; then
        stage=wait_rclone
        waited=0
        save_state
    fi

    if [ "$stage" = done ]; then
        sleep "$INTERVAL"
        continue
    fi

    alist_health="$(health alist)" || alist_health=""
    if [ "$alist_health" != healthy ]; then
        log "等待 Alist 健康，当前状态：${alist_health:-不可用}"
        sleep "$INTERVAL"
        continue
    fi
    identity_check="$(identity alist)" || identity_check=""
    if [ "$identity_check" != "$alist_identity" ]; then
        log "Alist 状态已变化，重新检查"
        sleep "$INTERVAL"
        continue
    fi

    case "$stage" in
        restart_rclone)
            if [ "$attempts" -ge "$MAX_RCLONE_RESTARTS" ]; then
                log "rclone 已尝试重启 $MAX_RCLONE_RESTARTS 次，等待新的重启事件"
                stage=exhausted
                save_state
            else
                attempts=$((attempts + 1))
                own_restart=own
                stage=restarting_rclone
                save_state
                log "重启 rclone，第 $attempts 次"
                if docker restart rclone >/dev/null; then
                    restart_result=success
                else
                    restart_result=failed
                fi
                restart_identity="$(identity rclone)" || restart_identity=""
                case "$restart_identity" in
                    *" "*)
                        restart_id="${restart_identity%% *}"
                        restart_started="${restart_identity#* }"
                        if [ "$restart_id" != "$rclone_id" ] || [ "$restart_started" != "$rclone_started" ]; then
                            rclone_id="$restart_id"
                            rclone_started="$restart_started"
                            own_restart=-
                        fi
                        ;;
                esac
                if [ "$restart_result" = success ]; then
                    stage=wait_rclone
                    waited=0
                else
                    own_restart=-
                    if [ "$attempts" -ge "$MAX_RCLONE_RESTARTS" ]; then
                        log "错误：rclone 重启失败，已达到重试上限"
                        stage=exhausted
                    else
                        log "错误：rclone 重启失败，稍后重试"
                        stage=restart_rclone
                    fi
                fi
                save_state
            fi
            ;;
        wait_rclone)
            rclone_health="$(health rclone)" || rclone_health=""
            if [ "$rclone_health" = healthy ] && [ "$current_rclone_id" != - ] &&
               [ "$own_restart" != own ]; then
                log "rclone 挂载健康"
                stage=restart_jellyfin
                waited=0
                save_state
            else
                log "等待 rclone 挂载健康，当前状态：${rclone_health:-不可用}"
                if [ "$waited" -ge "$UNHEALTHY_WAIT" ]; then
                    if [ "$attempts" -ge "$MAX_RCLONE_RESTARTS" ]; then
                        log "rclone 已尝试重启 $MAX_RCLONE_RESTARTS 次，等待新的重启事件"
                        stage=exhausted
                    else
                        stage=restart_rclone
                    fi
                    waited=0
                    save_state
                    if [ "$stage" = restart_rclone ]; then
                        continue
                    fi
                fi
            fi
            ;;
        exhausted)
            rclone_health="$(health rclone)" || rclone_health=""
            if [ "$rclone_health" = healthy ] && [ "$current_rclone_id" != - ] &&
               [ "$own_restart" != own ]; then
                log "rclone 已自行恢复健康"
                stage=restart_jellyfin
                save_state
            fi
            ;;
        restart_jellyfin)
            rclone_health="$(health rclone)" || rclone_health=""
            if [ "$rclone_health" != healthy ] || [ "$current_rclone_id" = - ] ||
               [ "$own_restart" = own ]; then
                log "rclone 不再健康，继续等待"
                stage=wait_rclone
                waited=0
                save_state
            elif docker restart jellyfin >/dev/null &&
                 [ "$(docker inspect -f '{{.State.Status}}' jellyfin 2>/dev/null)" = running ]; then
                log "Jellyfin 已重启，级联操作完成"
                attempts=0
                stage=done
                save_state
            else
                log "错误：Jellyfin 重启失败，稍后重试"
            fi
            ;;
    esac
    sleep "$INTERVAL"
    if [ "$stage" = wait_rclone ]; then
        waited=$((waited + INTERVAL))
    fi
done
