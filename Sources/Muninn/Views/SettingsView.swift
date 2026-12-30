import AppKit
import Carbon
import SwiftUI

final class SettingsViewModel: ObservableObject {
    static let shared = SettingsViewModel()

    enum ShortcutTarget {
        case lookup
        case brush
    }

    @Published var recordingTarget: ShortcutTarget?
    /// Why the last shortcut change was refused, shown under that shortcut.
    @Published var shortcutRejection: (target: ShortcutTarget, message: String)?
    @Published var accessibilityGranted = TextCaptureService.hasAccessibilityPermission(prompt: false)
    @Published var screenRecordingGranted = TextCaptureService.hasScreenRecordingPermission()
    @Published var isTestingAI = false
    @Published var aiTestStatus: String?
    @Published var aiTestSuccess: Bool = false
    private var keyMonitor: Any?

    func refreshPermissions() {
        accessibilityGranted = TextCaptureService.hasAccessibilityPermission(prompt: false)
        screenRecordingGranted = TextCaptureService.hasScreenRecordingPermission()
    }

    func testAI(settings: SettingsStore) {
        isTestingAI = true
        aiTestStatus = nil
        Task { @MainActor in
            let (ok, msg) = await DictionaryService.shared.testAIConnection(
                endpoint: settings.aiEndpointURL,
                model: settings.aiModelName,
                apiKey: settings.aiAPIKey
            )
            self.isTestingAI = false
            self.aiTestSuccess = ok
            self.aiTestStatus = msg
        }
    }

    func applyPreset(endpoint: String, model: String, settings: SettingsStore) {
        settings.useAIProvider = true
        settings.aiEndpointURL = endpoint
        settings.aiModelName = model
        aiTestStatus = nil
    }

    func toggleRecording(_ target: ShortcutTarget, settings: SettingsStore) {
        if recordingTarget == target {
            stopRecording()
            return
        }
        stopRecording()
        recordingTarget = target
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var carbonMods: UInt32 = 0
            if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }
            if flags.contains(.option) { carbonMods |= UInt32(optionKey) }
            if flags.contains(.control) { carbonMods |= UInt32(controlKey) }
            if flags.contains(.shift) { carbonMods |= UInt32(shiftKey) }

            guard (carbonMods & UInt32(cmdKey | optionKey | controlKey)) != 0 else {
                return nil
            }

