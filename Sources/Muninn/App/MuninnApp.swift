import AppKit
import SwiftUI

@main
struct MuninnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            SettingsView()
        }
    }
}

final class FloatingLookupPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class ScreenOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var lookupPanel: FloatingLookupPanel?
    private var ocrOverlayPanel: ScreenOverlayPanel?
    private var collectionWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var outsideClickMonitor: Any?
    private var lastAnchorPoint: NSPoint = NSEvent.mouseLocation
    private var lastPanelExpanded: Bool?

    private let hotkeyManager = GlobalHotkeyManager()
    private let popupViewModel = LookupPopupViewModel()
    private var activeCaptureTask: Task<Void, Never>?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        setupGlobalHotkey()

        SettingsStore.shared.onHotkeyChanged = { [weak self] newConfig in
            self?.registerHotkey(newConfig)
        }

        popupViewModel.onLayoutChange = { [weak self] expanded in
            DispatchQueue.main.async {
                guard let self, let panel = self.lookupPanel, panel.isVisible else { return }
                guard self.lastPanelExpanded != expanded else { return }
                self.lastPanelExpanded = expanded
                self.positionPanel(panel, near: self.lastAnchorPoint, expanded: expanded)
            }
        }

        if !TextCaptureService.hasAccessibilityPermission(prompt: false) {
            _ = TextCaptureService.hasAccessibilityPermission(prompt: true)
        }

        // Pre-warm Vision OCR, macOS Dictionary/NLTagger, and floating NSPanel right after launch
        // so the first lookup after restarting is just as fast as subsequent ones.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.ensureLookupPanel(expanded: true)
            TextCaptureService.shared.warmUpOCR()
            DictionaryService.shared.warmUp()
        }
    }

    private func setupMenuBar() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = Self.menuBarIcon()
            button.action = #selector(toggleMenuPopover(_:))
            button.target = self
        }
        self.statusItem = statusItem

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MenuBarView(
                onQuickLookup: { [weak self] word in
                    self?.popover?.performClose(nil)
                    self?.showManualLookup(word: word)
                },
                onScanScreen: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.triggerFullScreenOCR()
                },
                onOpenCollection: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.openCollectionWindow()
                },
                onOpenSettings: { [weak self] in
                    self?.popover?.performClose(nil)
                    self?.openSettingsWindow()
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
        self.popover = popover
    }

    /// The raven mark from the app icon, drawn as a template image so the menu
    /// bar tints it for both light and dark appearance.
    private static func menuBarIcon() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
              let icon = NSImage(contentsOf: url)
        else {
            // Bundled by build_app.sh; fall back to a system glyph when running
            // unbundled, e.g. `swift run`.
            return NSImage(systemSymbolName: "character.book.closed.fill", accessibilityDescription: "Muninn")
        }

        icon.size = NSSize(width: 18, height: 18)
        icon.isTemplate = true
        icon.accessibilityDescription = "Muninn"
        return icon
    }

    @objc private func toggleMenuPopover(_ sender: AnyObject?) {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func setupGlobalHotkey() {
        registerHotkey(SettingsStore.shared.hotkey)
    }

    private func registerHotkey(_ config: HotkeyConfig) {
        hotkeyManager.register(config: config) { [weak self] in
            self?.handleGlobalShortcutTriggered()
        }
    }

    private func handleGlobalShortcutTriggered() {
        activeCaptureTask?.cancel()
        hideOCROverlay()
        hideLookupPanel()
        let settings = SettingsStore.shared

        activeCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let captured = await TextCaptureService.shared.capture(
                mode: settings.captureMode,
                includeScreenshot: settings.captureScreenshotOnLookup
            )
            guard !Task.isCancelled else { return }

            if !captured.word.isEmpty {
                self.popupViewModel.performLookup(captured: captured)
                self.showLookupPanel(near: captured.cursorLocation, expanded: true)
                return
            }

            if !captured.screenOCRWords.isEmpty, let fullImage = captured.fullScreenImage {
                self.showOCROverlay(
                    words: captured.screenOCRWords,
                    fullImage: fullImage,
                    screenFrame: captured.screenFrame,
                    sourceApp: captured.sourceApp
                )
                return
            }

            self.popupViewModel.performLookup(captured: captured)
            self.showLookupPanel(near: captured.cursorLocation, expanded: false)
        }
    }

    private func triggerFullScreenOCR() {
        hideLookupPanel()
        hideOCROverlay()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            let captured = await TextCaptureService.shared.scanFullScreenNow()
            if !captured.screenOCRWords.isEmpty, let fullImage = captured.fullScreenImage {
                self.showOCROverlay(
                    words: captured.screenOCRWords,
                    fullImage: fullImage,
                    screenFrame: captured.screenFrame,
                    sourceApp: captured.sourceApp
                )
            } else {
                self.popupViewModel.performLookup(captured: captured)
                self.showLookupPanel(near: captured.cursorLocation, expanded: false)
            }
        }
    }

    // MARK: - Full-Screen Interactive OCR Overlay

    private func showOCROverlay(words: [RecognizedWordBox], fullImage: CGImage, screenFrame: CGRect, sourceApp: String) {
        hideOCROverlay()

        let panel = ScreenOverlayPanel(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let overlayVM = ScreenOCROverlayViewModel(words: words, cgImage: fullImage, screenFrame: screenFrame)
        let host = NSHostingView(
            rootView: ScreenOCROverlayView(
                vm: overlayVM,
                onSelectWord: { [weak self] box in
                    guard let self else { return }
                    self.hideOCROverlay()
                    let clickPoint = NSPoint(x: box.screenRect.midX, y: box.screenRect.midY)
                    let fullContext = TextCaptureService.shared.buildSurroundingContext(around: box, in: words)
                    let shotPNG = SettingsStore.shared.captureScreenshotOnLookup
                        ? TextCaptureService.shared.cropPNG(
                            from: fullImage,
                            screenFrame: screenFrame,
                            around: clickPoint,
                            highlightRect: box.screenRect
                        )
                        : nil
                    let ctx = CapturedContext(
                        word: box.word,
                        contextSentence: fullContext,
                        sourceApp: sourceApp,
                        screenshotPNGData: shotPNG,
                        cursorLocation: clickPoint,
                        usedOCR: true,
                        screenOCRWords: words,
                        fullScreenImage: fullImage,
                        screenFrame: screenFrame
                    )
                    self.popupViewModel.performLookup(captured: ctx)
                    self.showLookupPanel(near: clickPoint, expanded: true)
                },
                onCancel: { [weak self] in
                    self?.hideOCROverlay()
                }
            )
        )
        panel.contentView = host
        panel.setFrame(screenFrame, display: true)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.ocrOverlayPanel = panel
    }

    private func hideOCROverlay() {
        ocrOverlayPanel?.orderOut(nil)
        ocrOverlayPanel = nil
    }

    // MARK: - Floating Dictionary Popup

    private func showManualLookup(word: String) {
        popupViewModel.lookupManualWord(word)
        showLookupPanel(near: NSEvent.mouseLocation, expanded: true)
    }

    private func ensureLookupPanel(expanded: Bool) {
        guard lookupPanel == nil else { return }
        let panel = FloatingLookupPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: expanded ? 460 : 110),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let host = NSHostingView(
            rootView: LookupPopupView(
                viewModel: popupViewModel,
                onScanScreen: { [weak self] in
                    self?.triggerFullScreenOCR()
                },
                onOpenCollection: { [weak self] in
                    self?.hideLookupPanel()
                    self?.openCollectionWindow()
                },
                onOpenSettings: { [weak self] in
                    self?.hideLookupPanel()
                    self?.openSettingsWindow()
                },
                onClose: { [weak self] in
                    self?.hideLookupPanel()
                }
            )
        )
        panel.contentView = host
        self.lookupPanel = panel
    }

    private func showLookupPanel(near point: NSPoint, expanded: Bool) {
        self.lastAnchorPoint = point
        ensureLookupPanel(expanded: expanded)

        guard let panel = lookupPanel else { return }
        self.lastPanelExpanded = expanded
        positionPanel(panel, near: point, expanded: expanded)
        panel.contentView?.layoutSubtreeIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        installOutsideClickMonitor()
    }

    private func positionPanel(_ panel: NSPanel, near point: NSPoint, expanded: Bool) {
        let panelSize = NSSize(width: 460, height: expanded ? 460 : 110)
        let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        var x = point.x + 14
        var y = point.y - panelSize.height - 14

        if x + panelSize.width > visibleFrame.maxX - 10 {
            x = visibleFrame.maxX - panelSize.width - 10
        }
        if x < visibleFrame.minX + 10 {
            x = visibleFrame.minX + 10
        }
        if y < visibleFrame.minY + 10 {
            y = min(point.y + 18, visibleFrame.maxY - panelSize.height - 10)
        }

        let targetFrame = NSRect(origin: NSPoint(x: x, y: y), size: panelSize)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: false, animate: false)
        }
    }

    private func hideLookupPanel() {
        lookupPanel?.orderOut(nil)
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    private func installOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, let panel = self.lookupPanel, panel.isVisible else { return }
            let mouse = NSEvent.mouseLocation
            if !panel.frame.contains(mouse) {
                DispatchQueue.main.async {
                    self.hideLookupPanel()
                }
            }
        }
    }

    func openCollectionWindow() {
        if collectionWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Muninn — Word Collection"
            window.center()
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: CollectionWindowView(onOpenSettings: { [weak self] in
                    self?.openSettingsWindow()
                })
            )
            self.collectionWindow = window
        }
        collectionWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openSettingsWindow() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 680),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Muninn Settings"
            window.center()
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView())
            self.settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}