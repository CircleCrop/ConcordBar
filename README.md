# ConcordBar

`ConcordBar` 是一个用于 macOS 菜单栏的轻量工具。它直接启动并管理 FlClash 内置的代理内核 `FlClashCore`，不常驻 FlClash 的 Flutter 界面进程。

## 实测对比

以下数据在同一台 Apple Silicon Mac 上使用 `footprint` 和 `top` 测得。测量时 `FlClash` 和 `ConcordBar` 均处于 `direct` 模式，未接管系统代理；`Surge` 正在接管系统代理。

| 方案 | 常驻进程 | 内存占用 | 峰值内存 | 线程数 | 图形缓冲与 IOSurface |
| :--- | :--- | :---: | :---: | :---: | :--- |
| FlClash（已关闭主窗口） | `FlClash`、`FlClashCore` | 275–280 MB | 533 MB | 71 | 82 MB 图形缓冲 + 23 MB IOSurface |
| Surge Mac | `Surge` | 80 MB | 111 MB | 9 | 416 KB IOSurface |
| ConcordBar | `ConcordBar`、`FlClashCore` | 27 MB | 28 MB | 26 | 0 B |

## 工作方式

- **菜单栏界面**：使用 AppKit `NSStatusItem`，设置 `LSUIElement = true`，不显示 Dock 图标，不创建后台窗口。
- **按需查询**：后台不运行定时器，也不保持 WebSocket 连接。仅在打开菜单时查询代理模式、策略组、连接数和内存占用。
- **HTTP 客户端**：使用 `URLSessionConfiguration.ephemeral`，关闭磁盘缓存、Cookie 和凭据缓存。
- **独立内核**：运行 `/Applications/FlClash.app/Contents/MacOS/FlClashCore run`，并传入 `--memory-watchdog` 和 `--memory-limit 134217728`（128 MiB）。
- **本地控制接口**：仅在 `127.0.0.1:9097` 启动 `external-controller`，并使用随机生成的 24 字节 `secret`。配置文件权限为 `0600`。
- **配置同步**：同步时读取 FlClash 的 `config.yaml`，写入 `~/.config/concord-bar/config.yaml`，不修改 FlClash 原有文件。
  - 将 `find-process-mode` 设为 `off`。
  - 将 `geo-auto-update` 设为 `false`。
  - 将 `profile.store-selected` 设为 `true`。
  - 将 `dns.cache-max-size` 设为 `1024`。
  - 将 `log-level` 设为 `warning`。
  - 将外部 `rule-providers` 和 `proxy-providers` 文件复制到 `~/.config/concord-bar/providers/`，并将路径改为相对路径（因为 `FlClashCore run` 拒绝加载 `-d` 目录外的文件）。
- **系统代理**：自动识别默认路由对应的网络服务。开启系统代理前保存原有设置，关闭代理或退出 `ConcordBar` 时恢复原有设置。

## 前提条件

- macOS 13.0 或更高版本（Apple Silicon）
- 已安装 FlClash（位于 `/Applications/FlClash.app`，需包含 `Contents/MacOS/FlClashCore`）
- 已安装 Swift 命令行工具（`swiftc`、`codesign`）

## 构建与运行

1. 构建应用：

   ```bash
   ./build.sh
   ```

   构建完成后，应用位于 `build/ConcordBar.app`。

2. 启动应用：

   ```bash
   open build/ConcordBar.app
   ```

   首次启动时，应用从 FlClash 同步配置并启动代理内核。

3. 如需开机自动启动，运行安装脚本：

   ```bash
   ./install-launchagent.sh
   ```

   如需取消开机自动启动，运行卸载脚本：

   ```bash
   ./uninstall-launchagent.sh
   ```

## 菜单说明

- **状态 / 端口**：显示 `ConcordBar` 与代理内核的总内存占用、当前连接数和本地混合端口。
- **代理模式**：在`规则`、`全局`、`直连`之间切换。
- **系统代理**：开启或关闭当前默认网络服务的 HTTP、HTTPS 和 SOCKS 代理。
- **策略组**：按策略组切换当前节点。
- **复制代理环境变量**：复制 `https_proxy`、`http_proxy`、`all_proxy` 导出命令到剪贴板。
- **清除 DNS 缓存**：清除内核的 DNS 缓存和 Fake-IP 缓存。
- **断开全部连接**：断开内核当前维护的所有连接。
- **配置与内核**：同步 FlClash 配置、重载配置（发送 `SIGHUP`）、重启内核、打开配置文件、打开 FlClash。
- **退出**：退出菜单栏工具，停止代理内核，并恢复由本工具修改的系统代理设置。

## 限制

- 当前版本不包含订阅编辑、节点延迟测速、连接明细列表和日志查看窗口。
- 如需修改订阅或高级规则，请打开 FlClash 修改后，在菜单中选择`配置与内核` → `同步 FlClash 配置`。
- 如果你的规则包含 `PROCESS-*`、`GEOIP` 或 `GEOSITE` 规则，请在同步后打开 `~/.config/concord-bar/config.yaml` 调整 `find-process-mode` 或 `geo-auto-update`。
- 运行时配置、密钥、规则集缓存和日志仅保存在 `~/.config/concord-bar/` 中，不会被提交到 Git。
