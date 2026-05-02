import AppKit
import SwiftUI

/// F-6: Profile editor + settings window. Opened from the menu bar.
/// Edits the 5 persona facts inline, the bias default, daily budget cap,
/// and the deny-listed apps.
@MainActor
final class SettingsWindow {
    private var window: NSWindow?

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(onClose: { [weak self] in self?.window?.close() })
        let host = NSHostingView(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        w.title = "Maestro Settings"
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.appearance = NSAppearance(named: .aqua)
        w.contentView = host
        w.center()
        w.delegate = WindowDelegateBox.shared
        WindowDelegateBox.shared.onClose = { [weak self] in self?.window = nil }
        self.window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Tiny shim to handle window close → release reference.
@MainActor
final class WindowDelegateBox: NSObject, NSWindowDelegate {
    static let shared = WindowDelegateBox()
    var onClose: () -> Void = {}
    func windowWillClose(_ notification: Notification) { onClose() }
}

struct SettingsView: View {
    var onClose: () -> Void = {}

    @State private var personaText: String = ""
    @State private var bias: Double = Double(UserDefaults.standard.integer(forKey: "maestro.bias") == 0 ? 70 : UserDefaults.standard.integer(forKey: "maestro.bias"))
    @State private var dailyBudget: Double = {
        let v = UserDefaults.standard.double(forKey: "maestro.dailyBudgetUSD")
        return v == 0 ? 5.0 : v
    }()
    @State private var denyList: String = UserDefaults.standard.string(forKey: "maestro.denyList") ?? "1Password\nKeePassXC\nbankofamerica.com\nchase.com"
    @State private var saveStatus: String = ""

    private let sky        = Color(red: 0.05, green: 0.55, blue: 0.92)
    private let bg         = Color(red: 0.97, green: 0.98, blue: 1.00)
    private let inkPrimary = Color(red: 0.06, green: 0.13, blue: 0.24) // slate-900
    private let inkBody    = Color(red: 0.20, green: 0.33, blue: 0.49) // slate-700
    private let inkMuted   = Color(red: 0.40, green: 0.50, blue: 0.62) // slate-500
    private let cardBG     = Color.white
    private let editorBG   = Color(red: 1.00, green: 1.00, blue: 1.00)
    private let editorInk  = Color(red: 0.06, green: 0.13, blue: 0.24)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header

                section(title: "Persona facts", subtitle: "5 markdown bullets — edited daily by Maestro, editable here.") {
                    TextEditor(text: $personaText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(editorInk)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 160)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(editorBG))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5))
                }

                section(title: "Default bias toward canon", subtitle: "Slider on the bubble overrides this per-tick.") {
                    HStack {
                        Text("0").font(.system(size: 10)).foregroundColor(inkMuted)
                        Slider(value: $bias, in: 0...100, step: 1).tint(sky)
                        Text("100").font(.system(size: 10)).foregroundColor(inkMuted)
                        Text("ƒ\(Int(bias))")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(inkPrimary)
                            .frame(width: 50, alignment: .trailing)
                    }
                }

                section(title: "Daily budget (USD)", subtitle: "Maestro pauses for the day above this.") {
                    HStack {
                        Text("$").foregroundColor(inkBody)
                        TextField("5.00", value: $dailyBudget, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .foregroundColor(inkPrimary)
                            .frame(width: 100)
                        Spacer()
                        Text("Today: $\(String(format: "%.2f", todaySpend()))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(inkMuted)
                    }
                }

                section(title: "Deny list", subtitle: "Apps and URL hosts where Maestro stays quiet. One per line.") {
                    TextEditor(text: $denyList)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(editorInk)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 90)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(editorBG))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5))
                }

                HStack {
                    Button("Show audit log") { AuditLog().revealInEditor() }
                    Button("Open vault folder") {
                        NSWorkspace.shared.open(CanonBrain.root)
                    }
                    Spacer()
                    if !saveStatus.isEmpty {
                        Text(saveStatus).font(.system(size: 11)).foregroundColor(inkMuted)
                    }
                    Button("Cancel") { onClose() }
                    Button("Save") { save() }
                        .keyboardShortcut(.return)
                        .buttonStyle(.borderedProminent)
                        .tint(sky)
                }
                .padding(.top, 8)
            }
            .padding(28)
        }
        .background(bg)
        .preferredColorScheme(.light)
        .onAppear(perform: load)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("MAESTRO")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .tracking(2.0)
                .foregroundColor(sky)
            Text("Settings")
                .font(.system(size: 28, weight: .light, design: .serif)).italic()
                .foregroundColor(inkPrimary)
            Text("All edits write to ~/CanonBrain/. Nothing leaves your Mac.")
                .font(.system(size: 11))
                .foregroundColor(inkMuted)
        }
    }

    @ViewBuilder
    private func section<Content: View>(title: String, subtitle: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(inkPrimary)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundColor(inkMuted)
            content()
        }
    }

    private func load() {
        personaText = (try? String(contentsOf: CanonBrain.personaFile, encoding: .utf8)) ?? "- (no persona on file)\n"
    }

    private func save() {
        try? personaText.write(to: CanonBrain.personaFile, atomically: true, encoding: .utf8)
        UserDefaults.standard.set(Int(bias), forKey: "maestro.bias")
        UserDefaults.standard.set(dailyBudget, forKey: "maestro.dailyBudgetUSD")
        UserDefaults.standard.set(denyList, forKey: "maestro.denyList")
        saveStatus = "Saved \(timeString())"
    }

    private func todaySpend() -> Double {
        let url = CanonBrain.audit.appendingPathComponent("spend.jsonl")
        guard let data = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = .current
        let today = df.string(from: Date())
        var total = 0.0
        for line in data.split(separator: "\n") {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let ts = obj["ts"] as? String,
                  let usd = obj["usd"] as? Double else { continue }
            if ts.hasPrefix(today) { total += usd }
        }
        return total
    }

    private func timeString() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
