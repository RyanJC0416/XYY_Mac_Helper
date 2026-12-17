import SwiftUI
import AppKit
import Combine
import UserNotifications

@main
@MainActor
struct XYYMacHelperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state: AppState

    init() {
        // 必须在 AppState() 初始化**之前**跑：AppState 的 @Published 初值就是在这里读出来的，
        // 晚一步就会把空的 xyy.* 读进去，老域的配置白搬。
        DefaultsKey.migrateLegacyDefaultsIfNeeded()
        let s = AppState()
        _state = StateObject(wrappedValue: s)
        delegate.setupStatusItem(with: s)
    }

    var body: some Scene {
        WindowGroup("XYY_Mac_Helper", id: "main") {
            WorkbenchWindow()
                .environmentObject(state)
                .frame(minWidth: 920, minHeight: 620)
        }
        .defaultSize(width: 1080, height: 740)
        .defaultPosition(.center)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    state.activeSection = .settings
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Section("导航") {
                    Button("总览") { state.activeSection = .overview }
                        .keyboardShortcut("1", modifiers: .command)
                    Button("导表工具") { state.activeSection = .exporter }
                        .keyboardShortcut("2", modifiers: .command)
                    Button("提交工具") { state.activeSection = .submit }
                        .keyboardShortcut("3", modifiers: .command)
                    Button("TAPD 看板") { state.activeSection = .tapd }
                        .keyboardShortcut("4", modifiers: .command)
                    Button("QA 御令台") { state.activeSection = .qagm }
                        .keyboardShortcut("5", modifiers: .command)
                    Button("PSP 版本") { state.activeSection = .psp }
                        .keyboardShortcut("6", modifiers: .command)
                    Button("打包版") { state.activeSection = .launcher }
                        .keyboardShortcut("7", modifiers: .command)
                    Button("Mac 适配") { state.activeSection = .renderAdapt }
                        .keyboardShortcut("8", modifiers: .command)
                    Button("技能数值") { state.activeSection = .skillDamage }
                        .keyboardShortcut("9", modifiers: .command)
                }
            }
        }

        WindowGroup("TAPD 浮窗", id: "tapd-float") {
            TapdWidgetView(isFloatingWindow: true)
                .environmentObject(state)
                .buttonStyle(HIGPushButtonStyle())
        }
        .defaultSize(width: 400, height: 600)
        .defaultPosition(.trailing)

        WindowGroup("QA 御令台", id: "qagm-float") {
            QagmView(isFloatingWindow: true)
                .environmentObject(state)
                .buttonStyle(HIGPushButtonStyle())
        }
        .defaultSize(width: 1020, height: 700)
        .defaultPosition(.center)

        WindowGroup("PSP 服务器版本", id: "psp-float") {
            PspView(isFloatingWindow: true)
                .environmentObject(state)
                .buttonStyle(HIGPushButtonStyle())
        }
        .defaultSize(width: 1020, height: 700)
        .defaultPosition(.center)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var state: AppState?
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    private var lastIconState: WatchdogIconState?
    private var lastKillTitle: String?
    private var lastToggleTitle: String?
    private var lastToggleRunning: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            for win in NSApp.windows where win.canBecomeKey {
                Self.recoverIfOffscreen(win)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor [weak self] in
            self?.state?.dismissedUpdateBannerVersion = ""
            self?.showWindow()
        }
        completionHandler()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.activate(ignoringOtherApps: true)
            for win in NSApp.windows where win.canBecomeKey {
                Self.recoverIfOffscreen(win)
                win.makeKeyAndOrderFront(nil)
            }
            state?.refreshOnReveal()
        }
        return true
    }

    func setupStatusItem(with state: AppState) {
        self.state = state

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            btn.image = MenuBarIconRenderer.image(for: state.iconState)
            lastIconState = state.iconState
            btn.imagePosition = .imageOnly
            btn.imageScaling = .scaleProportionallyDown
            btn.toolTip = "XYY_Mac_Helper"
        }
        let menu = buildMenu()
        menu.delegate = self
        item.menu = menu
        self.statusItem = item

        state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateMenu() }
            .store(in: &cancellables)
    }

    private enum MenuTag: Int { case show = 1, openExporter, openSubmit, openTapd, openQagm, openPsp, openSkillDamage, openTapdFloat, toggleBinTools, killInfo, toggle, refresh, killEditor, killHub, update, quit }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ sel: Selector?, _ tag: MenuTag, key: String = "") {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            item.target = self
            item.tag = tag.rawValue
            menu.addItem(item)
        }

        add("打开工作台", #selector(showWindow), .show)
        add("导表工具", #selector(openExporterMenu), .openExporter)
        add("提交工具", #selector(openSubmitMenu), .openSubmit)
        add("TAPD 看板", #selector(openTapdMenu), .openTapd)
        add("QA 御令台", #selector(openQagmMenu), .openQagm)
        add("PSP 版本", #selector(openPspMenu), .openPsp)
        add("技能数值", #selector(openSkillDamageMenu), .openSkillDamage)
        add("打开 TAPD 浮窗…", #selector(openTapdFloatMenu), .openTapdFloat)
        add("BinTools 自动服务", #selector(toggleBinToolsMenu), .toggleBinTools)
        add("上次拦截：—", nil, .killInfo)
        menu.item(withTag: MenuTag.killInfo.rawValue)?.isEnabled = false
        menu.addItem(.separator())
        add("卡死监控", #selector(toggleWatchdog), .toggle)
        add("刷新状态", #selector(refreshWatchdog), .refresh)
        menu.addItem(.separator())
        add("结束 Unity Editor…", #selector(killEditor), .killEditor)
        add("结束 Unity Hub…", #selector(killHub), .killHub)
        menu.addItem(.separator())
        add("检查更新…", #selector(checkForUpdatesMenu), .update)
        menu.addItem(.separator())
        add("退出 XYY_Mac_Helper", #selector(quitApp), .quit, key: "q")
        return menu
    }

    // 用 tag 找菜单项：以前按标题找 "Check for Updates…"，标题一变成 "Checking…" 就再也找不到了
    private func updateMenu() {
        guard let menu = statusItem?.menu, let state = state else { return }
        if lastIconState != state.iconState, let btn = statusItem?.button {
            btn.image = MenuBarIconRenderer.image(for: state.iconState)
            lastIconState = state.iconState
        }
        let killTitle = state.lastKillEvent.map { "上次拦截：\(Self.shortFmt.string(from: $0.date))" } ?? "上次拦截：—"
        if lastKillTitle != killTitle, let killInfo = menu.item(withTag: MenuTag.killInfo.rawValue) {
            killInfo.title = killTitle
            lastKillTitle = killTitle
        }
        let running = state.watchdogStatus.running
        let toggleTitle = running ? "卡死监控：运行中" : "卡死监控：已关闭"
        if (lastToggleRunning != running || lastToggleTitle != toggleTitle),
           let toggle = menu.item(withTag: MenuTag.toggle.rawValue) {
            toggle.title = toggleTitle
            toggle.state = running ? .on : .off
            lastToggleRunning = running
            lastToggleTitle = toggleTitle
        }
        if let btItem = menu.item(withTag: MenuTag.toggleBinTools.rawValue) {
            let btOn = state.binToolsServiceState.isActive
            btItem.title = "BinTools 自动服务：\(state.binToolsServiceState.label)"
            btItem.state = btOn ? .on : .off
        }
        let editorOn = state.unityProcesses.editorRunning
        menu.item(withTag: MenuTag.killEditor.rawValue)?.isEnabled = editorOn
        menu.item(withTag: MenuTag.killHub.rawValue)?.isEnabled = state.unityProcesses.hubRunning
        if let updateItem = menu.item(withTag: MenuTag.update.rawValue) {
            switch state.updateStatus {
            case .checking:
                updateItem.title = "正在检查更新…"; updateItem.isEnabled = false
                statusItem?.button?.toolTip = "XYY_Mac_Helper"
            case .available(let version, _):
                updateItem.title = "立即更新到 v\(version)"; updateItem.isEnabled = true
                statusItem?.button?.toolTip = "XYY_Mac_Helper · 有新版本 v\(version) 可用"
            case .downloading, .installing:
                updateItem.title = "正在更新…"; updateItem.isEnabled = false
                statusItem?.button?.toolTip = "XYY_Mac_Helper · 正在更新…"
            default:
                updateItem.title = "检查更新…"; updateItem.isEnabled = true
                statusItem?.button?.toolTip = "XYY_Mac_Helper"
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        state?.refreshWatchdog(silent: true)
        state?.refreshProcessList()
        updateMenu()
    }

    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWin = NSApp.windows.first(where: { $0.title != "TAPD 浮窗" && $0.canBecomeKey }) {
            Self.recoverIfOffscreen(mainWin)
            mainWin.makeKeyAndOrderFront(nil)
        } else {
            for win in NSApp.windows where win.canBecomeKey {
                Self.recoverIfOffscreen(win)
                win.makeKeyAndOrderFront(nil)
            }
        }
        state?.refreshOnReveal()
    }

    @objc private func openExporterMenu() {
        state?.activeSection = .exporter
        showWindow()
    }

    @objc private func openSubmitMenu() {
        state?.activeSection = .submit
        showWindow()
    }

    @objc private func openTapdMenu() {
        state?.activeSection = .tapd
        showWindow()
    }

    @objc private func openQagmMenu() {
        state?.activeSection = .qagm
        showWindow()
    }

    @objc private func openPspMenu() {
        state?.activeSection = .psp
        showWindow()
    }

    @objc private func openSkillDamageMenu() {
        state?.activeSection = .skillDamage
        showWindow()
    }

    @objc private func openTapdFloatMenu() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = NSApp.windows.first(where: { $0.title == "TAPD 浮窗" && $0.canBecomeKey }) {
            Self.recoverIfOffscreen(win)
            win.makeKeyAndOrderFront(nil)
            return
        }
        if let handler = state?.openTapdFloatHandler {
            handler()
        } else {
            state?.pendingOpenTapdFloat = true
            showWindow()
        }
    }

    @objc private func toggleBinToolsMenu() {
        if state?.binToolsServiceState.isActive == true {
            state?.stopBinToolsService()
        } else {
            state?.startBinToolsService()
        }
    }

    @objc private func toggleWatchdog() {
        if state?.watchdogStatus.running == true {
            state?.deactivateWatchdog()
        } else {
            state?.activateWatchdog()
        }
    }

    @objc private func refreshWatchdog() {
        state?.refreshWatchdog()
    }

    @objc private func killEditor() {
        guard confirm("结束 Unity Editor？", "未保存的改动会丢失。会先保存诊断快照。") else { return }
        state?.killUnityEditor()
    }

    private func confirm(_ title: String, _ info: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.alertStyle = .warning
        a.addButton(withTitle: "结束")
        a.addButton(withTitle: "取消")
        a.buttons.first?.hasDestructiveAction = true
        return a.runModal() == .alertFirstButtonReturn
    }

    @objc private func killHub() {
        guard confirm("结束 Unity Hub？", "Hub 会被强制退出。") else { return }
        state?.killUnityHub()
    }

    @objc private func checkForUpdatesMenu() {
        guard let state else { return }
        if case .available(let version, let url) = state.updateStatus {
            if Updater.isAppTranslocated() {
                state.activeSection = .settings
                state.activeSettingsTab = .about
                showWindow()
            } else {
                state.downloadAndInstallUpdate(version: version, url: url)
            }
            return
        }
        state.checkForUpdates()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if state?.watchdogStatus.running == true {
            _ = Watchdog.stop()
        }
        state?.stopBinToolsService()
        state?.submitBridge.terminateIfRunning()
        state?.launcherStore.stopLanHostServerSync()
        state?.launcherStore.localBuild.stopMonitorSync()
        state?.launcherStore.cancelActiveTask()
        state?.skillDamageStore.terminateNow()
    }

    private static let shortFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func recoverIfOffscreen(_ window: NSWindow) {
        let frame = window.frame
        let onAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
        guard !onAnyScreen, let main = NSScreen.main else { return }
        let v = main.visibleFrame
        let newOrigin = NSPoint(
            x: v.midX - frame.width / 2,
            y: v.midY - frame.height / 2
        )
        window.setFrameOrigin(newOrigin)
    }
}

enum MenuBarIconRenderer {
    static func image(for state: WatchdogIconState) -> NSImage {
        let s: CGFloat = 18
        let img = NSImage(size: NSSize(width: s, height: s))
        img.isTemplate = (state != .recentKill)
        img.lockFocus()

        let ctx = NSGraphicsContext.current!.cgContext
        let color: NSColor = state == .recentKill ? .systemRed : .controlTextColor
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.5)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: s * 0.50, y: s * 0.93))
        path.addCurve(to: CGPoint(x: s * 0.10, y: s * 0.78), control1: CGPoint(x: s * 0.32, y: s * 0.93), control2: CGPoint(x: s * 0.10, y: s * 0.88))
        path.addLine(to: CGPoint(x: s * 0.10, y: s * 0.45))
        path.addCurve(to: CGPoint(x: s * 0.50, y: s * 0.05), control1: CGPoint(x: s * 0.10, y: s * 0.22), control2: CGPoint(x: s * 0.28, y: s * 0.05))
        path.addCurve(to: CGPoint(x: s * 0.90, y: s * 0.45), control1: CGPoint(x: s * 0.72, y: s * 0.05), control2: CGPoint(x: s * 0.90, y: s * 0.22))
        path.addLine(to: CGPoint(x: s * 0.90, y: s * 0.78))
        path.addCurve(to: CGPoint(x: s * 0.50, y: s * 0.93), control1: CGPoint(x: s * 0.90, y: s * 0.88), control2: CGPoint(x: s * 0.68, y: s * 0.93))
        path.closeSubpath()

        ctx.addPath(path)
        ctx.strokePath()

        let str = "MAC" as NSString
        let font = NSFont.systemFont(ofSize: 5.5, weight: .heavy)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .kern: -0.3,
        ]
        let textSize = str.size(withAttributes: attrs)
        let textRect = NSRect(
            x: (s - textSize.width) / 2,
            y: (s - textSize.height) / 2 - 0.5,
            width: textSize.width,
            height: textSize.height
        )
        str.draw(in: textRect, withAttributes: attrs)

        img.unlockFocus()
        return img
    }
}