            let keyCode = UInt32(event.keyCode)
            let title = HotkeyConfig.symbolString(keyCode: keyCode, modifiers: carbonMods)
            self.apply(HotkeyConfig(keyCode: keyCode, modifiers: carbonMods, displayTitle: title), to: target, settings: settings)
            self.stopRecording()
            return nil
        }
    }

    /// Sets a shortcut unless it is already the other one (both can't own the same keys).
    func apply(_ config: HotkeyConfig, to target: ShortcutTarget, settings: SettingsStore) {
        let other = target == .lookup ? settings.brushHotkey : settings.hotkey
        guard !config.hasSameKeys(as: other) else {
            let otherName = target == .lookup ? "brush" : "lookup"
            shortcutRejection = (target, "\(config.displayTitle) is already the \(otherName) shortcut.")
            return
        }
        shortcutRejection = nil
        switch target {
        case .lookup: settings.hotkey = config
        case .brush: settings.brushHotkey = config
        }
    }

    func stopRecording() {
        recordingTarget = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings = SettingsStore.shared
    @ObservedObject var vm = SettingsViewModel.shared

    var body: some View {
        Form {
            Section("Global Lookup Shortcut") {
                HStack {
                    Text("Current Shortcut:")
                    Spacer()
                    shortcutBadge(settings.hotkey.displayTitle, recording: vm.recordingTarget == .lookup)

                    Button(vm.recordingTarget == .lookup ? "Cancel" : "Record Custom") {
                        vm.toggleRecording(.lookup, settings: settings)
                    }
                }

                HStack(spacing: 6) {
                    Text("Presets:")
                        .foregroundColor(.secondary)
                    ForEach(HotkeyConfig.presets, id: \.displayTitle) { preset in
                        Button(preset.displayTitle) {
                            vm.stopRecording()
                            vm.apply(preset, to: .lookup, settings: settings)
                        }
                        .buttonStyle(.bordered)
                        .tint(settings.hotkey == preset ? .accentColor : nil)
                        .disabled(preset.hasSameKeys(as: settings.brushHotkey))
                        .help(preset.hasSameKeys(as: settings.brushHotkey) ? "Already the brush shortcut" : "")
                    }
                }

                rejectionNote(for: .lookup)

                Text("Press \(settings.hotkey.displayTitle) to look up the selected word or the word under the cursor.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Brush Shortcut (Phrases & Sentences)") {
                HStack {
                    Text("Current Shortcut:")
                    Spacer()
                    shortcutBadge(
                        "Hold \(settings.brushHotkey.modifierSymbols) + \(settings.brushHotkey.keySymbol)",
                        recording: vm.recordingTarget == .brush
                    )

                    Button(vm.recordingTarget == .brush ? "Cancel" : "Record Custom") {
                        vm.toggleRecording(.brush, settings: settings)
                    }
                }

                rejectionNote(for: .brush)

                let modeKeys = settings.brushHotkey.modifierSymbols
                let pen = settings.brushHotkey.keySymbol
                Text("Hold \(modeKeys), then hold \(pen) and move the pointer over words to brush them. Let go of \(pen) to pause and move somewhere else; hold \(pen) again to add more (e.g. the next line). Releasing \(modeKeys) adds what you brushed to the current card and keeps look-up mode on — a glowing outline around the screen and a clip tray at the top. You can keep using the mouse and Space (e.g. to play the next subtitle) and brush again. Press Return (or Enter) to finish: everything you brushed is translated as one sentence, saved as one card with the screenshots stacked, and shown in the result popup, and look-up mode ends. Esc discards it instead. Record the shortcut by pressing the modifiers and the pen key together.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Capture & Lookup Behavior") {
                Picker("Capture Mode", selection: $settings.captureMode) {
                    ForEach(CaptureMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }

                Toggle("Automatically save every looked-up word to collection", isOn: $settings.autoSaveLookups)
                Toggle("Capture screenshot around cursor on lookup", isOn: $settings.captureScreenshotOnLookup)
                Toggle("Use Online EN→EN Dictionaries (Free Dictionary + Wiktionary)", isOn: $settings.useOnlineDictionaryAPI)
            }

            OCRSettingsSection(language: $settings.ocrLanguage)

            Section("AI Translation & Context API (OpenAI / Gemini / DeepSeek / Ollama)") {
                Toggle("Enable AI translation alongside the dictionary", isOn: $settings.useAIProvider)

                HStack(spacing: 6) {
                    Text("Quick Fill:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("OpenAI") {
                        vm.applyPreset(endpoint: "https://api.openai.com/v1/chat/completions", model: "gpt-4o-mini", settings: settings)
                    }
                    .controlSize(.small)
                    Button("Gemini") {
                        vm.applyPreset(endpoint: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions", model: "gemini-2.5-flash", settings: settings)
                    }
                    .controlSize(.small)
                    Button("DeepSeek") {
                        vm.applyPreset(endpoint: "https://api.deepseek.com/v1/chat/completions", model: "deepseek-chat", settings: settings)
                    }
                    .controlSize(.small)
                    Button("Local Ollama") {
                        vm.applyPreset(endpoint: "http://localhost:11434/v1/chat/completions", model: "llama3.2", settings: settings)
                    }
                    .controlSize(.small)
                }

                TextField("Word language (e.g. English)", text: $settings.targetLanguage)
                TextField("Translate into (e.g. Chinese, Japanese)", text: $settings.nativeLanguage)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Custom Prompt")
                            .font(.headline)
                        Spacer()
                        Button("Reset") {
                            settings.aiPromptTemplate = SettingsStore.defaultAIPromptTemplate
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text("Placeholders: {{word}}, {{context}}, {{contextClause}}, {{targetLanguage}}, {{nativeLanguage}}")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextEditor(text: $settings.aiPromptTemplate)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 160)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor))
                        .cornerRadius(6)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                }

                TextField("API Endpoint URL", text: $settings.aiEndpointURL)
                TextField("Model Name", text: $settings.aiModelName)
                SecureField("API Key (leave blank for local Ollama)", text: $settings.aiAPIKey)
                Text("Stored in your macOS login keychain. After installing a new build, macOS may ask once to let Muninn read it — choose Always Allow.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button {
                        vm.testAI(settings: settings)
                    } label: {
                        if vm.isTestingAI {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Test API Connection")
                        }
                    }
                    .disabled(vm.isTestingAI || settings.aiEndpointURL.isEmpty)

                    if let status = vm.aiTestStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundColor(vm.aiTestSuccess ? .green : .red)
                            .lineLimit(2)
                    }
                }
            }

            Section("Anki Defaults") {
                TextField("Default Deck Name", text: $settings.defaultDeckName)
                TextField("AnkiConnect URL", text: $settings.ankiConnectURL)
            }

            Section("macOS Permissions") {
                HStack {
                    Image(systemName: vm.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(vm.accessibilityGranted ? .green : .orange)
                    VStack(alignment: .leading) {
                        Text("Accessibility")
                            .font(.subheadline.weight(.medium))
                        Text("Required to read selected text from other apps.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Grant / Open Settings") {
                        _ = TextCaptureService.hasAccessibilityPermission(prompt: true)
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                }

                HStack {
                    Image(systemName: vm.screenRecordingGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(vm.screenRecordingGranted ? .green : .orange)
                    VStack(alignment: .leading) {
                        Text("Screen Recording")
                            .font(.subheadline.weight(.medium))
                        Text("Required for full-screen OCR, cursor OCR, and saving card screenshots.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Grant / Open Settings") {
                        TextCaptureService.requestScreenRecordingPermission()
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    }
                }

                Button("Refresh Permission Status") {
                    vm.refreshPermissions()
                }
            }

            Section("About Muninn") {
                LabeledContent("Version", value: versionLabel)
                    .textSelection(.enabled)
                LabeledContent("Author", value: "lysias cheng")
                if let repository = URL(string: "https://github.com/leuas/Muninn") {
                    LabeledContent("GitHub") {
                        Link("leuas/Muninn", destination: repository)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 680)
        .onDisappear { vm.stopRecording() }
    }

    private var versionLabel: String {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return "Development build"
        }
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            return version
        }
        return "\(version) (\(build))"
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func shortcutBadge(_ title: String, recording: Bool) -> some View {
        Text(recording ? "Press keys…" : title)
            .font(.system(.body, design: .monospaced).bold())
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(recording ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor))
            .cornerRadius(6)
    }

    @ViewBuilder
    private func rejectionNote(for target: SettingsViewModel.ShortcutTarget) -> some View {
        if let rejection = vm.shortcutRejection, rejection.target == target {
            Text(rejection.message)
                .font(.caption)
                .foregroundColor(.orange)
        }
    }
}

private struct OCRSettingsSection: View {
    @Binding var language: OCRLanguage
    @ObservedObject private var status = OCRStatus.shared
    @AppStorage(AccurateOCRRecord.retestKey) private var retestNextLaunch = false

    var body: some View {
        let model = status.model
        Section("On-Device Text Recognition (OCR)") {
            Picker("OCR Language", selection: $language) {
                ForEach(OCRLanguage.allCases, id: \.self) { language in
                    Text(language.title).tag(language)
                }
            }
            Text("Vision also reads English when supported. This setting is independent of AI translation.")
                .font(.caption)
                .foregroundColor(.secondary)

            LabeledContent("Model status") {
                if model.isLoading {
                    ProgressView().controlSize(.small)
                    Text("Loading Accurate…")
                } else if model.accurate == nil {
                    Text("Fast fallback")
                } else if !model.active.supports(model.language) {
                    Text("Language fallback")
                } else {
                    Text("Accurate ready")
                }
            }
            LabeledContent("Active OCR", value: description(of: model.active, language: model.language))
            if model.accurate != nil {
                LabeledContent("Fast preview", value: description(of: model.fast, language: model.language))
            }
            LabeledContent("Last recognition", value: status.lastRecognitionMilliseconds.map {
                String(format: "%.0f ms", $0)
            } ?? "—")

            Group {
                if case let .ready(profile) = model.phase, model.accurate == nil {
                    Text("Accurate revision \(profile.revision) can’t read \(model.language.title). You can schedule a retest below.")
                } else if case .unavailable = model.phase {
                    Text("Accurate OCR is unavailable this launch. Muninn will try any remaining compatible revision on the next launch.")
                }
                if !model.active.supports(model.language) {
                    Text("Vision doesn’t list \(model.language.title) for the active model. Using \(model.active.supports(.english) ? "English" : "the Vision default") instead.")
                }
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Toggle("Retest Accurate OCR on next launch", isOn: $retestNextLaunch)
                .disabled(model.isLoading)
            Text("Restarts model checks from revision 3. Vision can safely test only one accurate revision per launch.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func description(of profile: OCRProfile, language: OCRLanguage) -> String {
        let languages = profile.languages(for: language).joined(separator: " + ")
        let mode = profile.level == .accurate ? "Accurate" : "Fast"
        return "\(mode) · revision \(profile.revision) · \(languages.isEmpty ? "Vision default" : languages)"
    }
}
