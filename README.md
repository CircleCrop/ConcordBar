# ConcordBar

`ConcordBar` 是一个用于 macOS 菜单栏的代理工具。构建时会把代理内核 `FlClashCore` 打包进 `ConcordBar.app/Contents/Helpers/`，运行后不依赖本机安装 FlClash，也不常驻 Flutter 界面进程。

## 实测对比

以下数据在同一台 Apple Silicon Mac 上使用 `footprint` 和 `top` 测得。测量时 `FlClash` 和 `ConcordBar` 均处于 `direct` 模式，未接管系统代理；`Surge` 正在接管系统代理。

| 方案 | 常驻进程 | 内存占用 | 峰值内存 | 线程数 | 图形缓冲与 IOSurface |
| :--- | :--- | :---: | :---: | :---: | :--- |
| FlClash（已关闭主窗口） | `FlClash`、`FlClashCore` | 275–280 MB | 533 MB | 71 | 82 MB 图形缓冲 + 23 MB IOSurface |
| Surge Mac | `Surge` | 80 MB | 111 MB | 9 | 416 KB IOSurface |
| ConcordBar | `ConcordBar`、`FlClashCore` | 27 MB | 28 MB | 26 | 0 B |

## 独立运行与长期稳定性

- **独立应用打包**：`build.sh` 将 `FlClashCore` 复制到 `ConcordBar.app/Contents/Helpers/FlClashCore` 并完成本地签名。运行时按以下顺序查找内核：
  1. `ConcordBar.app/Contents/Helpers/FlClashCore`
  2. `~/.config/concord-bar/bin/FlClashCore`
  3. `/Applications/FlClash.app/Contents/MacOS/FlClashCore`
- **默认配置**：首次启动时，若 `~/.config/concord-bar/config.yaml` 不存在且本机没有 FlClash 配置，工具自动生成可直接运行的默认配置（`mixed-port: 7890`、`MATCH,DIRECT`）。
- **崩溃自愈**：内核异常退出后按指数退避持续重试（上限 300 秒）。系统从休眠唤醒或用户打开菜单时，会立即重置退避并尝试启动。
- **残留进程清理**：启动内核时写入 `~/.config/concord-bar/core.pid`。下次启动前检查并终止上一个残留的 `FlClashCore run` 进程，避免端口被占用。
- **日志轮转**：通过 `Pipe` 接收内核输出并写入 `~/.config/concord-bar/core.log`。超过 1 MiB 时轮转为 `core.log.1`，总大小不超过约 2 MiB。
- **系统代理保护**：系统代理查询与切换在后台执行，且每个系统命令带有超时限制。修改前的代理状态写入 `~/.config/concord-bar/proxy-state.json`（权限 `0600`），关闭代理或重启后退出时恢复原有设置。
- **并发与缓存控制**：`CoreClient` 使用 Swift `actor` 和 `URLSessionConfiguration.ephemeral`，关闭磁盘缓存、Cookie 和凭据缓存。菜单仅在打开时查询状态，并校验打开代际号以丢弃过期响应。
- **旧规则集清理**：导入或同步配置时，将外部 `rule-providers` 和 `proxy-providers` 文件复制到 `~/.config/concord-bar/providers/` 并改写为相对路径，同时删除不再引用的旧文件。

## 前提条件

- macOS 13.0 或更高版本（Apple Silicon）
- 构建环境需要 Swift 命令行工具（`swiftc`、`codesign`）
- 构建独立 `.app` 时，需要提供一个可执行的 `FlClashCore` 二进制文件（可通过 `CORE_BIN` 指定，或从本机已安装的 `/Applications/FlClash.app` 读取）。构建完成后，目标 Mac 不需要安装 FlClash。

## 构建与运行

1. 构建独立应用：

   ```bash
   ./build.sh
   ```

   如需指定内核二进制路径，运行：

   ```bash
   CORE_BIN=/path/to/FlClashCore ./build.sh
   ```

   构建产物位于 `build/ConcordBar.app`。

2. 启动应用：

   ```bash
   open build/ConcordBar.app
   ```

3. 如需开机自动启动，运行：

   ```bash
   ./install-launchagent.sh
   ```

   如需取消开机自动启动，运行：

   ```bash
   ./uninstall-launchagent.sh
   ```

## 菜单说明

- **状态 / 端口**：显示总内存占用、当前连接数和本地混合端口。
- **代理模式**：在`规则`、`全局`、`直连`之间切换。
- **系统代理**：开启或关闭当前默认网络服务的 HTTP、HTTPS 和 SOCKS 代理。
- **策略组**：按策略组切换当前节点。
- **复制代理环境变量**：复制 `https_proxy`、`http_proxy`、`all_proxy` 导出命令到剪贴板。
- **清除 DNS 缓存**：清除内核的 DNS 缓存和 Fake-IP 缓存。
- **断开全部连接**：断开内核当前维护的所有连接。
- **配置与内核**：导入配置文件、同步 FlClash 配置（仅在检测到 FlClash 配置时显示）、重载配置、重启内核、打开配置文件、打开 FlClash（仅在检测到 FlClash 应用时显示）。
- **退出**：退出菜单栏工具，停止代理内核，并恢复由本工具修改的系统代理设置。

## 限制

- 当前版本不包含订阅编辑、节点延迟测速、连接明细列表和日志查看窗口。
- 长期运行内存数据仍需在 `rule` 模式持续流量下继续观察（当前内核 watchdog 上限为 128 MiB）。
- 仓库不包含 `FlClashCore` 二进制文件。运行时配置、密钥、规则集缓存、PID 文件、代理状态备份和日志仅保存在 `~/.config/concord-bar/` 中，不会被提交到 Git。
