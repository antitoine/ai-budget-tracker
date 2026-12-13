import Cocoa
import SwiftUI
import Combine

private final class MenuBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popoverPanel: MenuBarPanel?
    private var popoverHostingController: NSHostingController<PopoverView>!
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var preferencesWindow: NSWindow?
    private var manager: BudgetManager!
    public var sidebarWidget: SidebarWidgetController!
    private var cancellables = Set<AnyCancellable>()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        // Create BudgetManager
        manager = BudgetManager()

        // Setup Sidebar Widget Controller
        sidebarWidget = SidebarWidgetController(manager: manager, onOpenPreferences: { [weak self] in
            self?.openPreferences()
        })

        // Setup Menu Bar Status Item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "AI Budget")
            button.imagePosition = .imageLeading
            button.title = " --"
            button.target = self
            button.action = #selector(togglePopover(_:))
        }

        // Setup Menu Bar Panel Hosting Controller
        popoverHostingController = NSHostingController(
            rootView: PopoverView(manager: manager, onOpenPreferences: { [weak self] in
                self?.openPreferences()
            })
        )

        // Observe changes to summary to update Status Bar Item
        manager.$summary
            .receive(on: RunLoop.main)
            .sink { [weak self] summary in
                self?.updateStatusItem(summary: summary)
            }
            .store(in: &cancellables)

        // Initial fetch
        Task {
            await manager.refreshAll()
        }

        // Listen for background refresh & floating window intents from WidgetKit
        setupWidgetIPC()

        // Show sidebar widget if configured
        if manager.config.showSidebarWidgetOnLaunch {
            sidebarWidget.showWidget()
        }
    }

    private var ipcTimer: Timer?

    /// A programmatic AppKit app needs a main menu for standard text shortcuts.
    private func setupMainMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "AI Budget Tracker")
        appMenu.addItem(withTitle: "Quit AI Budget Tracker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)

        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        // Nil targets route each action through the active field's responder chain,
        // including SwiftUI SecureField editors. The default modifier is Command.
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        menu.addItem(editItem)
        NSApp.mainMenu = menu
    }

    private func setupWidgetIPC() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleWidgetRefresh(_:)),
            name: NSNotification.Name("com.antigravity.aibudgetbar.refresh"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        dnc.addObserver(
            self,
            selector: #selector(handleWidgetFloating(_:)),
            name: NSNotification.Name("com.antigravity.aibudgetbar.floating"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        // Fallback file-based IPC for sandboxed WidgetKit AppIntents
        let refreshTriggerURL = AppConfig.configDirectoryURL.appendingPathComponent("refresh.trigger")
        let floatingTriggerURL = AppConfig.configDirectoryURL.appendingPathComponent("floating.trigger")
        ipcTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            let fm = FileManager.default
            if fm.fileExists(atPath: refreshTriggerURL.path) {
                try? fm.removeItem(at: refreshTriggerURL)
                Task { @MainActor [weak self] in
                    await self?.manager.refreshAll()
                }
            }
            if fm.fileExists(atPath: floatingTriggerURL.path) {
                try? fm.removeItem(at: floatingTriggerURL)
                Task { @MainActor [weak self] in
                    self?.sidebarWidget.showWidget()
                }
            }
        }
    }

    @objc private func handleWidgetRefresh(_ notification: Notification) {
        Task { @MainActor [weak self] in
            await self?.manager.refreshAll()
        }
    }

    @objc private func handleWidgetFloating(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.sidebarWidget.showWidget()
        }
    }

    private func updateStatusItem(summary: BudgetSummary) {
        guard let button = statusItem.button else { return }

        let formattedCost = String(format: "%.2f %@", summary.totalCost, manager.config.currency)
        button.title = " \(formattedCost)"

        let symbolName: String
        if summary.isOverBudget {
            symbolName = "exclamationmark.triangle.fill"
        } else if summary.isWarning {
            symbolName = "chart.line.uptrend.xyaxis"
        } else {
            symbolName = "sparkles"
        }

        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AI Budget")?.withSymbolConfiguration(config)
    }

    nonisolated static func popoverPanelFrame(
        buttonScreenRect: NSRect,
        statusWindowFrame: NSRect,
        visibleFrame: NSRect,
        panelSize: NSSize,
        verticalGap: CGFloat = 6,
        edgeMargin: CGFloat = 8
    ) -> NSRect {
        let menuBarBottomY = min(buttonScreenRect.minY, statusWindowFrame.minY, visibleFrame.maxY)
        let desiredX = buttonScreenRect.midX - (panelSize.width / 2.0)
        let minX = visibleFrame.minX + edgeMargin
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - edgeMargin)
        let x = min(max(desiredX, minX), maxX)
        let desiredY = menuBarBottomY - verticalGap - panelSize.height
        let y = max(visibleFrame.minY + edgeMargin, desiredY)
        return NSRect(x: round(x), y: round(y), width: panelSize.width, height: panelSize.height)
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }

        if popoverPanel?.isVisible == true {
            closePopover()
        } else {
            showPopover(from: button)
        }
    }

    private func showPopover(from button: NSStatusBarButton) {
        let panel: MenuBarPanel
        if let existing = popoverPanel {
            panel = existing
        } else {
            let created = MenuBarPanel(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 460),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.level = .popUpMenu
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.isMovable = false
            created.hidesOnDeactivate = false
            created.contentViewController = popoverHostingController
            popoverPanel = created
            panel = created
        }

        popoverHostingController.view.layoutSubtreeIfNeeded()
        let fitting = popoverHostingController.view.fittingSize
        let panelSize = NSSize(width: 360, height: max(300, fitting.height))

        if let buttonWindow = button.window,
           let screen = buttonWindow.screen ?? NSScreen.main {
            let buttonInWindow = button.convert(button.bounds, to: nil)
            let buttonScreenRect = buttonWindow.convertToScreen(buttonInWindow)
            let frame = Self.popoverPanelFrame(
                buttonScreenRect: buttonScreenRect,
                statusWindowFrame: buttonWindow.frame,
                visibleFrame: screen.visibleFrame,
                panelSize: panelSize
            )
            panel.setFrame(frame, display: true)
        } else if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let x = round(vf.maxX - panelSize.width - 8)
            let y = round(vf.maxY - 6 - panelSize.height)
            panel.setFrame(NSRect(x: x, y: y, width: panelSize.width, height: panelSize.height), display: true)
        }

        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        installDismissMonitors()
    }

    private func closePopover() {
        popoverPanel?.orderOut(nil)
        removeDismissMonitors()
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePopover()
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self?.closePopover()
                    return nil
                }
                return event
            }
            if event.window !== self?.popoverPanel && event.window !== self?.statusItem.button?.window {
                self?.closePopover()
            }
            return event
        }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                Task { @MainActor [weak self] in
                    self?.closePopover()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
            globalEventMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
    }

    public func openPreferences() {
        closePopover()

        if let existing = preferencesWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.title = "AI Budget Tracker Preferences"
        window.contentViewController = NSHostingController(rootView: PreferencesView(manager: manager))
        window.isReleasedWhenClosed = false

        self.preferencesWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme == "aibudgetbar" else { continue }
            let host = url.host ?? ""
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            switch host {
            case "preferences", "settings":
                openPreferences()
            case "floating", "window":
                sidebarWidget.showWidget()
            case "refresh":
                Task {
                    await manager.refreshAll()
                }
            case "open":
                if let service = AIService(rawValue: path) {
                    NSWorkspace.shared.open(service.dashboardURL)
                }
            default:
                if let service = AIService(rawValue: host) {
                    NSWorkspace.shared.open(service.dashboardURL)
                }
            }
        }
    }
}
