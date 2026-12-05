import AppKit
import Carbon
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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var lookupPanel: FloatingLookupPanel?
    private var ocrOverlayPanel: ScreenOverlayPanel?
    private var overlayViewModel: ScreenOCROverlayViewModel?
    private var overlayKeyMonitor: Any?
    private var holdBrushTask: Task<Void, Never>?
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

    func applicationWillTerminate(_ notification: Notification) {
        WordStore.shared.flushPendingSave()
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
        hotkeyManager.register(
            config: config,
            onPress: { [weak self] in self?.shortcutPressed() },
            onRelease: { [weak self] in self?.shortcutReleased() }
        )
    }

    // MARK: - Shortcut: tap to look up, hold to brush

    /// How long the shortcut has to stay down before it becomes the brush instead of a normal lookup.
    private static let brushHoldDelay: TimeInterval = 0.28

    private enum ShortcutState {
        case idle
        /// Down, but not yet long enough to count as a hold.
        case waitingForHold(DispatchWorkItem)
        /// Held: the brush overlay is being prepared or is on screen.
        case brushing
        /// The brush was cancelled with Esc while the shortcut was still held; its release does nothing.
        case cancelled
    }

    private var shortcutState: ShortcutState = .idle

    private func shortcutPressed() {
        switch shortcutState {
        case .idle, .cancelled:
            let hold = DispatchWorkItem { [weak self] in self?.beginHoldBrush() }
            shortcutState = .waitingForHold(hold)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.brushHoldDelay, execute: hold)
        case .waitingForHold, .brushing:
            break // key repeat while held
        }
    }

    private func shortcutReleased() {
        let state = shortcutState
        shortcutState = .idle
        switch state {
        case .waitingForHold(let hold):
            hold.cancel()
            handleGlobalShortcutTriggered()
        case .brushing:
            if let vm = overlayViewModel, vm.mode == .holdToBrush {
                commitOverlay(vm, clickAt: nil)
            } else {
                // Let go before the brush overlay appeared: treat it as a normal tap.
                holdBrushTask?.cancel()
                handleGlobalShortcutTriggered()
            }
        case .idle, .cancelled:
            break
        }
    }

    private func beginHoldBrush() {
        guard case .waitingForHold = shortcutState else { return }
        shortcutState = .brushing
        activeCaptureTask?.cancel()
        hideLookupPanel()
        hideOCROverlay()

        holdBrushTask = Task { @MainActor [weak self] in
            // Freeze the screen before anything of ours is drawn on it
            let shot = await TextCaptureService.shared.captureFullScreen()
            guard let self, !Task.isCancelled, case .brushing = self.shortcutState else { return }
            guard let shot else {
                // No Screen Recording permission (or capture failed): the release falls back to a normal lookup.
                return
            }
            self.presentOverlay(ScreenOCROverlayViewModel(
                mode: .holdToBrush,
                image: shot.image,
                screenFrame: shot.screenFrame,
                sourceApp: shot.sourceApp
            ))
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
                self.presentOverlay(ScreenOCROverlayViewModel(
                    mode: .scan,
                    image: fullImage,
                    screenFrame: captured.screenFrame,
                    sourceApp: captured.sourceApp,
                    words: captured.screenOCRWords
                ))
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
                self.presentOverlay(ScreenOCROverlayViewModel(
                    mode: .scan,
                    image: fullImage,
                    screenFrame: captured.screenFrame,
                    sourceApp: captured.sourceApp,
                    words: captured.screenOCRWords
                ))
            } else {
                self.popupViewModel.performLookup(captured: captured)
                self.showLookupPanel(near: captured.cursorLocation, expanded: false)
            }
        }
    }

    // MARK: - Full-Screen Word Overlay (click a word, or brush across words)

    private func presentOverlay(_ vm: ScreenOCROverlayViewModel) {
        hideOCROverlay()

        // Non-activating, so the app you were reading keeps focus (and its text selection) underneath.
        let panel = ScreenOverlayPanel(
            contentRect: vm.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        panel.contentView = ScreenOverlayHostingView(
            rootView: ScreenOCROverlayView(
                vm: vm,
                onClick: { [weak self, weak vm] point in
                    guard let self, let vm else { return }
                    if vm.word(at: point) == nil {
                        self.cancelOverlay()
                    } else {
                        self.commitOverlay(vm, clickAt: point)
                    }
                },
                onCommitBrush: { [weak self, weak vm] in
                    guard let self, let vm else { return }
                    self.commitOverlay(vm, clickAt: nil)
                },
                onCancel: { [weak self] in
                    self?.cancelOverlay()
                }
            )
        )
        panel.setFrame(vm.screenFrame, display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateCursorRects(for: panel.contentView!)
        ocrOverlayPanel = panel
        overlayViewModel = vm
        installOverlayKeyMonitor()
        vm.startRecognition()
    }

    /// Looks up what was picked on the overlay. A click looks up one word; a brush selection is looked up,
    /// translated and saved to the collection.
    private func commitOverlay(_ vm: ScreenOCROverlayViewModel, clickAt clickPoint: CGPoint?) {
        guard overlayViewModel === vm, !vm.isCommitting else { return }

        if clickPoint == nil && !vm.hasStrokes {
            // Held the shortcut but never brushed: behave like a tap.
            hideOCROverlay()
            if vm.mode == .holdToBrush { handleGlobalShortcutTriggered() }
            return
        }

        vm.isCommitting = true
        Task { @MainActor [weak self] in
            let picked = await vm.finalSelection(clickAt: clickPoint)
            guard let self, self.overlayViewModel === vm else { return } // cancelled meanwhile
            self.hideOCROverlay()
            guard let ctx = TextCaptureService.shared.captureSelectionFromOverlay(
                selectedBoxes: picked,
                allWords: vm.words,
                fullImage: vm.image,
                screenFrame: vm.screenFrame,
                sourceApp: vm.sourceApp,
                includeScreenshot: SettingsStore.shared.captureScreenshotOnLookup
            ) else { return }
            self.popupViewModel.performLookup(captured: ctx, saveToCollection: clickPoint == nil)
            self.showLookupPanel(near: ctx.cursorLocation, expanded: true)
        }
    }

    private func cancelOverlay() {
        hideOCROverlay()
        if case .brushing = shortcutState {
            shortcutState = .cancelled
        }
    }

    private func hideOCROverlay() {
        overlayViewModel?.cancelRecognition()
        overlayViewModel = nil
        ocrOverlayPanel?.orderOut(nil)
        ocrOverlayPanel = nil
        if let monitor = overlayKeyMonitor {
            NSEvent.removeMonitor(monitor)
            overlayKeyMonitor = nil
        }
    }

    /// While the overlay is key: Esc cancels (even with the shortcut's modifiers held), and the shortcut's key-up or
    /// modifier release also ends a hold, in case the global hotkey's release event never arrives.
    private func installOverlayKeyMonitor() {
        if let monitor = overlayKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        overlayKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            let hotkey = SettingsStore.shared.hotkey
            switch event.type {
            case .keyDown where event.keyCode == UInt16(kVK_Escape):
                self.cancelOverlay()
                return nil
            case .keyUp where UInt32(event.keyCode) == hotkey.keyCode:
                self.shortcutReleased()
            case .flagsChanged where !hotkey.modifiersHeld(in: event.modifierFlags):
                self.shortcutReleased()
            default:
                break
            }
            return event
        }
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