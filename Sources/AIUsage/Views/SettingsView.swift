import SwiftUI
import ServiceManagement
import AIUsageCore

// A menu bar app may open its Settings scene without becoming the active app.
// Capture the actual scene window so first opening and subsequent openings both focus it.
struct SettingsWindowActivation: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("AIUsageSettings")
    static func bringToFront(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    final class WindowReader: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.identifier = SettingsWindowActivation.identifier
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                SettingsWindowActivation.bringToFront(window)
            }
        }
    }
    func makeNSView(context: Context) -> WindowReader { WindowReader() }
    func updateNSView(_ nsView: WindowReader, context: Context) {}
}

struct SettingsView: View {
    @Bindable var store: UsageStore
    var body: some View {
        VStack {
            if store.areSettingsUnread { Text(ErrorKind.storage.message).font(.caption).foregroundStyle(.red) }
            tabs.disabled(store.areSettingsUnread)
        }.padding(16).frame(width: 610, height: 530).withoutFocusRings()
    }
    private var tabs: some View {
        TabView {
            GeneralTab(store: store).tabItem { Label(L("Général"), systemImage: "gearshape") }
            AccountsTab(store: store).tabItem { Label(L("Comptes"), systemImage: "person.2") }
            AdvancedTab(store: store).tabItem { Label(L("Avancé"), systemImage: "slider.horizontal.3") }
        }
    }
}
struct GeneralTab: View {
    @Bindable var store: UsageStore
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var error: String?
    var body: some View {
        Form {
            Section(L("Actualisation")) {
                Picker(L("Intervalle"), selection: $store.settings.interval) {
                    ForEach([60, 120, 300, 600, 900, 1800], id: \.self) { seconds in Text("\(seconds / 60) min").tag(Double(seconds)) }
                }
                Toggle(L("Afficher le pourcentage dans la barre"), isOn: $store.settings.showPercent)
                Toggle(L("Activer les couleurs dans la barre des menus"), isOn: $store.settings.menuBarColorsEnabled)
                Toggle(isOn: $store.settings.subscriptionCreditsEnabled) {
                    Text(L("Afficher le solde de crédits des abonnements"))
                    if store.accounts.contains(where: { $0.provider == .claude }) {
                        Text(L("Le solde Claude peut nécessiter une requête supplémentaire auprès d’Anthropic."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(L("Un élément de barre par compte"), isOn: $store.settings.perAccountMenu)
            }
            if store.accounts.contains(where: { $0.provider == .claude }) {
                Section(L("Fenêtres Claude dans la barre")) {
                    ForEach(ClaudeMenuBarWindow.allCases, id: \.self) { window in
                        Toggle(claudeWindowLabel(window), isOn: Binding(
                            get: { store.settings.claudeMenuBarSelection.contains(window) },
                            set: { on in
                                var selection = store.settings.claudeMenuBarSelection
                                if on { selection.insert(window) } else { selection.remove(window) }
                                store.settings.claudeMenuBarSelection = selection
                            }))
                            .disabled(window == .extraUsage && !store.settings.extraUsage)
                    }
                    Text(L("Si aucune fenêtre choisie n’est disponible, la barre affiche la valeur la plus basse.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(L("Notifications")) {
                Toggle(L("Alerte à 20 % restants"), isOn: $store.settings.notify80)
                Toggle(L("Alerte quand le quota est épuisé"), isOn: $store.settings.notify100)
            }
            Section {
                Toggle(L("Lancer à l’ouverture de session"), isOn: Binding(get: { loginStatus == .enabled }, set: { enabled in
                    do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                    catch { self.error = L("Impossible de modifier le lancement automatique") }
                    loginStatus = SMAppService.mainApp.status
                }))
                if loginStatus == .requiresApproval {
                    Button(L("Autoriser dans les Réglages Système…")) { SMAppService.openSystemSettingsLoginItems() }
                }
                if !AppInstallation.isInApplications(Bundle.main.bundleURL) {
                    Text(L("Placez l’app dans /Applications pour le lancement automatique.")).font(.caption).foregroundStyle(.secondary)
                }
                Picker(L("Langue"), selection: Binding(get: {
                    AppLanguage(rawValue: store.settings.language)?.rawValue ?? AppLanguage.systemSetting
                }, set: { store.settings.language = $0 })) {
                    Text(L("Système")).tag(AppLanguage.systemSetting)
                    Divider()
                    ForEach(AppLanguage.allCases, id: \.rawValue) { language in
                        Text(language.nativeName).tag(language.rawValue)
                    }
                }
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
            }
        }.formStyle(.grouped).onAppear { loginStatus = SMAppService.mainApp.status }
    }
}
func claudeWindowLabel(_ window: ClaudeMenuBarWindow) -> String {
    switch window {
    case .session: L("Session 5 h")
    case .weekly: L("Semaine")
    case .weeklyScoped: L("Semaine par modèle ou service")
    case .extraUsage: L("Crédits supplémentaires")
    }
}
struct AccountsTab: View {
    @Bindable var store: UsageStore
    @State private var selection: UUID?
    @State private var editing: Account?
    private var selectedIndex: Int? { store.accounts.firstIndex { $0.id == selection } }

    func moveAccounts(from source: IndexSet, to destination: Int) {
        var latest = store.accounts
        latest.move(fromOffsets: source, toOffset: destination)
        store.commitAccounts(latest)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            List(selection: $selection) {
                ForEach(store.accounts) { account in
                    HStack {
                        Toggle("", isOn: Binding(get: { store.accounts.first { $0.id == account.id }?.enabled ?? false }, set: { enabled in var copy = account; copy.enabled = enabled; store.update(copy) }))
                            .toggleStyle(.checkbox).labelsHidden()
                        Image(systemName: account.provider.symbol).frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(account.displayName).fontWeight(.medium)
                            if account.provider.usesAPIKey {
                                if account.apiKeySource == .keychainItem, let service = account.apiKeychainService, !service.isEmpty {
                                    Text(L("Trousseau") + " : " + service).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                } else {
                                    Text(L("Clé enregistrée dans le trousseau")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            } else if account.provider.isServer {
                                Text(serverModeLabel(account.server?.mode ?? .automatic))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            } else {
                                Text(store.states[account.id]?.usage?.identity?.email ?? account.configPath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Text(store.states[account.id]?.message ?? L("Connecté")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }.padding(.vertical, 5).tag(account.id)
                        .contextMenu { Button(L("Modifier…")) { editing = account }; Button(L("Supprimer")) { Task { await store.remove(account.id) } } }
                }.onMove(perform: moveAccounts)
            }.border(.quaternary)
            HStack {
                Menu {
                    ForEach(Provider.allCases, id: \.self) { provider in
                        Button(provider.title) {
                            var account = Account(provider: provider, label: L("Perso"))
                            if provider.usesAPIKey { account.apiKeySource = .stored }
                            if provider.supportsConfigDirectory && store.accounts.contains(where: { $0.provider == provider && $0.configDirMode == .cliDefault }) {
                                account.configDirMode = .dedicated
                                account.configDir = store.paths.file("accounts/\(account.id)/\(provider.rawValue)")
                            }
                            editing = account
                        }.disabled(!provider.supportsMultipleAccounts && store.accounts.contains { $0.provider == provider })
                    }
                } label: { Image(systemName: "plus") }.frame(width: 42).help(L("Ajouter un compte"))
                Button {
                    if let id = selection {
                        Task { await store.remove(id); if !store.accounts.contains(where: { $0.id == id }) { selection = nil } }
                    }
                } label: { Image(systemName: "minus") }.disabled(selection == nil)
                Button {
                    if let index = selectedIndex, index > 0 {
                        moveAccounts(from: IndexSet(integer: index), to: index - 1)
                    }
                } label: { Image(systemName: "arrow.up") }
                .disabled((selectedIndex ?? 0) == 0)
                .help(L("Monter le compte")).accessibilityLabel(L("Monter le compte"))
                Button {
                    if let index = selectedIndex, index + 1 < store.accounts.count {
                        moveAccounts(from: IndexSet(integer: index), to: index + 2)
                    }
                } label: { Image(systemName: "arrow.down") }
                .disabled((selectedIndex ?? store.accounts.count) >= store.accounts.count - 1)
                .help(L("Descendre le compte")).accessibilityLabel(L("Descendre le compte"))
                Spacer()
                Button(L("Modifier…")) { editing = store.accounts.first { $0.id == selection } }.disabled(selection == nil)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Pour changer l’ordre dans la barre des menus, faites glisser une ligne ou sélectionnez-la et cliquez sur ↑ ou ↓."))
                Text(L("Supprimer un compte du widget conserve sa session CLI et son dossier.")).foregroundStyle(.secondary)
            }
            .font(.caption)
        }.sheet(item: $editing) { account in AccountEditor(store: store, account: account) }
    }
}
struct AccountEditor: View {
    var store: UsageStore
    @State var account: Account
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var services: [KeychainReader.Service] = []
    @State private var credentialInfo: String?
    @State private var working = false
    @State private var apiKey = ""
    @State private var storedKeyExists = false
    @State private var showDeferred = false
    @State private var keychainItems: [KeychainItemReference]?
    @State private var keychainSearchFailed = false
    @State private var serverDraft = ServerConfig(baseURL: "")
    @State private var serverKey = ""
    private var saved: Bool { store.accounts.contains { $0.id == account.id } }
    private var selectedKeychainItem: KeychainItemReference? {
        keychainItems?.first { $0.service == account.apiKeychainService && $0.account == account.apiKeychainAccount }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(account.provider.title + " — " + L("Compte")).font(.title2.weight(.semibold))
            Form {
                TextField(L("Nom du compte"), text: $account.label, prompt: Text("Playlounge, IC…"))
                Text(account.displayName).font(.caption).foregroundStyle(.secondary)
                if !account.provider.usesAPIKey && !account.provider.isServer {
                    Picker(L("Dossier de configuration"), selection: $account.configDirMode) {
                        if !store.accounts.contains(where: { $0.id != account.id && $0.provider == account.provider && $0.configDirMode == .cliDefault }) {
                            Text(L("Session CLI par défaut")).tag(ConfigDirMode.cliDefault)
                        }
                        if account.provider.supportsConfigDirectory {
                            Text(L("Dossier dédié au widget")).tag(ConfigDirMode.dedicated)
                            Text(L("Dossier existant")).tag(ConfigDirMode.custom)
                        }
                    }.disabled(saved)
                    if account.configDirMode != .cliDefault {
                        HStack {
                            Text(account.configDir?.path ?? L("Choisissez un dossier")).font(.caption).textSelection(.enabled).lineLimit(2)
                            if account.configDirMode == .custom && !saved { Button(L("Choisir…")) { chooseDirectory() } }
                        }
                    }
                }
                if account.provider.usesAPIKey {
                    Picker(L("Clé API"), selection: Binding(get: { account.apiKeySource ?? .stored }, set: { source in
                        account.apiKeySource = source
                        showDeferred = false
                        apiKey = ""
                    })) {
                        Text(L("Saisir une clé")).tag(APIKeySource.stored)
                        Text(L("Élément du trousseau existant")).tag(APIKeySource.keychainItem)
                    }
                    if (account.apiKeySource ?? .stored) == .stored {
                        if storedKeyExists { Text(L("Clé enregistrée dans le trousseau")).font(.caption).foregroundStyle(.secondary) }
                        SecureField(L("Clé API"), text: $apiKey, prompt: Text(L("Saisissez une clé API")))
                    } else {
                        TextField(L("Service"), text: Binding(get: { account.apiKeychainService ?? "" }, set: { account.apiKeychainService = $0.isEmpty ? nil : $0 }), prompt: Text(L("Nom du service dans le trousseau")))
                        TextField(L("Compte"), text: Binding(get: { account.apiKeychainAccount ?? "" }, set: { account.apiKeychainAccount = $0.isEmpty ? nil : $0 }), prompt: Text(L("Nom du compte dans le trousseau")))
                        if keychainSearchFailed {
                            Text(L("Impossible de lire les services du trousseau")).font(.caption).foregroundStyle(.secondary)
                        }
                        if let keychainItems {
                            if keychainItems.isEmpty {
                                Text(L("Aucun élément correspondant trouvé dans le trousseau. Saisissez son service et son compte.")).font(.caption).foregroundStyle(.secondary)
                            } else {
                                Picker(L("Éléments trouvés"), selection: Binding(get: { selectedKeychainItem }, set: { item in
                                    guard let item else { return }
                                    account.apiKeychainService = item.service; account.apiKeychainAccount = item.account
                                })) {
                                    Text(L("Choisir…")).tag(KeychainItemReference?.none)
                                    ForEach(keychainItems) { item in Text(item.service + " · " + item.account).tag(Optional(item)) }
                                }
                            }
                        }
                        Text(L("Le widget lit cet élément sans le modifier.")).font(.caption).foregroundStyle(.secondary)
                    }
                    if let installURL = account.provider.installURL {
                        Link(L("Obtenir une clé…"), destination: installURL)
                    }
                }
                if account.provider.isServer {
                    ScrollView { ServerConnectionSection(store: store, account: account, config: $serverDraft, key: $serverKey) }.frame(height: 350)
                }
            }.disabled(working && (account.provider.usesAPIKey || account.provider.isServer))
            if account.provider == .cursor {
                Toggle(L("Autoriser les quotas Cursor via la session web"), isOn: Binding(get: { account.cursorWebUsageEnabled == true }, set: { account.cursorWebUsageEnabled = $0 }))
                Text(L("Utilise le jeton du CLI pour lire les quotas sur cursor.com. Désactivé par défaut.")).font(.caption).foregroundStyle(.secondary)
            }
            if account.provider.experimental && !account.provider.isServer { Text(L("Support expérimental — session CLI par défaut uniquement.")).font(.caption).foregroundStyle(.secondary) }
            if account.provider.isServer { Text(L("À distance, utilisez HTTPS ou un tunnel SSH vers 127.0.0.1.")).font(.caption).foregroundStyle(.secondary) }
            if saved && !account.provider.isServer { AccountSection(store: store, account: store.accounts.first { $0.id == account.id } ?? account, showsActions: account.provider.requiresBinary) }
            if account.provider == .claude {
                DisclosureGroup(L("Service trousseau (repli manuel)")) {
                    VStack(alignment: .leading, spacing: 8) {
                        // The service name comes from the folder: none before one is chosen.
                        Text(account.configDirMode == .cliDefault || account.configDir != nil ? account.keychainService : L("Choisissez un dossier"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                        Button(L("Lister les services")) { Task {
                            do { services = try await KeychainReader().services() } catch { self.error = L("Impossible de lire les services du trousseau") }
                        } }
                        if !services.isEmpty {
                            Picker(L("Service"), selection: Binding(get: { account.keychainServiceOverride ?? "" }, set: { value in
                                account.keychainServiceOverride = value.isEmpty ? nil : value
                                Task { await inspectCredential() }
                            })) {
                                Text(L("Automatique")).tag("")
                                ForEach(services) { service in Text(service.name + (service.modified.map { " · " + $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(appLocale())) } ?? "")).tag(service.name) }
                            }
                        }
                        if let credentialInfo { Text(credentialInfo).font(.caption).foregroundStyle(.secondary) }
                    }.padding(.top, 6)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            if showDeferred, let until = store.deferred[account.id] {
                DeferredRefreshLabel(until: until).font(.caption)
            }
            HStack {
                if account.provider.requiresBinary {
                    Button(L("Se connecter…")) { Task { if await save() { working = true; await store.login(account); working = false } } }
                }
                if !account.provider.isServer { Button(L("Vérifier")) { Task { await finishEditing(close: false) } } }
                if account.provider.requiresBinary {
                    Button(L("Copier la commande")) { Task {
                        guard let binary = await BinaryLocator().locate(account.provider, override: store.settings.binaryOverride(account.provider)) else { error = L("CLI introuvable"); return }
                        if account.configDirMode != .cliDefault && account.configDir == nil { error = L("Choisissez un dossier"); return }
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(LoginCommand.shell(account: account, binary: binary), forType: .string)
                    } }
                }
            }.disabled(working)
            HStack {
                Button(L("Fermer")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("Enregistrer")) { Task { await finishEditing(close: true) } }.keyboardShortcut(.defaultAction)
                    .disabled(working && (account.provider.usesAPIKey || account.provider.isServer))
            }
        }.padding(24).frame(width: 530).withoutFocusRings()
        .onAppear { if account.provider.isServer, let draft = account.server { serverDraft = draft } }
        .onChange(of: account.configDirMode) { _, mode in
            account.configDir = mode == .dedicated ? store.paths.file("accounts/\(account.id)/\(account.provider.rawValue)") : nil
        }
        .task(id: account.apiKeySource) {
            storedKeyExists = false
            if account.provider.usesAPIKey, account.apiKeySource == .keychainItem, keychainItems == nil {
                // Names only: offer the items that look like this provider's, so nobody has to know them by heart.
                // A matching name does not prove the secret is this provider's: the user picks, nothing is prefilled.
                keychainSearchFailed = false
                do {
                    let items = try await KeychainAPIKeyStore().candidates(matching: account.provider.rawValue)
                    if !Task.isCancelled { keychainItems = items }
                } catch {
                    if !Task.isCancelled { keychainSearchFailed = true }
                }
            }
            guard saved, account.provider.usesAPIKey, account.apiKeySource == .stored else { return }
            let exists = await store.hasStoredAPIKey(account)
            if !Task.isCancelled { storedKeyExists = exists }
        }

    }
    private func save() async -> Bool {
        account.label = account.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.label.isEmpty else { error = L("Saisissez un nom de compte"); return false }
        showDeferred = false
        if account.provider.isServer {
            do {
                var draft = account
                draft.server = serverDraft
                try await store.saveServerAccount(draft, apiKey: serverKey.isEmpty ? nil : serverKey)
                serverKey = ""; error = nil
                if let savedAccount = store.accounts.first(where: { $0.id == account.id }) {
                    account = savedAccount
                    if let stored = savedAccount.server { serverDraft = stored }
                }
                return true
            } catch {
                self.error = serverSaveMessage(error)
                return false
            }
        }
        if account.provider.usesAPIKey {
            do {
                try await store.saveAPIKeyAccount(account, apiKey: apiKey)
                apiKey = ""; error = nil
                if let savedAccount = store.accounts.first(where: { $0.id == account.id }) { account = savedAccount }
                storedKeyExists = account.apiKeySource == .stored
                return true
            } catch {
                if let kind = error as? ErrorKind {
                    switch kind {
                    case .keyMissing:
                        self.error = account.apiKeySource == .keychainItem ? L("Saisissez le service et le compte du trousseau") : L("Saisissez une clé API")
                    case .keyInvalid:
                        self.error = L("Clé API au format invalide")
                    default:
                        self.error = ErrorKind.storage.message
                    }
                } else { self.error = ErrorKind.storage.message }
                return false
            }
        }
        do {
            try store.paths.validate(account, among: store.accounts)
            if var current = store.accounts.first(where: { $0.id == account.id }) {
                current.label = account.label
                if current == account {
                    if !store.rename(account.id, to: account.label) { error = ErrorKind.storage.message; return false }
                } else if !store.update(account) { error = ErrorKind.storage.message; return false }
            } else { try store.add(account) }
            return true
        } catch { self.error = (error as? ErrorKind ?? .invalidConfig).message; return false }
    }
    private func finishEditing(close: Bool) async {
        if close && !account.provider.usesAPIKey && !account.provider.isServer {
            if await save() { dismiss() }
            return
        }
        guard !working else { return }
        working = true
        defer { working = false }
        guard await save() else { return }
        if close {
            // The account is saved: never keep the editor open because the check is rate-limited.
            let id = account.id
            Task { await store.refresh(.account, only: id) }
            dismiss()
            return
        }
        await store.refresh(.account, only: account.id)
        if let until = store.deferred[account.id], until > Date() {
            showDeferred = true
        }
    }
    private func serverSaveMessage(_ error: Error) -> String {
        guard let kind = error as? ErrorKind else { return ErrorKind.storage.message }
        switch kind {
        case .invalidConfig: return L("Configuration invalide")
        case .keyMissing: return L("Saisissez une clé API")
        case .keyInvalid: return L("Clé API au format invalide")
        default: return kind.message
        }
    }
    private func chooseDirectory() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { account.configDir = panel.url?.standardizedFileURL }
    }
    private func inspectCredential() async {
        do {
            let credential = try await KeychainReader().read(account: account)
            credentialInfo = [credential.subscriptionType, credential.rateLimitTier, L("Expiration") + " : " + credential.expires.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(appLocale()))].compactMap { $0 }.joined(separator: " · ")
        } catch { credentialInfo = (error as? ErrorKind ?? .process).message }
    }
}
struct AdvancedTab: View {
    @Bindable var store: UsageStore
    @State private var confirmingClearHistory = false
    var body: some View {
        Form {
            Section(L("CLIs")) {
                ForEach(Provider.allCases.filter { $0.requiresBinary }, id: \.self) { provider in
                    HStack {
                        TextField(provider.title, text: Binding(get: { store.settings.binaryOverride(provider) ?? "" }, set: { value in
                            if provider == .claude { store.settings.claudeBinary = value }
                            else if provider == .codex { store.settings.codexBinary = value }
                            else { var paths = store.settings.additionalBinaries ?? [:]; paths[provider.rawValue] = value; store.settings.additionalBinaries = paths }
                        }), prompt: Text(store.binaryPaths[provider] ?? L("Détection automatique")))
                        if let version = store.versions[provider] { Text(version).font(.caption.monospaced()).foregroundStyle(.secondary) }
                    }
                }
                Button(L("Détecter les binaires")) { Task { await store.detectBinaries() } }
            }
            Section(L("Sources supplémentaires")) {
                Toggle(L("Crédits supplémentaires Claude"), isOn: $store.settings.extraUsage)
                ForEach(store.accounts.filter { $0.provider == .claude }) { account in
                    Toggle(L("Statusline Claude") + " · " + account.label, isOn: Binding(get: { account.statuslineEnabled == true }, set: { store.toggleStatusline(account, enabled: $0) }))
                }
                Text(L("La statusline existante est conservée et chaînée. Désactiver restaure la configuration précédente.")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("Diagnostic")) {
                Button(L("Ouvrir les logs dans Console")) { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")) }
                Text("subsystem:com.jbd.AIUsage").font(.caption.monospaced()).textSelection(.enabled)
                Button(L("Exporter un diagnostic…")) { store.exportDiagnostic() }
                Button(L("Réinitialiser le cache")) { store.clearCache() }
                Button(L("Effacer l’historique")) { confirmingClearHistory = true }
                Button(L("Ouvrir le dossier de l’app")) { NSWorkspace.shared.open(store.paths.root) }
            }
            if let error = store.storageError { Text(error).font(.caption).foregroundStyle(.red) }
        }.formStyle(.grouped)
        .confirmationDialog(L("Effacer l’historique"), isPresented: $confirmingClearHistory) {
            Button(L("Effacer l’historique"), role: .destructive) { store.clearHistory() }
        }
    }
}

func serverModeLabel(_ mode: ServerMode) -> String {
    switch mode {
    case .automatic: L("Automatique")
    case .openAIModels: "OpenAI · /v1/models"
    case .prometheus: "Prometheus"
    case .customJSON: "JSON"
    }
}
func serverSourceLabel(_ kind: ServerSourceKind) -> String {
    switch kind {
    case .models: L("Modèles")
    case .metrics: "Prometheus"
    case .json: "JSON"
    }
}

/// Connection settings of a server account: address, reading mode, optional Bearer key, the exact
/// URLs that will be read, and a throttled connection test. Once the account exists, the source
/// settings are locked: the Keychain reference names those exact URLs, so changing them would
/// orphan the stored key.
struct ServerConnectionSection: View {
    var store: UsageStore
    var account: Account
    @Binding var config: ServerConfig
    @Binding var key: String
    @State private var testing = false
    @State private var testResult: ServerTestResult?
    @State private var testError: String?
    @State private var testTask: Task<Void, Never>?
    private var saved: Bool { store.accounts.contains { $0.id == account.id } }
    private var previewURLs: [(kind: ServerSourceKind, url: URL)] { (try? config.effectiveURLs()) ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("URL", text: $config.baseURL, prompt: Text("https://example.org:8443"))
                .disabled(saved)
            Picker("API", selection: $config.mode) {
                ForEach(ServerMode.allCases, id: \.self) { mode in
                    Text(serverModeLabel(mode)).tag(mode)
                }
            }.disabled(saved)
            Toggle(L("Clé API") + " (Bearer)", isOn: $config.bearer).disabled(saved)
            if config.bearer {
                if saved { Text(L("Clé enregistrée dans le trousseau")).font(.caption).foregroundStyle(.secondary) }
                else { SecureField(L("Clé API"), text: $key, prompt: Text(L("Saisir une clé"))) }
            }
            if config.usesMetrics {
                TextField("GET /", text: $config.metricsPath, prompt: Text(ServerConfig.defaultMetricsPath))
                    .disabled(saved)
                if config.mode == .prometheus {
                Picker("Prometheus", selection: $config.profile) {
                    Text("vLLM").tag(MetricsProfile.vllm)
                    Text(L("Autre")).tag(MetricsProfile.custom)
                }.disabled(saved)
                if config.profile == .custom {
                    TextField(L("entrée"), text: $config.inputCounter).disabled(saved)
                    TextField(L("sortie"), text: $config.outputCounter).disabled(saved)
                    TextField(L("Étiquette du modèle"), text: $config.modelLabel).disabled(saved)

                }
            }
            }
            if config.mode == .customJSON {
                TextField("GET /", text: $config.jsonPath, prompt: Text(ServerConfig.defaultJSONPath)).disabled(saved)
            }
            if config.usesModels && config.prefixAlreadyEndsWithV1 {
                Text(verbatim: "⚠ /v1/v1/models").font(.caption).foregroundStyle(.orange)
            }
            if !previewURLs.isEmpty {
                Text("GET").font(.caption).foregroundStyle(.secondary)
                ForEach(previewURLs.indices, id: \.self) { index in
                    Text(serverSourceLabel(previewURLs[index].kind) + " : " + previewURLs[index].url.absoluteString)
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            if saved {
                Text(L("Pour changer la connexion, ajoutez un autre compte.")).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(L("Vérifier")) { runTest() }
                    .disabled(testing || config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if testing { ProgressView().controlSize(.small) }
            }
            if let testError { Text(testError).font(.caption).foregroundStyle(.red) }
            if let testResult {
                ForEach(testResult.snapshots.indices, id: \.self) { index in
                    let snapshot = testResult.snapshots[index]
                    HStack {
                        Text(serverSourceLabel(snapshot.kind)).font(.caption)
                        Text(serverTestStateLabel(snapshot)).font(.caption)
                            .foregroundStyle(snapshot.state == .success ? Color.green : Color.secondary)
                    }
                    let names = Set(snapshot.models + (snapshot.counters?.readings.compactMap(\.model) ?? []))
                    if !names.isEmpty { Text(names.sorted().joined(separator: ", ")).font(.caption) }
                    if let readings = snapshot.counters?.readings {
                        Text([readings.contains { $0.direction == .input } ? L("entrée") : nil,
                              readings.contains { $0.direction == .output } ? L("sortie") : nil].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                if !testResult.ok { Text(L("Indisponible")).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .onChange(of: config) { _, _ in resetTest() }
        .onChange(of: key) { _, _ in resetTest() }
        .onDisappear { resetTest() }
    }

    private func resetTest() {
        testTask?.cancel()
        store.cancelServerTest(account.id)
        testResult = nil
        testError = nil
        testing = false
    }

    /// Runs a test of the draft form values. Nothing is saved; a late response is ignored when the
    /// configuration changed while the test ran, and the store applies the 10 s per-origin throttle.
    private func runTest() {
        testTask?.cancel()
        testResult = nil; testError = nil; testing = true
        let tested = config
        let testKey = key
        let task = Task { @MainActor in
            defer { if !Task.isCancelled { testing = false } }
            do {
                let result = try await store.testServerConnection(id: account.id, config: tested, apiKey: testKey.isEmpty ? nil : testKey)
                guard !Task.isCancelled, tested == config, testKey == key else { return }
                testResult = result
            } catch {
                guard !Task.isCancelled, tested == config, testKey == key else { return }
                testError = Self.testFailureMessage(error)
            }
        }
        testTask = task
    }
    private static func testFailureMessage(_ error: Error) -> String {
        if case ServerTestFailure.throttled = error { return L("Trop de requêtes — nouvelle tentative différée") }
        if case ServerTestFailure.invalid = error { return L("Configuration invalide") }
        return (error as? ProviderFailure)?.kind.serverMessage ?? (error as? ErrorKind)?.serverMessage ?? ErrorKind.network.message
    }
    private func serverTestStateLabel(_ snapshot: ServerSourceSnapshot) -> String {
        switch snapshot.state {
        case .success: snapshot.kind == .metrics && snapshot.counters == nil ? L("Indisponible") : L("Connecté")
        case .stale: snapshot.errorMessage ?? L("Obsolète")
        case .notExposed: L("Indisponible")
        case .error: snapshot.errorMessage ?? ErrorKind.network.message
        }
    }
}
