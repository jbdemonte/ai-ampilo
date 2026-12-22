import AppKit
import SwiftUI
import Observation
import AIUsageCore

/// Let the native status button handle every click, including clicks on the SwiftUI text.
private final class StatusLabelHost: NSHostingView<MenuBarLabel> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor final class MenuBarController: NSObject {
    private struct Toggle {
        let accountID: UUID
        let field: MenuBarField
    }

    private let store: UsageStore
    private var sharedItem: NSStatusItem?
    private var accountItems: [NSStatusItem] = []
    private var sharedLabel: StatusLabelHost?
    private weak var anchor: NSStatusBarButton?
    private var popover: NSPopover?

    init(store: UsageStore) { self.store = store }

    func start() {
        withObservationTracking {
            syncStatusItems()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.start() }
        }
    }

    private func syncStatusItems() {
        let accounts = store.settings.perAccountMenu ? store.enabledAccounts : []
        while accountItems.count > accounts.count {
            let item = accountItems.removeLast()
            if item.button === anchor { closePopover() }
            NSStatusBar.system.removeStatusItem(item)
        }
        if accounts.isEmpty {
            let item = sharedItem ?? makeStatusItem()
            sharedItem = item
            updateShared(item)
            return
        }
        if let sharedItem {
            closePopover()
            NSStatusBar.system.removeStatusItem(sharedItem)
            self.sharedItem = nil
            sharedLabel = nil
        }
        // AppKit inserts new buttons on the left. Keep their positions and bind each
        // button to the account now occupying that slot, including its click target.
        for (index, account) in accounts.reversed().enumerated() {
            if index == accountItems.count { accountItems.append(makeStatusItem()) }
            guard let button = accountItems[index].button else { continue }
            let id = NSUserInterfaceItemIdentifier(account.id.uuidString)
            if button === anchor, button.identifier != id { closePopover() }
            button.identifier = id
            update(button, entry: MenuBarEntry(account: account, store: store))
        }
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(clicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        return item
    }

    private func updateShared(_ item: NSStatusItem) {
        guard let button = item.button else { return }
        let label = MenuBarLabel(store: store)
        let host: StatusLabelHost
        if let sharedLabel {
            host = sharedLabel
            host.rootView = label
        } else {
            host = StatusLabelHost(rootView: label)
            host.autoresizingMask = [.width, .height]
            button.addSubview(host)
            button.setAccessibilityChildren([])
            sharedLabel = host
        }
        item.length = ceil(host.fittingSize.width) + 12
        host.frame = button.bounds
        button.toolTip = label.accessibilitySummary
        button.setAccessibilityLabel(label.accessibilityTitle)
        button.setAccessibilityValue(label.accessibilitySummary)
    }

    private func update(_ button: NSStatusBarButton, entry: MenuBarEntry) {
        let account = entry.account
        button.image = NSImage(systemSymbolName: account.provider.symbol, accessibilityDescription: account.provider.title)
        button.image?.isTemplate = true
        button.imagePosition = .imageLeading
        let title = NSMutableAttributedString(string: " " + account.label, attributes: [.foregroundColor: NSColor.labelColor])
        if (store.settings.showPercent || account.provider.isServer), !entry.parts.isEmpty {
            title.append(NSAttributedString(string: " "))
            for part in entry.parts {
                let color: NSColor = switch part.tone {
                case .critical: .systemRed
                case .warning: .systemOrange
                case .normal: .labelColor
                case nil: .secondaryLabelColor
                }
                title.append(NSAttributedString(string: part.text, attributes: [.foregroundColor: color]))
            }
        }
        button.attributedTitle = title
        button.toolTip = account.displayName + (entry.individualHelp.isEmpty ? "" : " — " + entry.individualHelp)
        button.setAccessibilityLabel(account.displayName)
        button.setAccessibilityValue(entry.individualValue)
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let id: UUID?
        if sender === sharedItem?.button {
            id = nil
        } else {
            guard let raw = sender.identifier?.rawValue, let accountID = UUID(uuidString: raw),
                  store.enabledAccounts.contains(where: { $0.id == accountID }) else { return }
            id = accountID
        }
        let event = NSApp.currentEvent
        let secondary = event?.type == .rightMouseUp ||
            (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        let wasOpen = popover?.isShown == true && sender === anchor
        closePopover()
        if secondary {
            let origin = NSPoint(x: sender.bounds.minX, y: sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY)
            contextMenu(for: id).popUp(positioning: nil, at: origin, in: sender)
        } else if !wasOpen {
            let panel = NSPopover()
            panel.behavior = .transient
            panel.contentViewController = NSHostingController(rootView: PopoverView(store: store, only: id)
                .id(store.settings.language))
            anchor = sender
            popover = panel
            panel.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    private func closePopover() {
        popover?.close()
        popover = nil
        anchor = nil
    }

    private func contextMenu(for id: UUID?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for account in store.enabledAccounts where id == nil || account.id == id {
            let entry = MenuBarEntry(account: account, store: store)
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(.sectionHeader(title: account.displayName))
            if account.provider.isServer {
                menu.addItem(withTitle: entry.summary, action: nil, keyEquivalent: "").isEnabled = false
            }
            for choice in entry.choices {
                let item = menu.addItem(withTitle: choice.title, action: #selector(toggle(_:)), keyEquivalent: "")
                item.target = self
                item.state = choice.visible ? .on : .off
                item.isEnabled = choice.enabled
                item.representedObject = Toggle(accountID: account.id, field: choice.field)
            }
        }
        if menu.items.isEmpty {
            menu.addItem(withTitle: store.areAccountsUnread ? ErrorKind.storage.message : L("Ajoutez un compte dans les réglages."), action: nil, keyEquivalent: "").isEnabled = false
        }
        return menu
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard sender.isEnabled, let action = sender.representedObject as? Toggle,
              store.enabledAccounts.contains(where: { $0.id == action.accountID }) else { return }
        store.settings.setMenuBarVisibility(sender.state != .on, of: action.field, for: action.accountID)
    }
}
