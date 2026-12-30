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

/// The look-up mode tray: its buttons work, but it never takes keyboard focus from the app being read.
final class SessionTrayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var lookupPanel: FloatingLookupPanel?
    private var ocrOverlayPanel: ScreenOverlayPanel?
    private var overlayViewModel: ScreenOCROverlayViewModel?
    private var overlayKeyMonitor: Any?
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard WordStore.shared.hasPendingPictures else { return .terminateNow }
        Task { @MainActor in
            await WordStore.shared.finishSavingPictures()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
        SettingsStore.shared.onBrushHotkeyChanged = { [weak self] newConfig in
            self?.registerBrushHotkey(newConfig)
        }

        // The Collection / Settings windows becoming active (or not) decides who gets Return/Esc in look-up mode
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSessionKeys() }
            }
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
            TextCaptureService.shared.warmUpOCR(language: SettingsStore.shared.ocrLanguage)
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
        registerBrushHotkey(SettingsStore.shared.brushHotkey)
    }

    private func registerHotkey(_ config: HotkeyConfig) {
        hotkeyManager.register(.lookup, config: config, onPress: { [weak self] in
            self?.handleGlobalShortcutTriggered()
        })
    }

    private func registerBrushHotkey(_ config: HotkeyConfig) {
        hotkeyManager.register(
            .brushPen,
            config: config,
            onPress: { [weak self] in self?.brushPenPressed() },
            onRelease: { [weak self] in self?.brushPenReleased() }
        )
    }

    // MARK: - Brush shortcut: hold the modifiers (⌃⌥) for brush mode, hold the key (D) to paint
    //
    // The first press of the full shortcut freezes the screen and shows the brush. While the modifiers stay held,
    // the key works as a pen: down paints along the pointer, up pauses so you can move elsewhere and add another
    // stroke. Releasing the modifiers turns the brushed words into a clip of the current look-up session (below).
    // Brush mode starts on the key rather than on the bare modifiers, which other apps use for their own shortcuts.

    private var brushPenIsDown = false
    private var brushCaptureTask: Task<Void, Never>?
    private var brushTracker: Timer?

    /// Whether the brush shortcut's modifiers are still held, read from the live keyboard state.
    private var brushModeHeld: Bool {
        SettingsStore.shared.brushHotkey.modifiersHeld(in: NSEvent.modifierFlags)
    }

    private func brushPenPressed() {
        brushPenIsDown = true
        if let vm = overlayViewModel, vm.mode == .brushShortcut {
            vm.setPen(down: true)
        } else if brushCaptureTask == nil {
            startBrush()
        }
    }

    private func brushPenReleased() {
        brushPenIsDown = false
        if let vm = overlayViewModel, vm.mode == .brushShortcut {
            vm.setPen(down: false)
        }
    }

    private func startBrush() {
        activeCaptureTask?.cancel()
        hideLookupPanel()
        hideOCROverlay()
        // Keep the look-up mode outline and tray out of the frozen frame
        hideSessionChrome()

        brushCaptureTask = Task { @MainActor [weak self] in
            let shot = await TextCaptureService.shared.captureFullScreen()
            guard let self else { return }
            self.brushCaptureTask = nil
            // No Screen Recording permission, or brush mode was already let go
            guard let shot, self.brushModeHeld else {
                self.showSessionChrome()
                return
            }

            let vm = ScreenOCROverlayViewModel(
                mode: .brushShortcut,
                image: shot.image,
                screenFrame: shot.screenFrame,
                sourceApp: shot.sourceApp
            )
            self.presentOverlay(vm)
            vm.trackPointer(atScreenPoint: NSEvent.mouseLocation)
            vm.setPen(down: self.brushPenIsDown)
            self.startBrushTracking(vm)
        }
    }

    /// Follows the pointer and watches the modifiers ~120 times a second while brushing. Reading the live state,
    /// rather than waiting for events, works whichever app the mouse and keyboard events are routed to.
    private func startBrushTracking(_ vm: ScreenOCROverlayViewModel) {
        stopBrushTracking()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self, weak vm] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let vm, self.overlayViewModel === vm, !vm.isCommitting else {
                    self.stopBrushTracking()
                    return
                }
                if self.brushModeHeld {
                    vm.trackPointer(atScreenPoint: NSEvent.mouseLocation)
                } else {
                    self.finishBrush(vm)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        brushTracker = timer
    }

    private func stopBrushTracking() {
        brushTracker?.invalidate()
        brushTracker = nil
    }

    /// The modifiers were released: read the brushed words (waiting for accurate OCR) and add them as a clip.
    private func finishBrush(_ vm: ScreenOCROverlayViewModel) {
        stopBrushTracking()
        vm.setPen(down: false)
        guard vm.hasStrokes else {
            hideOCROverlay()
            showSessionChrome()
            return
        }

        vm.isCommitting = true
        Task { @MainActor [weak self] in
            let picked = await vm.finalSelection(clickAt: nil)
            guard let self, self.overlayViewModel === vm else { return } // cancelled meanwhile
            self.hideOCROverlay()
            if let clip = TextCaptureService.shared.captureSelectionFromOverlay(
                selectedBoxes: picked,
                allWords: vm.words,
                fullImage: vm.image,
                screenFrame: vm.screenFrame,
                sourceApp: vm.sourceApp,
                includeScreenshot: SettingsStore.shared.captureScreenshotOnLookup
            ) {
                self.addClip(clip)
            }
            self.showSessionChrome()
        }
    }

    // MARK: - Look-up session: several brushes, one card
    //
    // After a brush, look-up mode stays on: a thin outline glows around the screen, the menu bar icon turns the accent
    // color and a tray lists the clips. Nothing covers the content and none of it takes clicks or focus, so a video
    // player keeps the mouse and Space. Brushing again adds clips — e.g. the rest of a sentence from the next
    // subtitle frame. Return translates every clip as one phrase and saves one card with the pictures stacked;
    // Esc discards. Return and Esc are taken system-wide while the session is open, except while a Muninn window is
    // in use (see `updateSessionKeys`).

    private var brushSession: BrushSession?
    private var sessionOutlinePanel: NSPanel?
    private var sessionTrayPanel: NSPanel?
    private var sessionKeysRegistered = false

    private func addClip(_ captured: CapturedContext) {
        if brushSession == nil {
            brushSession = BrushSession(screenFrame: captured.screenFrame)
            statusItem?.button?.contentTintColor = .controlAccentColor
            updateSessionKeys()
        }
        brushSession?.add(captured)
    }

    private func removeClip(_ id: BrushSession.Clip.ID) {
        brushSession?.remove(id)
        if brushSession?.isEmpty == true {
            endSession()
        } else {
            layoutSessionTray()
        }
    }

    private func saveSession() {
        guard overlayViewModel == nil, let session = brushSession,
              let captured = session.capturedContext(includeScreenshot: SettingsStore.shared.captureScreenshotOnLookup)
        else { return }
        endSession()
        popupViewModel.performLookup(captured: captured, saveToCollection: true)
        showLookupPanel(near: captured.cursorLocation, expanded: true)
    }

    private func endSession() {
        sessionOutlinePanel?.orderOut(nil)
        sessionTrayPanel?.orderOut(nil)
        sessionOutlinePanel = nil
        sessionTrayPanel = nil
        brushSession = nil
        statusItem?.button?.contentTintColor = nil
        updateSessionKeys()
    }

    /// Esc: closes the brush in progress if there is one (the session stays), otherwise discards the session.
    private func escapePressed() {
        if overlayViewModel != nil {
            hideOCROverlay()
            showSessionChrome()
        } else {
            endSession()
        }
    }

    /// Return/Esc belong to the session only while it is open and no Muninn window is in use: the lookup popup is
    /// showing, or the Collection or Settings window is the active one. In those, the keys work as usual — Return
    /// looks up what you typed, Esc closes the popup — and the session keeps its clips. Call whenever any of that
    /// changes.
    private func updateSessionKeys() {
        let muninnWindowInUse = (lookupPanel?.isVisible ?? false)
            || collectionWindow?.isKeyWindow == true
            || settingsWindow?.isKeyWindow == true
        let wanted = brushSession != nil && !muninnWindowInUse
        guard wanted != sessionKeysRegistered else { return }
        sessionKeysRegistered = wanted

        if wanted {
            let save: () -> Void = { [weak self] in self?.saveSession() }
            hotkeyManager.register(.sessionSave, config: .sessionReturn, onPress: save)
            hotkeyManager.register(.sessionSaveKeypad, config: .sessionKeypadEnter, onPress: save)
            hotkeyManager.register(.sessionCancel, config: .sessionEscape, onPress: { [weak self] in self?.escapePressed() })
        } else {
            for slot in [GlobalHotkeyManager.Slot.sessionSave, .sessionSaveKeypad, .sessionCancel] {
                hotkeyManager.unregister(slot)
            }
        }
    }

    private func hideSessionChrome() {
        sessionOutlinePanel?.orderOut(nil)
        sessionTrayPanel?.orderOut(nil)
    }

    private func showSessionChrome() {
        guard let session = brushSession, !session.isEmpty else { return }

        if sessionOutlinePanel == nil {
            let outline = NSPanel(
                contentRect: session.screenFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            outline.backgroundColor = .clear
            outline.isOpaque = false
            outline.hasShadow = false
            outline.ignoresMouseEvents = true
            // Above normal app windows, below Muninn's popup and tray
            outline.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            outline.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            outline.contentView = NSHostingView(rootView: SessionScreenOutlineView())
            sessionOutlinePanel = outline
        }

        if sessionTrayPanel == nil {
            let tray = SessionTrayPanel(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 120),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            tray.backgroundColor = .clear
            tray.isOpaque = false
            tray.hasShadow = true
            tray.level = .floating
            tray.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            tray.contentView = ScreenOverlayHostingView(
                rootView: BrushSessionTrayView(
                    session: session,
                    onRemoveClip: { [weak self] id in self?.removeClip(id) },
                    onSave: { [weak self] in self?.saveSession() },
                    onDiscard: { [weak self] in self?.endSession() }
                )
            )
            sessionTrayPanel = tray
        }

        sessionOutlinePanel?.setFrame(session.screenFrame, display: false)
        sessionOutlinePanel?.orderFrontRegardless()
        layoutSessionTray()
        sessionTrayPanel?.orderFrontRegardless()
    }

    /// Sizes the tray to its content and centers it at the top of the session's screen.
    private func layoutSessionTray() {
        guard let tray = sessionTrayPanel, let content = tray.contentView, let session = brushSession else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let screen = NSScreen.screens.first { $0.frame == session.screenFrame }
        let visible = screen?.visibleFrame ?? session.screenFrame
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12)
        tray.setFrame(NSRect(origin: origin, size: size), display: true)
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

            self.presentScan(captured)
        }
    }

    private func triggerFullScreenOCR() {
        activeCaptureTask?.cancel()
        hideLookupPanel()
        hideOCROverlay()

        activeCaptureTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let captured = await TextCaptureService.shared.scanFullScreenNow()
            guard !Task.isCancelled else { return }
            self.presentScan(captured)
        }
    }

    private func presentScan(_ captured: CapturedContext) {
        // Fast may know only English on this OS. An empty first pass must not suppress Accurate.
        if let image = captured.fullScreenImage,
           !captured.screenOCRWords.isEmpty || TextCaptureService.shared.isAccurateOCRAvailable {
            presentOverlay(ScreenOCROverlayViewModel(
                mode: .scan, image: image, screenFrame: captured.screenFrame,
                sourceApp: captured.sourceApp, words: captured.screenOCRWords
            ))
        } else {
            popupViewModel.performLookup(captured: captured)
            showLookupPanel(near: captured.cursorLocation, expanded: false)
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

        let host = ScreenOverlayHostingView(
            rootView: ScreenOCROverlayView(
                vm: vm,
                onClick: { [weak self, weak vm] point in
                    guard let self, let vm else { return }
                    if vm.word(at: point) == nil && !vm.isReadingText {
                        self.hideOCROverlay()
                    } else {
                        self.commitOverlay(vm, clickAt: point)
                    }
                },
                onCommitBrush: { [weak self, weak vm] in
                    guard let self, let vm else { return }
                    self.commitOverlay(vm, clickAt: nil)
                },
                onCancel: { [weak self] in
                    self?.escapePressed()
                }
            )
        )
        // The brush cursor belongs to the brush shortcut; the word picker keeps the normal pointer
        host.cursor = vm.mode == .brushShortcut ? .brush : nil
        panel.contentView = host
        panel.setFrame(vm.screenFrame, display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateCursorRects(for: host)
        ocrOverlayPanel = panel
        overlayViewModel = vm
        installOverlayKeyMonitor()
        vm.startRecognition()
    }

    /// Looks up what was picked on the overlay. A click looks up one word; a brush selection is looked up,
    /// translated and saved to the collection.
    private func commitOverlay(_ vm: ScreenOCROverlayViewModel, clickAt clickPoint: CGPoint?) {
        guard overlayViewModel === vm, !vm.isCommitting else { return }

        vm.isCommitting = true
        Task { @MainActor [weak self] in
            let picked = await vm.finalSelection(clickAt: clickPoint)
            guard let self, self.overlayViewModel === vm else { return } // cancelled meanwhile
            if picked.isEmpty, clickPoint == nil {
                vm.clearStrokes()
                vm.isCommitting = false
                return
            }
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

    private func hideOCROverlay() {
        stopBrushTracking()
        overlayViewModel?.cancelRecognition()
        overlayViewModel = nil
        ocrOverlayPanel?.orderOut(nil)
        ocrOverlayPanel = nil
        if let monitor = overlayKeyMonitor {
            NSEvent.removeMonitor(monitor)
            overlayKeyMonitor = nil
        }
    }

    /// Esc closes the overlay, even while the brush shortcut's modifiers are held.
    private func installOverlayKeyMonitor() {
        if let monitor = overlayKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        overlayKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            self?.escapePressed()
            return nil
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
        updateSessionKeys()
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
        popupViewModel.dismiss()
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        updateSessionKeys()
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