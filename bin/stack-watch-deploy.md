# Alist、rclone 和 Jellyfin 级联重启

## 部署前检查

- 使用已有的 `rclone-alist:latest` 镜像，镜像内需要有 `rclone`、`sh`、`awk` 和 FUSE 支持。
- `/volume2/docker/opt/rclone/config/rclone.conf` 中必须已有名为 `alist` 的远程配置，且容器内可访问其 API 地址。
- 将宿主机 `/volume2/Alist` 预先配置为共享绑定挂载，并确认其传播属性为 `shared`。不要对已有挂载重复执行绑定挂载。检查可使用：

  ```sh
  findmnt -T /volume2/Alist -o TARGET,FSTYPE,PROPAGATION
  ```

- **每次启动 rclone 都会尝试删除挂载目标内所有本地内容，包括隐藏文件。** 本地目录检查不能完全排除挂载变化的竞态，也不能判断文件是否重要。确认目录专用于挂载且没有需要保留的文件；自动重试也可能再次执行清理。
- Alist 健康检查会从 Alist 容器访问 `https://nas.espiot.top:5244/`，需要 DNS、网络、端口、TLS 连接和 HTTP 响应正常；它只验证地址可访问，并不验证网盘、账号或服务身份。证书校验能力取决于镜像内的 `wget`。
- rclone 健康检查要求容器内存在 FUSE 挂载，且 `video/Music`、`video/Movies`、`video/TV` 三个目录都可访问。还需单独确认宿主机也能看到该挂载。
- 监控容器拥有 Docker Socket，能够管理宿主机的所有容器。`network_mode: none` 并不能消除这一权限风险。

## 文件与启动

把本目录的三个文件复制到群晖，保持 LF 换行：

```text
/volume1/docker/stack-watch/compose.yaml
/volume1/docker/stack-watch/start.sh
/volume1/docker/stack-watch/restart-chain.sh
```

创建状态目录：

```sh
mkdir -p /volume1/docker/stack-watch/state
```

三个服务需要由同一个 Compose 项目管理。迁移前保留原配置，并停止及移除原有的同名容器；不要删除其持久化数据、配置或缓存。该 Compose 使用 `create_host_path: false`，需要支持该选项的 Docker Compose 版本。

```sh
docker compose -f /volume1/docker/stack-watch/compose.yaml config -q
docker compose -f /volume1/docker/stack-watch/compose.yaml up -d
docker compose -f /volume1/docker/stack-watch/compose.yaml ps
docker logs --tail 100 restart-watcher
```

首次运行监控器时，它会等待 Alist 和已有 rclone 挂载健康，然后重启一次 Jellyfin 以刷新绑定；不主动重启 rclone，除非等待挂载超时。后续检测到 Alist 容器重启或重建时，会依次重启 rclone、等待挂载健康，再重启 Jellyfin。失败会重试；操作过程中的状态保存在 `state` 目录，崩溃时可能重复执行尚未记录完成的重启。

在群晖宿主机和 Jellyfin 容器中分别确认目录内容可见且一致：

```sh
ls -ld /volume2/Alist/video/Music /volume2/Alist/video/Movies /volume2/Alist/video/TV
docker exec jellyfin ls -ld /Alist/Music /Alist/Movies /Alist/TV
```

仅检查目录存在不足以证明内容或挂载一致，还应比较一个已知影片并实际播放。确认清理风险、没有重要写入任务后，再手动重启 Alist 测试整条链路，查看监控日志并再次验证内容。

Docker 守护进程重启时不保证按 Compose 的 `depends_on` 顺序启动；主机重启后应检查共享挂载、健康状态和 Jellyfin 的实际内容。该监控器只响应 Alist 容器启动时间或容器 ID 的变化，不会仅因 Alist 服务不健康、rclone 自行重启或挂载异常而自动触发整条链路。
