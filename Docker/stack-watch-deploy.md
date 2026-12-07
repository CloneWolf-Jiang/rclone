# Alist、rclone 和 Jellyfin 部署

## 风险和前提

- `start.sh` 每次启动 rclone 都会尝试删除挂载目标内所有本地内容，包括隐藏文件。挂载检查无法判断文件是否重要，也不能完全排除挂载变化的竞态。所选目录必须专用于挂载，且没有需要保留的文件。
- 可配置任意绝对路径，但禁止 `/` 和 `/volume数字` 卷根目录。路径不能含空白、`$`、`#`、引号、反斜杠、控制字符、符号链接、`.` 或 `..`；仅支持本地 Btrfs、ext4 和 XFS。脚本会检查 `/volume数字` 是否已挂载；其他路径对应的存储是否就绪，需要管理员自行确认。
- Docker 启动前检查失败时，只记录错误，**Docker 继续启动**。因此其他容器可以启动，但 rclone 和 Jellyfin 不保证可用。
- 这些配置基于用户提供的 DSM 7.3.2、systemd 219 和 `pkg-ContainerManager-dockerd.service` 信息，尚未在该群晖上验证。DSM 或 Container Manager 更新后需重新检查 drop-in 是否仍生效。
- `rclone-alist:latest` 镜像内需要有 `rclone`、`sh`、`awk` 和 FUSE 支持。`/volume2/docker/opt/rclone/config/rclone.conf` 中必须已有名为 `alist` 的远程配置。
- 监控容器拥有 Docker Socket，能够管理宿主机的所有容器。`network_mode: none` 并不能消除这一权限风险。

## 文件位置和单一变量

Container Manager 项目目录为 `/volume2/docker/docker-compose/Jellyfin`。将本目录的 `compose.yaml`、`mount.env.example`、`prepare-host-mount.sh`、`dockerd-shared.conf` 上传到该项目目录。将 `start.sh` 和 `restart-chain.sh` 上传到 `/volume1/docker/stack-watch`，并创建 `/volume1/docker/stack-watch/state`。

Compose 使用项目目录的 `.env` 读取 `ALIST_HOST_DIR`。systemd 启动前脚本则读取 `/etc/rclone-stack/mount.env`。项目 `.env` 必须是指向该文件的符号链接，才能共享同一配置：

```text
/volume2/docker/docker-compose/Jellyfin/.env
  -> /etc/rclone-stack/mount.env
```

配置内容示例：

```text
ALIST_HOST_DIR=/volume2/Alist
```

这里只允许一个 `ALIST_HOST_DIR=` 行，使用未加引号的路径。不要在此文件中放密码或其他变量。`/etc/rclone-stack` 及其文件必须由 root 管理，禁止非管理员写入；项目目录和 `.env` 链接也要防止非管理员替换。

Compose 所在进程的环境变量优先于 `.env`，可能导致路径不一致。不要在 Container Manager 项目或启动 Compose 的环境中另行设置 `ALIST_HOST_DIR`；必须通过 `docker compose config` 和实际容器挂载检查验证路径。Container Manager 是否按上述方式读取项目 `.env`，需要在目标 DSM 上验证。

## 安装 Docker 启动前检查

以下步骤需要 root。若任何目标文件或项目 `.env` 已存在，先备份并人工合并，不要直接覆盖。

1. 安装 root 管理的配置和脚本，并创建项目 `.env` 链接。下面的命令不会覆盖已有的配置目录或链接：

   ```sh
   (
       set -eu
       PROJECT=/volume2/docker/docker-compose/Jellyfin
       [ ! -e /etc/rclone-stack ] && [ ! -L /etc/rclone-stack ] || {
           echo "/etc/rclone-stack 已存在，请先检查" >&2
           exit 1
       }
       [ ! -e "$PROJECT/.env" ] && [ ! -L "$PROJECT/.env" ] || {
           echo "项目 .env 已存在，请先检查" >&2
           exit 1
       }
       mkdir -m 0755 /etc/rclone-stack
       cp "$PROJECT/mount.env.example" /etc/rclone-stack/mount.env
       cp "$PROJECT/prepare-host-mount.sh" /etc/rclone-stack/prepare-host-mount.sh
       chown root:root /etc/rclone-stack/mount.env /etc/rclone-stack/prepare-host-mount.sh
       chmod 0644 /etc/rclone-stack/mount.env
       chmod 0755 /etc/rclone-stack/prepare-host-mount.sh
       ln -s /etc/rclone-stack/mount.env "$PROJECT/.env"
   )
   ```

   如需修改挂载目录，以 root 编辑 `/etc/rclone-stack/mount.env`，不要替换项目中的 `.env` 链接。

