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
        button.toolTip = supervisor.isRunning ? "ConcordBar：运行中" : "ConcordBar：已停止"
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

    // 仅在打开菜单时查询状态，不在后台定时轮询。
    func menuWillOpen(_ menu: NSMenu) {
        guard !isRefreshing else { return }
        isRefreshing = true
        rebuildMenu(loading: true)

        Task { [weak self] in
            guard let self else { return }
            let snap = await self.client.fetchSnapshot()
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

        let statusTitle: String
        if !supervisor.isRunning {
            statusTitle = "状态：已停止"
        } else if loading {
            statusTitle = String(format: "内存：%.1f MB · 读取中", totalMB)
        } else if !snapshot.coreReachable {
            statusTitle = String(format: "内存：%.1f MB · 无法连接内核", totalMB)
        } else {
            statusTitle = String(format: "内存：%.1f MB · 连接：%d", totalMB, snapshot.activeConnections)
        }
        let statusItemRow = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusItemRow.isEnabled = false
        menu.addItem(statusItemRow)

        let portRow = NSMenuItem(title: "端口：127.0.0.1:\(config.mixedPort)", action: nil, keyEquivalent: "")
        portRow.isEnabled = false
        menu.addItem(portRow)

        menu.addItem(.separator())

        let modeItem = NSMenuItem(title: "代理模式", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for (value, label) in [("rule", "规则"), ("global", "全局"), ("direct", "直连")] {
            let item = NSMenuItem(title: label, action: #selector(handleSelectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = (snapshot.mode == value) ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let hasService = proxyManager.activeServiceName() != nil
        let isProxyOn = hasService && proxyManager.isPointingTo(port: config.mixedPort)
        let proxyItem = NSMenuItem(
            title: hasService ? "系统代理" : "系统代理（无可用网络）",
            action: hasService ? #selector(handleToggleSystemProxy) : nil,
            keyEquivalent: ""
        )
        proxyItem.target = self
        proxyItem.state = isProxyOn ? .on : .off
        proxyItem.isEnabled = hasService
        menu.addItem(proxyItem)

        menu.addItem(.separator())

        if !snapshot.groups.isEmpty {
            for group in snapshot.groups {
                let gItem = NSMenuItem(title: "\(group.name)：\(group.now)", action: nil, keyEquivalent: "")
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

        addItem(to: menu, title: "复制代理环境变量", action: #selector(handleCopyProxyEnv))
        addItem(to: menu, title: "清除 DNS 缓存", action: #selector(handleFlushDNS))
        addItem(to: menu, title: "断开全部连接", action: #selector(handleCloseConnections))

        menu.addItem(.separator())

        let advancedItem = NSMenuItem(title: "配置与内核", action: nil, keyEquivalent: "")
        let advancedMenu = NSMenu()
        addItem(to: advancedMenu, title: "同步 FlClash 配置", action: #selector(handleSyncAndReload))
        addItem(to: advancedMenu, title: "重载配置", action: #selector(handleReloadSIGHUP))
        addItem(to: advancedMenu, title: "重启内核", action: #selector(handleRestartCore))
        advancedMenu.addItem(.separator())
        addItem(to: advancedMenu, title: "打开配置文件", action: #selector(handleOpenConfig))
        addItem(to: advancedMenu, title: "打开 FlClash", action: #selector(handleOpenFlClash))
        advancedItem.submenu = advancedMenu
        menu.addItem(advancedItem)

        menu.addItem(.separator())
        addItem(to: menu, title: "退出", action: #selector(handleQuit), key: "q")
    }

    private func addItem(to targetMenu: NSMenu, title: String, action: Selector, key: String = "") {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        targetMenu.addItem(item)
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
