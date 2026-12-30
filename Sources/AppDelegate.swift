import AppKit
import Darwin
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let supervisor = CoreSupervisor()
    private let proxyManager = SystemProxyManager()
    private var client: CoreClient!
    private var config = CoreConfig()
    private var snapshot = CoreSnapshot()
    private var isRefreshing = false
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if !ConfigManager.hasConfig() {
            do {
                config = try ConfigManager.syncFromFlClash()
            } catch {
                // Keep default config; user can sync from menu.
            }
        } else if let loaded = try? ConfigManager.loadConfig() {
            config = loaded
        }

        client = CoreClient(
            controllerAddress: config.controllerAddress,
            secret: config.secret
        )

        setupStatusItem()
        setupSignalHandlers()

        supervisor.onStateChange = { [weak self] in
            self?.updateStatusIcon()
        }
        supervisor.start()
        rebuildMenu(loading: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        proxyManager.restoreIfManaged()
        supervisor.stop(synchronous: true)
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName = supervisor.isRunning ? "network" : "network.slash"
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ConcordBar")
        img?.isTemplate = true
        button.image = img
        button.toolTip = supervisor.isRunning
            ? "ConcordBar (Core PID \(supervisor.pid ?? 0))"
            : "ConcordBar (Stopped)"
    }

    private func setupSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.quitApp()
            }
            src.resume()
            signalSources.append(src)
        }
    }

    // Zero background polling: refresh only when the user actually opens the menu.
    func menuWillOpen(_ menu: NSMenu) {
        guard !isRefreshing else { return }
        isRefreshing = true
        rebuildMenu(loading: true)

        let corePID = supervisor.pid
        Task { [weak self] in
            guard let self else { return }
            let snap = await self.client.fetchSnapshot(corePID: corePID)
            await MainActor.run {
                self.snapshot = snap
                self.isRefreshing = false
                self.rebuildMenu(loading: false)
            }
        }
    }

    private func rebuildMenu(loading: Bool) {
        menu.removeAllItems()

        let barMB = CoreClient.physFootprintMB(pid: getpid())
        let coreMB = supervisor.pid.map { CoreClient.physFootprintMB(pid: $0) } ?? 0
        let totalMB = barMB + coreMB

        let headerTitle: String
        if !supervisor.isRunning {
            headerTitle = "Concord 内核已停止"
        } else if loading {
            headerTitle = String(format: "内存 %.1f MB (Bar %.1f + Core %.1f) · 刷新中…", totalMB, barMB, coreMB)
        } else {
            headerTitle = String(
                format: "内存 %.1f MB (Bar %.1f + Core %.1f) · %d 连接",
                totalMB, barMB, coreMB, snapshot.activeConnections
            )
        }
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let portItem = NSMenuItem(
            title: "混合端口: 127.0.0.1:\(config.mixedPort) · 控制: \(config.controllerAddress)",
            action: nil,
            keyEquivalent: ""
        )
        portItem.isEnabled = false
        menu.addItem(portItem)

        menu.addItem(.separator())

        // Mode submenu
        let modeItem = NSMenuItem(title: "出站模式", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for (value, label) in [("rule", "规则 (Rule)"), ("global", "全局 (Global)"), ("direct", "直连 (Direct)")] {
            let item = NSMenuItem(title: label, action: #selector(handleSelectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = (snapshot.mode == value) ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        // System proxy toggle
        let serviceLabel = proxyManager.activeServiceName() ?? "未检测到"
        let isProxyOn = proxyManager.isPointingTo(port: config.mixedPort)
        let proxyItem = NSMenuItem(
            title: "系统代理 (\(serviceLabel))",
            action: #selector(handleToggleSystemProxy),
            keyEquivalent: ""
        )
        proxyItem.target = self
        proxyItem.state = isProxyOn ? .on : .off
        menu.addItem(proxyItem)

        menu.addItem(.separator())

        // Proxy groups
        if !snapshot.groups.isEmpty {
            for group in snapshot.groups {
                let gItem = NSMenuItem(title: "\(group.name): \(group.now)", action: nil, keyEquivalent: "")
                let gMenu = NSMenu()
                for node in group.all {
                    let nItem = NSMenuItem(title: node, action: #selector(handleSelectNode(_:)), keyEquivalent: "")
                    nItem.target = self
                    nItem.representedObject = [group.name, node]
                    nItem.state = (node == group.now) ? .on : .off
                    gMenu.addItem(nItem)
                }
                gItem.submenu = gMenu
                menu.addItem(gItem)
            }
            menu.addItem(.separator())
        }

        // Actions
        addItem("复制代理环境变量", action: #selector(handleCopyProxyEnv))
        addItem("清空 DNS 缓存", action: #selector(handleFlushDNS))
        addItem("关闭全部连接", action: #selector(handleCloseConnections))

        menu.addItem(.separator())

        // Config & core lifecycle
        addItem("从 FlClash 同步配置并重载", action: #selector(handleSyncAndReload))
        addItem("重载配置 (SIGHUP)", action: #selector(handleReloadSIGHUP))
        addItem("重启内核", action: #selector(handleRestartCore))
        addItem("打开 config.yaml", action: #selector(handleOpenConfig))
        addItem("按需打开 FlClash 主界面", action: #selector(handleOpenFlClash))

        menu.addItem(.separator())
        addItem("退出 ConcordBar（停止内核）", action: #selector(handleQuit), key: "q")
    }

    private func addItem(_ title: String, action: Selector, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    @objc private func handleSelectMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        Task {
            _ = await client.setMode(mode)
        }
    }

    @objc private func handleSelectNode(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        Task {
            _ = await client.selectProxy(group: pair[0], name: pair[1])
        }
    }

    @objc private func handleToggleSystemProxy() {
        if proxyManager.isPointingTo(port: config.mixedPort) {
            proxyManager.disable()
        } else {
            _ = proxyManager.enable(port: config.mixedPort)
        }
    }

    @objc private func handleCopyProxyEnv() {
        let p = config.mixedPort
        let cmd = "export https_proxy=http://127.0.0.1:\(p) http_proxy=http://127.0.0.1:\(p) all_proxy=socks5://127.0.0.1:\(p)"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(cmd, forType: .string)
    }

    @objc private func handleFlushDNS() {
        Task {
            _ = await client.flushDNS()
            _ = await client.flushFakeIP()
        }
    }

    @objc private func handleCloseConnections() {
        Task {
            _ = await client.closeAllConnections()
        }
    }

    @objc private func handleSyncAndReload() {
        do {
            config = try ConfigManager.syncFromFlClash(preserveSecret: true)
            client.updateEndpoint(controllerAddress: config.controllerAddress, secret: config.secret)
            if !supervisor.reloadConfigViaSIGHUP() {
                supervisor.restart()
            }
        } catch {
            // Keep existing config on error.
        }
    }

    @objc private func handleReloadSIGHUP() {
        if !supervisor.reloadConfigViaSIGHUP() {
            supervisor.restart()
        }
    }

    @objc private func handleRestartCore() {
        if let loaded = try? ConfigManager.loadConfig() {
            config = loaded
            client.updateEndpoint(controllerAddress: config.controllerAddress, secret: config.secret)
        }
        supervisor.restart()
    }

    @objc private func handleOpenConfig() {
        NSWorkspace.shared.open(ConfigManager.configURL)
    }

    @objc private func handleOpenFlClash() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/FlClash.app"))
    }

    @objc private func handleQuit() {
        quitApp()
    }

    private func quitApp() {
        proxyManager.restoreIfManaged()
        supervisor.stop(synchronous: true)
        NSApp.terminate(nil)
    }
}