2. 安装 systemd drop-in 并重新加载配置。下面的命令不会覆盖已有的同名 drop-in：

   ```sh
   (
       set -eu
       PROJECT=/volume2/docker/docker-compose/Jellyfin
       DROPIN=/etc/systemd/system/pkg-ContainerManager-dockerd.service.d
       mkdir -p "$DROPIN"
       [ ! -e "$DROPIN/rclone-stack.conf" ] && [ ! -L "$DROPIN/rclone-stack.conf" ] || {
           echo "同名 drop-in 已存在，请先检查" >&2
           exit 1
       }
       cp "$PROJECT/dockerd-shared.conf" "$DROPIN/rclone-stack.conf"
       chown root:root "$DROPIN/rclone-stack.conf"
       chmod 0644 "$DROPIN/rclone-stack.conf"
       systemctl daemon-reload
       systemctl cat pkg-ContainerManager-dockerd.service
   )
   ```

   不要修改 `/usr/local/lib/systemd/system/` 下的群晖原始服务文件。
   应能看到 `ExecStartPre=-/bin/sh /etc/rclone-stack/prepare-host-mount.sh /etc/rclone-stack/mount.env`。前缀 `-` 表示检查失败不会阻止 Docker 启动；错误仍会记录在 systemd 日志中。

启动前脚本会读取配置，必要时创建目录；对未挂载的目录执行自身绑定，对已有的本地挂载直接设置 `shared`。如果发现叠加挂载、FUSE、其他非本地文件系统、嵌套挂载或符号链接，会报错退出，不会清理文件或卸载挂载点。挂载状态仍可能在检查之后变化。

当前如果 rclone 的 FUSE 已经挂在目标路径上，脚本会拒绝处理。不要为测试而重复绑定、直接卸载或清理现有挂载。仅在安全停止相关业务并确认没有残留挂载后，才可手动测试：

```sh
/bin/sh /etc/rclone-stack/prepare-host-mount.sh /etc/rclone-stack/mount.env
```

## 启动和验证项目

迁移前保留原配置，并停止及移除原有的同名容器；不要删除其持久化数据、配置或缓存。该 Compose 使用 `create_host_path: false`，需要支持该选项的 Docker Compose 版本。

检查 `.env` 链接，并解析配置，确认 rclone 和 Jellyfin 的宿主机路径与 `/etc/rclone-stack/mount.env` 一致：

```sh
readlink /volume2/docker/docker-compose/Jellyfin/.env
docker compose -f /volume2/docker/docker-compose/Jellyfin/compose.yaml config
```

检查 Container Manager 项目使用的是同一个目录和配置，再通过项目启动服务。也可在验证安全后使用：

```sh
docker compose -f /volume2/docker/docker-compose/Jellyfin/compose.yaml up -d
docker compose -f /volume2/docker/docker-compose/Jellyfin/compose.yaml ps
docker logs --tail 100 restart-watcher
```

通过 `/proc/self/mountinfo` 检查共享属性；以下例子使用默认目录。`shared:数字` 出现在 `-` 之前代表该挂载是 shared：

```sh
awk '$5 == "/volume2/Alist" {print}' /proc/self/mountinfo
```

分别检查宿主机和 Jellyfin 中的内容，比较一个已知影片并实际播放。仅检查目录存在不足以证明内容或挂载一致。重启群晖后还需检查 systemd 日志、挂载状态及项目：

```sh
journalctl -u pkg-ContainerManager-dockerd.service -b --no-pager
docker logs --tail 100 restart-watcher
```

修改 `ALIST_HOST_DIR` 后，systemd 和 Compose 下次读取的是新值，但**已有容器的绑定挂载不会自动更新**。须先安全停止相关业务，确认新目标及旧挂载状态，确保新目标没有需要保留的本地文件，再准备新挂载并重新部署受影响的容器。不要在 FUSE 仍挂载时执行目录清理或重复绑定。

Alist 健康检查只验证 `https://nas.espiot.top:5244/` 可访问，不验证网盘或账号；证书校验能力取决于镜像内的 `wget`。rclone 健康检查每 10 秒执行，要求容器内存在 FUSE 挂载，且 `video/Music`、`video/Movies`、`video/TV` 可访问，不能单独证明宿主机已看到挂载。

监控器首次启动会等待 Alist 和已有 rclone 挂载健康，然后重启一次 Jellyfin。后续检测到 Alist 重启或重建时，会重启 rclone，等待其健康，再重启 Jellyfin；检测到 rclone 重启或重建时，只等待其健康并重启 Jellyfin。Alist 或 rclone 仅变为不健康而没有重启时，不会单独触发整条链路。

监控器每 10 秒检查一次；重启命令失败后间隔 10 秒重试。正在恢复的 rclone 如果持续不健康，等待 30 秒后尝试重新启动，最多由监控器重启 30 次；上限和恢复状态保存在状态目录。新的 Alist 或 rclone 重启事件会重置计数；监控器自己触发的重启不算新的外部事件。上限仅限制监控器，Docker 的 `restart: unless-stopped` 仍可能自行重启 rclone。每次 rclone 启动都会执行 `start.sh`，因此重复重启仍存在目录清理风险。

首次部署时，Compose 可能因为依赖不健康而没有启动监控器；Docker 守护进程重启时也不保证按 Compose 的 `depends_on` 顺序启动。监控器发生崩溃时可能重复执行尚未记录完成的重启。
