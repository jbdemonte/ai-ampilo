import SwiftUI
import AppKit
import Darwin
import Observation
import AIUsageCore

@main struct AIUsageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        MenuBarExtra(isInserted: Binding(get: { !delegate.store.settings.perAccountMenu || delegate.store.enabledAccounts.isEmpty }, set: { _ in })) {
            PopoverView(store: delegate.store).id(delegate.store.settings.language)
        } label: { MenuBarLabel(store: delegate.store) }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView(store: delegate.store).id(delegate.store.settings.language)
                .background(SettingsWindowActivation())
        }
    }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = UsageStore()
    private var statusItems: [UUID: NSStatusItem] = [:]
    private var popovers: [UUID: NSPopover] = [:]
    private var terminating = false
    private var terminationReady = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Task {
            await store.start(); observe(); syncStatusItems()
            if CommandLine.arguments.contains("--render-context") {
                do { try await DemoScreenshots.capture(store: store) }
                catch {
                    fputs("Could not capture the demo desktop. Check screen recording permission and available menu bar space.\n", stderr)
                    await store.stop(); Darwin.exit(EXIT_FAILURE)
                }
                await store.stop(); Darwin.exit(EXIT_SUCCESS)
            }
            if CommandLine.arguments.contains("--render-demo") {
                await renderDemo(); await store.stop()
                // The command-line renderer must exit even when AppKit vetoes termination.
                Darwin.exit(EXIT_SUCCESS)
            }
        }
    }
    private func observe() {
        withObservationTracking {
            _ = store.settings; _ = store.accounts; _ = store.states; _ = store.now
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.syncStatusItems(); self?.observe() }
        }
    }
    private func syncStatusItems() {
        let visible = store.settings.perAccountMenu ? store.enabledAccounts : []
        for id in Array(statusItems.keys) where !visible.contains(where: { $0.id == id }) {
            if let item = statusItems.removeValue(forKey: id) { NSStatusBar.system.removeStatusItem(item) }
            popovers.removeValue(forKey: id)?.close()
        }
        for account in visible {
            let item = statusItems[account.id] ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button?.image = NSImage(systemSymbolName: account.provider.symbol, accessibilityDescription: account.provider.title)
            item.button?.image?.isTemplate = true; item.button?.imagePosition = .imageLeading
            let usage = store.states[account.id]?.usage
            let title = NSMutableAttributedString(string: " " + account.label, attributes: [.foregroundColor: NSColor.labelColor])
            // Computed before the showPercent block: the tooltip and the accessibility value use it even when percentages are hidden.
            let values = usage?.balances == nil ? (usage?.menuBarValues(provider: account.provider, claudeWindows: store.settings.claudeMenuBarWindowsShown, at: store.now) ?? []) : []
            if account.provider.isServer {
                // No fictitious percentage for a server: the name plus a stale or error marker.
                if let snapshot = usage?.server {
                    if store.states[account.id]?.isOK != true || !snapshot.hasSuccess {
                        title.append(NSAttributedString(string: " !", attributes: [.foregroundColor: NSColor.systemRed]))
                    } else if snapshot.sources.contains(where: { $0.state == .stale || $0.state == .error }) {
                        title.append(NSAttributedString(string: " …", attributes: [.foregroundColor: NSColor.systemOrange]))
                    }
                } else { title.append(NSAttributedString(string: " —")) }
            } else if store.settings.showPercent {
                if let balances = usage?.balances {
                    if let first = balances.first {
                        let color: NSColor = usage?.balanceAvailable == false ? .systemRed : .labelColor
                        title.append(NSAttributedString(string: " " + formatBalance(first), attributes: [.foregroundColor: color]))
                    } else {
                        title.append(NSAttributedString(string: " —", attributes: [.foregroundColor: NSColor.systemRed]))
                    }
                } else if values.isEmpty {
                    title.append(NSAttributedString(string: " —"))
                } else {
                    title.append(NSAttributedString(string: " "))
                    for (index, value) in values.enumerated() {
                        if index > 0 { title.append(NSAttributedString(string: " - ", attributes: [.foregroundColor: NSColor.secondaryLabelColor])) }
                        let color: NSColor = value.tone == .critical ? .systemRed : value.tone == .warning ? .systemOrange : .labelColor
                        title.append(NSAttributedString(string: value.text, attributes: [.foregroundColor: color]))
                    }
                }
            }
            item.button?.attributedTitle = title
            if account.provider.isServer {
                let serverSummary = serverSpokenSummary(usage, stale: store.states[account.id]?.isOK != true)
                item.button?.toolTip = account.displayName + " — " + serverSummary
                item.button?.setAccessibilityValue(serverSummary)
            } else if account.provider.usesAPIKey {
                let summary = balanceSummary(usage)
                item.button?.toolTip = account.displayName + " — " + summary
                item.button?.setAccessibilityValue(summary)
            } else {
                let resetNote = values.contains { $0.unconfirmed } ? " — " + L("Réinitialisation non confirmée") : ""
                item.button?.toolTip = account.displayName + " — " + L("Quota restant") + resetNote
                let spoken: String
                if values.isEmpty { spoken = "—" + resetNote }
                else if values[0].label == nil { spoken = values[0].text + resetNote }
                else { spoken = values.map(spokenMenuBarValue).joined(separator: ", ") }
                item.button?.setAccessibilityValue(spoken)
            }
            item.button?.target = self; item.button?.action = #selector(toggleAccount(_:))
            item.button?.identifier = NSUserInterfaceItemIdentifier(account.id.uuidString)
            statusItems[account.id] = item
        }
    }
    @objc private func toggleAccount(_ sender: NSStatusBarButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        let popover = popovers[id] ?? NSPopover(); popovers[id] = popover
        if popover.isShown { popover.close(); return }
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PopoverView(store: store, only: id))
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReady { return .terminateNow }
        guard !terminating else { return .terminateCancel }; terminating = true
        // Returning .terminateLater from a MainActor task enters AppKit's nested event loop
        // while that task still owns the executor, starving our async cleanup.
        Task {
            await store.stop(); terminationReady = true
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        return .terminateCancel
    }
    private func renderDemo() async {
        let directory = store.paths.root.appendingPathComponent("screenshots")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let language = store.settings.language
        store.settings.language = AppLanguage.english.rawValue
        await render(MenuBarLabel(store: store), name: "menubar", size: NSSize(width: 520, height: 30), directory: directory, fitContent: true)
        await render(PopoverView(store: store).environment(\.colorScheme, .light), name: "popover-light", size: NSSize(width: 320, height: 620), directory: directory, fitContent: true)
        await render(PopoverView(store: store).environment(\.colorScheme, .dark), name: "popover-dark", size: NSSize(width: 320, height: 620), directory: directory, fitContent: true)
        await render(SettingsView(store: store), name: "settings", size: NSSize(width: 650, height: 570), directory: directory)
        await render(AccountsTab(store: store).padding(16), name: "settings-accounts", size: NSSize(width: 650, height: 280), directory: directory)
        await render(AdvancedTab(store: store).padding(16), name: "settings-advanced", size: NSSize(width: 650, height: 530), directory: directory)
        for language in [AppLanguage.french, .italian, .spanish, .german, .portuguese] {
            store.settings.language = language.rawValue
            await render(PopoverView(store: store), name: "popover-" + language.rawValue, size: NSSize(width: 320, height: 620), directory: directory, fitContent: true)
        }
        store.settings.language = "de"
        await render(SettingsView(store: store), name: "settings-de", size: NSSize(width: 650, height: 570), directory: directory)
        store.settings.language = AppLanguage.english.rawValue
        await render(AccountEditor(store: store, account: Account(provider: .cursor)), name: "cursor-permission", size: NSSize(width: 578, height: 400), directory: directory, fitContent: true)
        if let claude = store.accounts.first(where: { $0.provider == .claude }) {
            let samples = await store.history(for: claude.id, since: .distantPast)
            let preset = HistoryPreset(samples: [claude.id: samples], range: .h24, mode: .remaining,
                                       now: samples.last?.t ?? Date())
            await render(HistoryView(store: store, account: claude.id, preset: preset), name: "history-light", size: NSSize(width: 760, height: 540), directory: directory)
            await render(HistoryView(store: store, account: claude.id, preset: preset), name: "history-dark", size: NSSize(width: 760, height: 540), directory: directory)
        }
        let enabledAccounts = store.enabledAccounts
        var allSamples: [UUID: [HistorySample]] = [:]
        for account in enabledAccounts {
            allSamples[account.id] = await store.history(for: account.id, since: .distantPast)
        }
        let allNow = enabledAccounts.compactMap { allSamples[$0.id]?.last?.t }.max() ?? Date()
        let allPreset = HistoryPreset(samples: allSamples, range: .h24, mode: .remaining,
                                      now: allNow, scope: HistoryScope.all, layout: .stacked)
        await render(HistoryView(store: store, account: nil, preset: allPreset), name: "history-all-light", size: NSSize(width: 760, height: 640), directory: directory)
        await render(HistoryView(store: store, account: nil, preset: allPreset), name: "history-all-dark", size: NSSize(width: 760, height: 640), directory: directory)
        // Tokens: the demo server ramps its counters over the 30 demo days, so one baseline
        // reading before the range plus the samples inside it give a coherent curve offline.
        if let server = store.accounts.first(where: { $0.provider.isServer }) {
            let all = await store.history(for: server.id, since: .distantPast)
            let tokenNow = all.last?.t ?? Date()
            let start = tokenNow.addingTimeInterval(-86400)
            var refs: [UUID: HistorySample] = [:]
            if let baseline = all.last(where: { $0.t < start }) { refs[server.id] = baseline }
            let tokenPreset = HistoryPreset(samples: [server.id: all.filter { $0.t >= start }], range: .h24,
                                            mode: .remaining, now: tokenNow, scope: .account(server.id),
                                            layout: .stacked, measure: .tokens, baselines: refs,
                                            tokenMode: .interval)
            await render(HistoryView(store: store, account: server.id, preset: tokenPreset),
                         name: "history-tokens-light", size: NSSize(width: 760, height: 540), directory: directory)
            await render(HistoryView(store: store, account: server.id, preset: tokenPreset),
                         name: "history-tokens-dark", size: NSSize(width: 760, height: 540), directory: directory)
        }
        store.settings.language = language
    }
    private func render<V: View>(_ view: V, name: String, size: NSSize, directory: URL, fitContent: Bool = false) async {
        let window = NSWindow(contentRect: NSRect(origin: .init(x: 50, y: 50), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let dark = name.contains("dark")
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.background(dark ? Color(nsColor: .darkGray) : .white))
        window.contentView = host; window.setContentSize(size); window.orderFrontRegardless()
        if fitContent { window.setContentSize(host.fittingSize) }
        try? await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) { try? data.write(to: directory.appendingPathComponent(name + ".png")) }
        }
        window.close()
    }
}
