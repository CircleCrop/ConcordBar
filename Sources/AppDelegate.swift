import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let supervisor = CoreSupervisor()
    private let proxyManager = SystemProxyManager()
    private var client: CoreClient!
    private var config = CoreConfig()
    private var snapshot = CoreSnapshot()
    private var proxyStatus = SystemProxyStatus(service: nil, pointingToTargetPort: false)
    private var isMenuOpen = false
    private var menuGeneration = 0
    private var isQuitting = false
    private var signalSources: [DispatchSourceSignal] = []
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if let loaded = try? ConfigManager.ensureInitialConfig() {
            config = loaded
        }

        client = CoreClient(
            controllerAddress: config.controllerAddress,
            secret: config.secret
        )

        setupStatusItem()
        setupSignalHandlers()
        setupWakeObserver()

        supervisor.onStateChange = { [weak self] in
            self?.updateStatusIcon()
        }
        supervisor.start()
        rebuildMenu(loading: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        performShutdown()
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
                Task { @MainActor in
                    self?.quitApp()
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func setupWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.supervisor.ensureRunning()
            }
        }
    }

    // 仅在打开菜单时查询状态，不在后台定时轮询。
    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        menuGeneration &+= 1
        let gen = menuGeneration

        // 若此前因连续失败进入长退避，打开菜单时立即触发一次恢复尝试。
        supervisor.ensureRunning()
        rebuildMenu(loading: true)

        let targetPort = config.mixedPort
        let client = self.client!
        let proxyManager = self.proxyManager

        Task { [weak self] in
            async let snapTask = client.fetchSnapshot()
            async let proxyTask = Task.detached(priority: .userInitiated) {
                proxyManager.queryStatus(port: targetPort)
            }.value
            let (snap, pStatus) = await (snapTask, proxyTask)

            await MainActor.run {
                guard let self, self.isMenuOpen, self.menuGeneration == gen else { return }
                self.snapshot = snap
                self.proxyStatus = pStatus
                self.rebuildMenu(loading: false)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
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
        let statusRow = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusRow.isEnabled = false
        menu.addItem(statusRow)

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

        let hasService = proxyStatus.service != nil
        let proxyItem = NSMenuItem(
            title: loading && !hasService ? "系统代理（读取中）" : (hasService ? "系统代理" : "系统代理（无可用网络）"),
            action: hasService ? #selector(handleToggleSystemProxy) : nil,
            keyEquivalent: ""
        )
        proxyItem.target = self
        proxyItem.state = proxyStatus.pointingToTargetPort ? .on : .off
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
        addItem(to: advancedMenu, title: "导入配置文件", action: #selector(handleImportConfig))
        if ConfigManager.hasFlClashConfig() {
            addItem(to: advancedMenu, title: "同步 FlClash 配置", action: #selector(handleSyncAndReload))
        }
        addItem(to: advancedMenu, title: "重载配置", action: #selector(handleReloadSIGHUP))
        addItem(to: advancedMenu, title: "重启内核", action: #selector(handleRestartCore))
        advancedMenu.addItem(.separator())
        addItem(to: advancedMenu, title: "打开配置文件", action: #selector(handleOpenConfig))
        if ConfigManager.hasFlClashApp() {
            addItem(to: advancedMenu, title: "打开 FlClash", action: #selector(handleOpenFlClash))
        }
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
        let client = self.client!
        Task {
            _ = await client.setMode(mode)
        }
    }

    @objc private func handleSelectNode(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        let client = self.client!
        Task {
            _ = await client.selectProxy(group: pair[0], name: pair[1])
        }
    }

    @objc private func handleToggleSystemProxy() {
        let targetPort = config.mixedPort
        let proxyManager = self.proxyManager
        Task { [weak self] in
            let updated = await Task.detached(priority: .userInitiated) {
                proxyManager.toggle(port: targetPort)
            }.value
            await MainActor.run {
                self?.proxyStatus = updated
            }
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
        let client = self.client!
        Task {
            _ = await client.flushDNS()
            _ = await client.flushFakeIP()
        }
    }

    @objc private func handleCloseConnections() {
        let client = self.client!
        Task {
            _ = await client.closeAllConnections()
        }
    }

    @objc private func handleImportConfig() {
        let panel = NSOpenPanel()
        panel.title = "选择 Clash 配置文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "yaml") ?? .plainText,
            UTType(filenameExtension: "yml") ?? .plainText,
        ]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyImportedConfig(from: url)
    }

    @objc private func handleSyncAndReload() {
        applyImportedConfig(from: ConfigManager.flClashConfigURL)
    }

    private func applyImportedConfig(from url: URL) {
        do {
            config = try ConfigManager.importConfig(from: url, preserveSecret: true)
            let updated = config
            let client = self.client!
            Task {
                await client.updateEndpoint(controllerAddress: updated.controllerAddress, secret: updated.secret)
            }
            if !supervisor.reloadConfigViaSIGHUP() {
                supervisor.restart()
            }
        } catch {
            // Keep existing config if import fails.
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
            let updated = loaded
            let client = self.client!
            Task {
                await client.updateEndpoint(controllerAddress: updated.controllerAddress, secret: updated.secret)
            }
        }
        supervisor.restart()
    }

    @objc private func handleOpenConfig() {
        NSWorkspace.shared.open(ConfigManager.configURL)
    }

    @objc private func handleOpenFlClash() {
        NSWorkspace.shared.open(ConfigManager.flClashAppURL)
    }

    @objc private func handleQuit() {
        quitApp()
    }

    private func quitApp() {
        performShutdown()
        NSApp.terminate(nil)
    }

    private func performShutdown() {
        guard !isQuitting else { return }
        isQuitting = true
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        proxyManager.restoreIfManaged()
        supervisor.stop(synchronous: true)
    }
}
