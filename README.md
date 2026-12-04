# FRPS Docker 一键部署脚本（仿宝塔风格）

不想安装宝塔面板，但喜欢宝塔 Docker 应用商店里 **FRPS 固定端口 + 凭证集中管理** 的体验？这个脚本基于纯 Docker Compose 复刻了同款体验，轻量干净、开箱即用。

## 特性

- **零宝塔依赖**：自动检测并安装 Docker / Docker Compose，所有配置集中在 `/opt/frps`
- **固定端口方案**（交互时直接回车采用默认值，也可自定义）：
  - `7000`：客户端通信端口（`bindPort` + `kcpBindPort`）
  - `7500`：Web 管理后台端口（`webServer.port`）
  - `8080` / `8443`：HTTP / HTTPS 虚拟主机穿透端口（填 `0` 可关闭）
  - `10000-60000`：允许映射的端口段（`allowPorts`，可自定义或填 `none` 不限制）
  - 支持 `host`（默认推荐）与 `bridge`（固定端口映射）两种网络模式
- **宝塔风格凭证管理**：
  - 自动生成高强度面板密码（16 位）与通信 `auth.token`（32 位），或指定**固定凭证**（换机重装直接复用旧客户端配置）
  - 凭证持久化保存到 `/opt/frps/credentials.txt` 和 `/opt/frps/.env`（权限 `600`）
  - 部署完成后自动输出凭证卡片和可直接复制的客户端 `frpc.toml` 对接模板
- **运维友好**：自动放行本地防火墙（UFW / firewalld），并注册 `frps-ctl` 快捷管理菜单

---

## 快速开始

### 1. 交互式一键安装（推荐）

```bash
curl -fsSL https://raw.githubusercontent.com/chen461365570/frps-docker/main/frps-docker.sh -o frps-docker.sh && sudo bash frps-docker.sh
```

进入菜单后选 `1`，一路回车即可按默认固定端口部署并自动生成凭证。

### 2. 免交互全自动部署（固定端口 + 固定凭证）

适合多台 VPS 或重装系统后一键恢复同一套端口和凭证，无需修改内网 `frpc` 客户端：

```bash
curl -fsSL https://raw.githubusercontent.com/chen461365570/frps-docker/main/frps-docker.sh -o frps-docker.sh && \
sudo FRPS_BIND_PORT=7000 \
     FRPS_DASHBOARD_PORT=7500 \
     FRPS_HTTP_PORT=8080 \
     FRPS_HTTPS_PORT=8443 \
     FRPS_USER=admin \
     FRPS_PWD='你的固定面板密码' \
     FRPS_TOKEN='你的固定Token凭证' \
     bash frps-docker.sh -y
```

### 3. 安装后的日常管理

脚本会自动安装快捷命令 `frps-ctl` 到 `/usr/local/bin/frps-ctl`：

```bash
sudo frps-ctl          # 打开交互管理菜单
sudo frps-ctl info     # 查看凭证与客户端 frpc.toml 示例
sudo frps-ctl restart  # 重启 FRPS 容器
sudo frps-ctl logs     # 查看实时日志
sudo frps-ctl update   # 拉取最新镜像并重建
```

---

## 支持的环境变量

| 变量名 | 默认值 | 说明 |
| --- | --- | --- |
| `FRPS_DIR` | `/opt/frps` | 配置与凭证存放目录 |
| `FRPS_IMAGE` | `snowdreamtech/frps:latest` | Docker 镜像地址 |
| `FRPS_BIND_PORT` | `7000` | 客户端通信端口（TCP + UDP KCP） |
| `FRPS_DASHBOARD_PORT` | `7500` | Web 管理后台端口 |
| `FRPS_HTTP_PORT` | `8080` | HTTP 穿透端口（`0` 表示关闭） |
| `FRPS_HTTPS_PORT` | `8443` | HTTPS 穿透端口（`0` 表示关闭） |
| `FRPS_ALLOW_PORTS` | `10000-60000` | 允许客户端绑定的端口范围 |
| `FRPS_NET_MODE` | `host` | 容器网络模式（`host` 或 `bridge`） |
| `FRPS_USER` | `admin` | Web 后台登录账号 |
| `FRPS_PWD` | 自动生成 16 位 | Web 后台登录密码 |
| `FRPS_TOKEN` | 自动生成 32 位 | 客户端连接认证 `auth.token` |

## 注意事项

- 若使用阿里云、腾讯云、华为云、AWS 等云服务器，请务必在云厂商控制台的**安全组**中放行对应端口（默认 `7000`、`7500` 以及你的穿透端口）。
- 配置文件采用新版 FRP TOML 语法（兼容 FRP v0.52+ / v0.6x）。
