import AppKit
import Carbon
import SwiftUI

final class SettingsViewModel: ObservableObject {
    static let shared = SettingsViewModel()

    @Published var isRecordingHotkey = false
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

    func toggleRecording(settings: SettingsStore) {
        if isRecordingHotkey {
            stopRecording()
            return
        }
        isRecordingHotkey = true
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
            settings.hotkey = HotkeyConfig(keyCode: keyCode, modifiers: carbonMods, displayTitle: title)
            self.stopRecording()
            return nil
        }
    }

    func stopRecording() {
        isRecordingHotkey = false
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
                    Text(vm.isRecordingHotkey ? "Press keys…" : settings.hotkey.displayTitle)
                        .font(.system(.body, design: .monospaced).bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(vm.isRecordingHotkey ? Color.accentColor.opacity(0.2) : Color(nsColor: .controlBackgroundColor))
                        .cornerRadius(6)

                    Button(vm.isRecordingHotkey ? "Cancel" : "Record Custom") {
                        vm.toggleRecording(settings: settings)
                    }
                }

                HStack(spacing: 6) {
                    Text("Presets:")
                        .foregroundColor(.secondary)
                    ForEach(HotkeyConfig.presets, id: \.displayTitle) { preset in
                        Button(preset.displayTitle) {
                            vm.stopRecording()
                            settings.hotkey = preset
                        }
                        .buttonStyle(.bordered)
                        .tint(settings.hotkey == preset ? .accentColor : nil)
                    }
                }

                Text("Tap \(settings.hotkey.displayTitle) to look up the word under the cursor. Hold it to get a brush: paint over a phrase or sentence, then release to translate it and save it to your collection.")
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
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 680)
        .onDisappear { vm.stopRecording() }
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
