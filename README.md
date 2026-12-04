# FRPS 原生 systemd 部署脚本

在使用 systemd 的 Linux 主机上安装官方 FRP 服务端。脚本从 fatedier/frp 的 GitHub Release 获取当前架构的二进制，按同一版本的 SHA-256 清单校验，然后注册并启用 `frps.service`。脚本保留历史文件名 `frps-docker.sh`。

## 安装

在本仓库目录执行以下命令。交互菜单选 1 安装，端口和凭证可使用默认值。

```bash
sudo bash ./frps-docker.sh
```

免交互安装可以固定版本和端口。首次安装时自动生成 16 位面板密码和 32 位客户端 Token。

```bash
sudo FRPS_VERSION=0.72.0 FRPS_HTTP_PORT=8081 bash ./frps-docker.sh -y
```

| 首次安装参数 | 默认值 | 用途 |
| --- | --- | --- |
| `FRPS_DIR` | `/opt/frps` | FRPS 专用目录，存放二进制、配置和凭证 |
| `FRPS_VERSION` | 最新稳定版 | 固定安装或更新的发布版本 |
| `FRPS_BIND_PORT` | `7000` | 客户端 TCP / KCP（UDP） |
| `FRPS_DASHBOARD_PORT` | `7500` | Web 管理面板 |
| `FRPS_HTTP_PORT`、`FRPS_HTTPS_PORT` | `8080`、`8443` | HTTP / HTTPS 穿透，单项填 0 可关闭 |
| `FRPS_ALLOW_PORTS` | `10000-60000` | 映射端口范围，支持单端口，填 `none` 取消限制 |
| `FRPS_USER` | `admin` | 面板账号 |
| `FRPS_PWD`、`FRPS_TOKEN` | 自动生成 | 面板密码与客户端 Token |

支持 x86_64、ARM64、ARMv7 和 32 位 x86，目标版本须提供对应的发布包及校验清单。主机需提供 Bash、curl、tar、sha256sum、flock 和 systemd。脚本沿用原有的 UFW / firewalld 放行逻辑；云防火墙规则需在云平台配置。

## 日常管理

```bash
sudo frps-ctl                  # 打开管理菜单，可修改端口或重置凭证
sudo frps-ctl info             # 查看面板凭证、Token 和客户端配置示例
sudo frps-ctl status           # 查看 systemd 服务状态
sudo frps-ctl restart          # 重启服务，也支持 start、stop
sudo frps-ctl logs             # 跟踪 journald 日志
sudo frps-ctl update           # 校验并更新到最新稳定版，沿用现有 TOML
sudo FRPS_VERSION=0.72.0 frps-ctl update
```

配置位于专用目录的 `frps.toml`，管理参数和凭证分别位于 `.env` 与 `credentials.txt`，三者权限均为 600。菜单修改参数或重置凭证时会重新生成 TOML。程序、配置或服务启动校验失败时，脚本会尝试恢复原生服务的原文件与运行状态。

## 从旧容器版迁移

1. 备份原配置目录和 `/usr/local/bin/frps-ctl`，记录容器重启策略与 FRP 版本。
2. 确认维护窗口，将旧容器的重启策略改为 `no`，停止该容器以释放端口。
3. 在原配置目录含有配套 `.env` 和 `frps.toml` 时，使用上面的免交互命令并指定旧服务的 FRP 版本。脚本沿用现有 TOML 和凭证，自定义目录通过 `FRPS_DIR` 指定。
4. 用原客户端验证登录和转发。若迁移失败，可停止原生服务、恢复备份与旧容器的重启策略，再启动旧容器。Docker 本身是否停用由管理员按其他容器的使用情况决定。
