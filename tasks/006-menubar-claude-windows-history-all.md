# 006 — Barre des menus : fenêtres Claude au choix ; historique ouvert sur tous les comptes

## But

1. **Barre des menus.** Un compte Claude a aujourd'hui deux fenêtres de quota, **Semaine** et **Semaine · Fable**, mais la barre n'affiche que la plus basse (`7%`). Afficher **une valeur par fenêtre choisie** pour les comptes Claude, séparées par ` - `, dans l'ordre du panneau. Un réglage permet de choisir les fenêtres affichées ; par défaut, **les semaines seulement** (Semaine et Semaine par modèle ou service, qui comprend Semaine · Fable). Exemple avec un compte Claude, un compte Codex et un compte DeepSeek :

   ```
   ☀ 31% - 7%  |  ⌨ 99%  |  ≋ 36,22 $US
   ```

   Les autres fournisseurs ne changent pas : la plus basse des fenêtres pour un quota, le premier solde pour DeepSeek.

2. **Historique.** Le bouton **Historique…** du panneau principal ouvre la fenêtre sur **Tous les comptes** au lieu du premier compte, dès qu'au moins deux comptes sont activés.

## Hors périmètre

- Les alertes (20 % restants, quota épuisé), le panneau, la ligne d'état Claude (`Statusline`), le CLI `AIUsageCLI` : inchangés.
- Un choix de fenêtres par compte : le réglage vaut pour tous les comptes Claude.
- Un choix de fenêtres pour les autres fournisseurs.
- Mémoriser le compte choisi dans l'historique d'une ouverture à l'autre.
- Régénérer les captures d'écran de `docs/assets/`.

## 1. Barre des menus

### Types de fenêtres Claude (`Sources/AIUsageCore/Model/Models.swift`)

```swift
/// The Claude quota windows the menu bar can show, as chosen in the settings.
public enum ClaudeMenuBarWindow: String, CaseIterable, Sendable {
    case session, weekly, weeklyScoped, extraUsage
    public static let defaultSelection: Set<Self> = [.weekly, .weeklyScoped]
    /// nil for a window that matches no choice: unknown kinds, legacy non-weekly quotas, other providers.
    public init?(windowID: String)
}
```

`init?(windowID:)` d'après le préfixe de l'identifiant (produit par `ClaudeUsageMapper` et `Statusline`) :

| Préfixe | Valeur |
|---|---|
| `claude:session:` | `.session` |
| `claude:weekly_all:` | `.weekly` |
| `claude:weekly_scoped:` | `.weeklyScoped` |
| `claude:extra_usage:` | `.extraUsage` |
| tout autre (`claude:legacy:…`, autre genre `claude:<kind>:…`, `codex:…`, …) | `nil` |

`claude:weekly_scoped:` ne désigne pas que des modèles : la même forme sert aux semaines par service ou surface (Cowork, OAuth Apps, `scope.surface`). Elles relèvent toutes de `.weeklyScoped`, affiché par défaut ; le libellé du réglage le dit (« Semaine par modèle ou service »). Rien ne permet de distinguer un modèle d'un service dans l'identifiant hérité (`seven_day_<nom>`), et ce n'est pas demandé.

### Réglage (`Settings`, même fichier)

`settings.json` est décodé par le décodage synthétisé : une nouvelle clé non optionnelle ferait échouer la lecture des réglages existants. Ajouter donc une propriété optionnelle, stockée en chaînes pour qu'une valeur inconnue (version future) ne casse pas le décodage :

```swift
public var claudeMenuBarWindows: [String]?   // nil → ClaudeMenuBarWindow.defaultSelection

public var claudeMenuBarSelection: Set<ClaudeMenuBarWindow> {
    get { claudeMenuBarWindows.map { Set($0.compactMap(ClaudeMenuBarWindow.init(rawValue:))) } ?? ClaudeMenuBarWindow.defaultSelection }
    set { claudeMenuBarWindows = ClaudeMenuBarWindow.allCases.filter(newValue.contains).map(\.rawValue) }
}
```

Une liste vide (`[]`) est une sélection vide, pas la sélection par défaut.

Sélection effectivement utilisée par la barre :

```swift
/// The chosen windows, without extra credits while they are not fetched.
public var claudeMenuBarWindowsShown: Set<ClaudeMenuBarWindow> {
    extraUsage ? claudeMenuBarSelection : claudeMenuBarSelection.subtracting([.extraUsage])
}
```

Sans `extraUsage`, la fenêtre des crédits n'est plus demandée, mais une fenêtre déjà chargée ou restaurée du cache peut subsister jusqu'à la prochaine actualisation : elle ne doit pas s'afficher comme fenêtre choisie. Le choix enregistré (`claudeMenuBarWindows`) n'est pas modifié, il revient tel quel quand `extraUsage` est réactivé. Le repli (valeur la plus basse sur toutes les fenêtres) peut encore la compter pendant ce court intervalle, comme aujourd'hui.

### Valeurs affichées (`Models.swift`)

Ajouter, à côté d'`AccountUsage` :

```swift
public enum MenuBarTone: Sendable { case normal, warning, critical }

/// One value shown in the menu bar for an account.
public struct MenuBarValue: Hashable, Sendable {
    public var text: String        // "31%", "≈31%"
    public var remaining: Double   // 0...100, not rounded
    public var label: String?      // window label when the account shows one value per window; nil for the account minimum
    public var unconfirmed: Bool   // a reset time passed without a new value
    public var blocked: Bool
    public var tone: MenuBarTone   // critical if blocked or remaining <= 5, warning if remaining <= 20, else normal
}
```

Et dans `AccountUsage` :

```swift
/// Claude: one value per chosen window, in the panel's order. Other providers, or no chosen window available: the lowest remaining value.
public func menuBarValues(provider: Provider, claudeWindows: Set<ClaudeMenuBarWindow>, at now: Date) -> [MenuBarValue]
```

Règles :

- `windows` vide → `[]`, quel que soit le fournisseur.
- `provider == .claude` : `chosen` = les éléments de `windows` dont `ClaudeMenuBarWindow(windowID: id)` est dans `claudeWindows`, **dans l'ordre de `windows`** (celui du panneau), sans tri.
  - `chosen` non vide → une valeur par fenêtre de `chosen` :
    - `remaining` = `window.remainingPercent(at: now)` ;
    - `unconfirmed` = `window.unconfirmedReset(at: now)` ;
    - `text` = `(unconfirmed ? "≈" : "") + "\(Int(remaining.rounded()))%"` ;
    - `label` = `window.displayLabel()` ;
    - `blocked` = `window.severity == .blocked`.
  - `chosen` vide (sélection vide, ou aucune fenêtre choisie n'est présente) → la valeur unique décrite ci-dessous, calculée sur **toutes** les fenêtres.
- Tout autre fournisseur → une seule valeur, identique à l'affichage actuel :
  - `remaining` = `remainingPercent(at: now)!` ;
  - `unconfirmed` = `hasUnconfirmedReset(at: now)` ;
  - `text` = `remainingPercentText(at: now)!` ;
  - `label` = `nil` ;
  - `blocked` = `windows.contains { $0.severity == .blocked }`.
- `tone` : `.critical` si `blocked || remaining <= 5`, sinon `.warning` si `remaining <= 20`, sinon `.normal`, sur la valeur non arrondie. Ce sont les seuils actuels de la barre ; ils sont maintenant calculés ici et plus dans les vues.

Les comptes à solde (`balances != nil`) ne passent pas par cette fonction : les vues gardent leur branche actuelle.

`remainingPercent(at:)`, `remainingPercentText(at:)` et `hasUnconfirmedReset(at:)` restent tels quels : les alertes et d'autres vues s'en servent.

### Libellé parlé (`Sources/AIUsage/Views/UsageViews.swift`)

Une fonction libre de la cible app, à côté de `balanceSummary`, utilisée par les deux modes de barre :

```swift
func spokenMenuBarValue(_ v: MenuBarValue) -> String {
    (v.label.map { $0 + " " } ?? "") + String(format: L("%d pour cent restants"), Int(v.remaining.rounded()))
        + (v.unconfirmed ? " — " + L("Réinitialisation non confirmée") : "")
}
```

### Une seule barre (`MenuBarLabel`, `UsageViews.swift`)

Dans `percentages`, la branche `else if let value = usage?.remainingPercent(at: store.now)` devient :

- `let values = usage?.menuBarValues(provider: account.provider, claudeWindows: store.settings.claudeMenuBarWindowsShown, at: store.now) ?? []` (dans cette branche, `balances` est déjà `nil`) ;
- `values` vide → `Text("—")` comme aujourd'hui ;
- sinon, pour chaque valeur : `Text(value.text)` avec la couleur de son `tone` (`.critical` → `.red`, `.warning` → `.orange`, `.normal` → `.primary`), séparées par `Text(" - ").foregroundColor(.secondary)`.

Le séparateur entre comptes (`"  |  "`), l'icône du fournisseur et la branche des soldes ne changent pas.

`accessibilitySummary`, pour un compte sans clé API : `values` vide → `account.displayName + ": —"` ; sinon `account.displayName + ": " + values.map(spokenMenuBarValue).joined(separator: ", ")`. Pour une valeur unique sans `label`, le résultat est identique à aujourd'hui. Pour un compte Claude : `Claude: Semaine 31 pour cent restants, Semaine · Fable 7 pour cent restants`.

### Un élément par compte (`syncStatusItems`, `Sources/AIUsage/AIUsageApp.swift`)

Calculer `let values = usage?.balances == nil ? (usage?.menuBarValues(provider: account.provider, claudeWindows: store.settings.claudeMenuBarWindowsShown, at: store.now) ?? []) : []` **avant** le bloc `if store.settings.showPercent` : l'infobulle et la valeur d'accessibilité s'en servent même quand les pourcentages sont masqués.

Dans le bloc `showPercent`, la branche `else if let value = usage?.remainingPercent(at: store.now)` devient :

- `values` vide → `" —"` sans couleur, comme aujourd'hui ;
- sinon ajouter `" "` puis, pour chaque valeur, `value.text` en `NSColor.systemRed` / `.systemOrange` / `.labelColor` selon `tone`, séparées par `" - "` en `NSColor.secondaryLabelColor`.

Pour un compte sans clé API :

- `resetNote` = `" — " + L("Réinitialisation non confirmée")` si **une** des valeurs a `unconfirmed`, sinon `""` ;
- `toolTip` inchangé : `displayName + " — " + L("Quota restant") + resetNote` ;
- `setAccessibilityValue` :
  - `values` vide → `"—" + resetNote` (comme aujourd'hui) ;
  - une valeur sans `label` → `values[0].text + resetNote`, identique à aujourd'hui ;
  - valeurs avec `label` → `values.map(spokenMenuBarValue).joined(separator: ", ")` (chaque fenêtre porte déjà sa note, donc pas de `resetNote` en plus).

### Réglages (`GeneralTab`, `Sources/AIUsage/Views/SettingsView.swift`)

Nouvelle section, juste après la section **Actualisation**, affichée seulement si `store.accounts.contains { $0.provider == .claude }` :

```
Fenêtres Claude dans la barre
  [ ] Session 5 h
  [x] Semaine
  [x] Semaine par modèle ou service
  [ ] Crédits supplémentaires
  Si aucune fenêtre choisie n’est disponible, la barre affiche la valeur la plus basse.
```

- `Section(L("Fenêtres Claude dans la barre"))`, un `Toggle` par cas de `ClaudeMenuBarWindow.allCases`, dans cet ordre, libellés `L("Session 5 h")`, `L("Semaine")`, `L("Semaine par modèle ou service")`, `L("Crédits supplémentaires")`. Seule `Semaine par modèle ou service` est une nouvelle chaîne parmi ces quatre.
- Chaque toggle lit et écrit `store.settings.claudeMenuBarSelection` (ajoute ou retire son cas). Tout décocher est permis : la barre retombe sur la valeur la plus basse.
- Le toggle **Crédits supplémentaires** est désactivé (`.disabled`) quand `store.settings.extraUsage` est faux : il montre alors le choix enregistré, qui est conservé mais sans effet (voir `claudeMenuBarWindowsShown`).
- Sous les toggles : `Text(L("Si aucune fenêtre choisie n’est disponible, la barre affiche la valeur la plus basse.")).font(.caption).foregroundStyle(.secondary)`. Apostrophe typographique `’`, comme les autres clés.

Un changement de réglage met à jour la barre immédiatement : `MenuBarLabel` lit `store.settings`, et `AppDelegate.observe()` suit déjà `store.settings`.

### Traductions

Trois nouvelles clés françaises. Procédure :

1. Ajouter les trois entrées dans `Sources/AIUsage/Resources/Localizable.xcstrings` (à la fin de `strings`, même forme que les autres : `{"localizations": {"<code>": {"stringUnit": {"state": "translated", "value": "…"}}}}`) avec les langues propres au catalogue : `en`, `it`, `es`, `de`, `pt-BR`.
2. Ajouter les trois clés, à la fin, dans chacun des 21 fichiers `translations/<code>.json`.
3. Lancer `python3 scripts/import-translations.py translations`, puis `python3 scripts/localize.py` (régénère `Sources/AIUsageCore/Resources/*.lproj/Localizable.strings`).

| Code | Fenêtres Claude dans la barre | Semaine par modèle ou service | Si aucune fenêtre choisie n’est disponible, la barre affiche la valeur la plus basse. |
|---|---|---|---|
| en | Claude windows in the menu bar | Week per model or service | If none of the chosen windows is available, the menu bar shows the lowest value. |
| it | Periodi Claude nella barra dei menu | Settimana per modello o servizio | Se nessuno dei periodi scelti è disponibile, la barra mostra il valore più basso. |
| es | Períodos de Claude en la barra de menús | Semana por modelo o servicio | Si ninguno de los períodos elegidos está disponible, la barra muestra el valor más bajo. |
| de | Claude-Zeiträume in der Menüleiste | Woche pro Modell oder Dienst | Ist keiner der gewählten Zeiträume verfügbar, zeigt die Menüleiste den niedrigsten Wert. |
| pt-BR | Períodos do Claude na barra de menus | Semana por modelo ou serviço | Se nenhum dos períodos escolhidos estiver disponível, a barra mostra o menor valor. |
| cs | Okna Claude v řádku nabídek | Týden podle modelu nebo služby | Pokud není k dispozici žádné z vybraných oken, řádek nabídek zobrazí nejnižší hodnotu. |
| da | Claude-vinduer på menulinjen | Uge pr. model eller tjeneste | Hvis ingen af de valgte vinduer er tilgængelige, viser menulinjen den laveste værdi. |
| el | Παράθυρα Claude στη γραμμή μενού | Εβδομάδα ανά μοντέλο ή υπηρεσία | Αν κανένα από τα επιλεγμένα παράθυρα δεν είναι διαθέσιμο, η γραμμή μενού εμφανίζει τη χαμηλότερη τιμή. |
| fi | Clauden ikkunat valikkorivillä | Viikko malleittain tai palveluittain | Jos mikään valituista ikkunoista ei ole saatavilla, valikkorivi näyttää pienimmän arvon. |
| hu | Claude-ablakok a menüsoron | Hét modellenként vagy szolgáltatásonként | Ha egyik kiválasztott ablak sem érhető el, a menüsor a legalacsonyabb értéket mutatja. |
| id | Jendela Claude di bar menu | Minggu per model atau layanan | Jika tidak ada jendela pilihan yang tersedia, bar menu menampilkan nilai terendah. |
| ja | メニューバーに表示する Claude の期間 | モデル別・サービス別の週 | 選択した期間がどれも利用できない場合、メニューバーには最も低い値が表示されます。 |
| ko | 메뉴 막대에 표시할 Claude 기간 | 모델별 또는 서비스별 주 | 선택한 기간을 사용할 수 없으면 메뉴 막대에 가장 낮은 값이 표시됩니다. |
| nb | Claude-vinduer i menylinjen | Uke per modell eller tjeneste | Hvis ingen av de valgte vinduene er tilgjengelige, viser menylinjen den laveste verdien. |
| nl | Claude-vensters in de menubalk | Week per model of dienst | Als geen van de gekozen vensters beschikbaar is, toont de menubalk de laagste waarde. |
| pl | Okna Claude na pasku menu | Tydzień według modelu lub usługi | Jeśli żadne z wybranych okien nie jest dostępne, pasek menu pokazuje najniższą wartość. |
| pt-PT | Janelas do Claude na barra de menus | Semana por modelo ou serviço | Se nenhuma das janelas escolhidas estiver disponível, a barra de menus mostra o valor mais baixo. |
| ro | Ferestrele Claude în bara de meniu | Săptămână per model sau serviciu | Dacă niciuna dintre ferestrele alese nu este disponibilă, bara de meniu afișează cea mai mică valoare. |
| ru | Окна Claude в строке меню | Неделя по моделям или сервисам | Если ни одно из выбранных окон недоступно, в строке меню отображается наименьшее значение. |
| sv | Claude-fönster i menyraden | Vecka per modell eller tjänst | Om inget av de valda fönstren är tillgängligt visar menyraden det lägsta värdet. |
| th | ช่วงโควตาของ Claude ในแถบเมนู | สัปดาห์ตามโมเดลหรือบริการ | หากไม่มีช่วงโควตาที่เลือกให้ใช้งาน แถบเมนูจะแสดงค่าต่ำสุด |
| tr | Menü çubuğundaki Claude pencereleri | Model veya hizmet başına hafta | Seçilen pencerelerin hiçbiri kullanılamıyorsa menü çubuğu en düşük değeri gösterir. |
| uk | Вікна Claude у смузі меню | Тиждень за моделями або сервісами | Якщо жодне з вибраних вікон недоступне, смуга меню показує найменше значення. |
| vi | Khung thời gian của Claude trên thanh menu | Tuần theo mô hình hoặc dịch vụ | Nếu không có khung thời gian nào đã chọn khả dụng, thanh menu sẽ hiển thị giá trị thấp nhất. |
| zh-Hans | 菜单栏中的 Claude 周期 | 按模型或服务划分的每周配额 | 如果所选周期都不可用，菜单栏将显示最低值。 |
| zh-Hant | 選單列中的 Claude 時段 | 依模型或服務區分的每週配額 | 如果所選時段都無法使用，選單列會顯示最低值。 |

### Captures de démonstration (`Sources/AIUsage/DemoScreenshots.swift`)

Le titre du bouton devient, pour chaque compte activé dont l'usage donne des valeurs non vides (`menuBarValues` avec `store.settings.claudeMenuBarWindowsShown`), `values.map(\.text).joined(separator: " - ")`, les comptes joints par `"  |  "` (les comptes sans valeur restent omis, comme aujourd'hui).

## 2. Historique ouvert sur tous les comptes (`Sources/AIUsage/Views/HistoryView.swift`)

- **Portée par défaut** : une fonction statique privée de `HistoryView`, `defaultScope(for ids: [UUID]) -> HistoryScope?` : `.all` si `ids.count > 1`, `.account(ids[0])` s'il n'y en a qu'un, `nil` s'il n'y en a aucun.
- `HistoryWindow.show(store:account:)` passe `account` tel quel à `HistoryView` (supprimer `?? store.enabledAccounts.first?.id`).
- `HistoryView.init` : le preset garde la priorité, puis `account` non nul → `.account(account)` (inchangé), sinon `defaultScope(for: store.enabledAccounts.map(\.id))`.
- `reconcileScope()` : quand `scope` est `nil`, ou que la portée n'est plus valide (`.all` avec moins de deux comptes, compte qui n'est plus activé), la nouvelle portée est `defaultScope(for: ids)` au lieu du premier compte. Une portée valide n'est jamais modifiée (passer de un à deux comptes laisse la fenêtre sur le compte affiché).
- Effet attendu :
  - panneau principal (`PopoverView` sans `only`) → **Tous les comptes** dès deux comptes activés, le compte seul sinon ;
  - panneau d'un élément par compte (`only` = ce compte) → ce compte, comme aujourd'hui ;
  - chaque ouverture remplace le contenu de la fenêtre, donc repart de la portée par défaut ;
  - les presets de démonstration ne changent pas.

## README

`README.md` contient déjà des modifications non commitées (paragraphes sur les versions GitHub, section de construction) : ne pas y toucher, n'ajouter que ce qui suit.

- Ligne « **One value per account** … » des fonctionnalités, remplacer par :
  `- **Your quotas at a glance** in the menu bar, accounts separated by `|`: for Claude, one value per chosen quota window, by default the weekly windows, including those per model or service, for example `31% - 7%` for the weekly and weekly Fable windows; the lowest remaining percentage for other providers; the prepaid balance for DeepSeek.`
- Juste après cette ligne, ajouter : `- **Choose the Claude windows** shown in the menu bar in Settings › General: 5-hour session, weekly, weekly per model or service, extra credits. If none of them is available, the lowest value is shown.`
- Section « Usage history », après la phrase sur **History…**, ajouter : `With two or more enabled accounts, History opens on **All accounts** from the main panel; from an individual account’s menu bar item, it opens on that account.`
- Dans la phrase « In both menu bar modes, **≈** marks this uncertainty, for example `≈5%`. », ajouter avant le point final : `; when Claude windows are shown one by one, it marks only the window concerned, for example `31% - ≈7%``.

## Tests (`Tests/AIUsageCoreTests/`, nouveau fichier `MenuBarTests.swift`)

Avec `now` fixe et des `UsageWindow` construites à la main. `all` = `Set(ClaudeMenuBarWindow.allCases)`, `def` = `ClaudeMenuBarWindow.defaultSelection`.

1. **Claude, sélection par défaut** : `claude:weekly_all::` à 69 % et `claude:weekly_scoped:fable:` (label `Semaine · Fable`) à 93 %, resets dans le futur, `def` → `text == ["31%", "7%"]`, `label` égal à `displayLabel()` de chaque fenêtre, `tone == [.normal, .warning]`, `unconfirmed` faux.
2. **Claude, ordre et filtre** : fenêtres dans l'ordre session `claude:session::` (11 %), semaine (54 %), Fable (87 %) → avec `all` : `["89%", "46%", "13%"]` dans cet ordre ; avec `def` : `["46%", "13%"]` ; avec `[.session]` : `["89%"]`.
3. **Claude, repli** : semaine (69 %) et Fable (93 %) seulement, sélection `[.session]` → une seule valeur `"7%"`, `label == nil` ; sélection vide `[]` → même résultat.
4. **Claude, fenêtre inconnue** : `claude:legacy:new_quota` (50 %) et semaine (40 %), `all` → seulement `["60%"]` ; seule la fenêtre inconnue, `all` → repli `["50%"]`, `label == nil`.
5. **Claude, reset non confirmé** : avec `all`, seule la fenêtre dont `resetsAt <= now` a `unconfirmed` et un texte préfixé par `≈` ; `resetsAt == now` compte comme non confirmé.
6. **Claude, bloquée** : une fenêtre à 50 % avec `severity: .blocked` → `blocked`, `tone == .critical` ; l'autre fenêtre garde son ton.
7. **Seuils** (fenêtre `claude:weekly_all::` unique, `severity: .normal` explicite, `def`) : restant 5 → `.critical`, 6 → `.warning`, 20 → `.warning`, 21 → `.normal` ; restant 5,4 (utilisé 94,6) → `"5%"`, `.warning` ; restant 20,4 (utilisé 79,6) → `"20%"`, `.normal`.
8. **Crédits supplémentaires** : semaine puis `claude:extra_usage::`, `all` → deux valeurs dans cet ordre ; `def` → une seule (la semaine).
   - `Settings` avec sélection `all` : `extraUsage = true` → `claudeMenuBarWindowsShown == all` ; `extraUsage = false` → `all` sans `.extraUsage`, et `claudeMenuBarSelection` reste `all`.
8b. **Semaine par service** : semaine (40 %), `claude:weekly_scoped:fable:` (93 %) et `claude:weekly_scoped:cowork:` (label `Semaine · Cowork`, 50 %), `def` → `["60%", "7%", "50%"]`.
8c. **Fenêtre exclue sans effet** : semaine (40 %, reset futur) et session (100 %, `severity: .blocked`, `resetsAt` passé), `def` → une seule valeur `"60%"`, `unconfirmed` faux, `blocked` faux, `tone == .normal`.
8d. **Repli agrégé** : semaine (60 %) et Fable (90 %, minimum) avec sélection `[.session]`, la semaine ayant un reset passé et `severity: .blocked` → valeur unique `"≈10%"`, `unconfirmed`, `blocked`, `.critical` (même agrégation qu'un autre fournisseur).
9. **Autre fournisseur** : Codex avec deux fenêtres à 16 % et 60 %, n'importe quelle sélection → une seule valeur, `text == remainingPercentText(at:)` (`"40%"`), `label == nil`, `tone == .normal`.
   - Reset non confirmé sur la fenêtre à 16 % (celle qui ne donne pas le minimum) → `unconfirmed` et `"≈40%"`.
   - Fenêtre à 16 % `.blocked` → `blocked`, `.critical`.
10. **Vide** : `windows == []` → `[]` pour `.claude` et pour `.codex`.
11. **Identifiants** : `ClaudeMenuBarWindow(windowID:)` pour `claude:session::`, `claude:weekly_all::`, `claude:weekly_scoped:fable:`, `claude:extra_usage::` → les quatre cas ; `claude:legacy:new_quota`, `claude:monthly::`, `codex:codex:primary` → `nil`.
12. **Réglage** :
    - décoder un `settings.json` sans la clé (`{"claudeBinary":"","codexBinary":"","extraUsage":false,"interval":300,"language":"fr","notify100":false,"notify80":false,"perAccountMenu":false,"showPercent":true}`) → réussit, `claudeMenuBarSelection == def` ;
    - `claudeMenuBarWindows = ["session", "future"]` → sélection `[.session]` ;
    - `claudeMenuBarWindows = []` → sélection vide ;
    - affecter `[.extraUsage, .session]` → `claudeMenuBarWindows == ["session", "extraUsage"]` ; encoder puis décoder redonne la même sélection.

## Vérification manuelle

Avec `make demo` (données fixes : un compte Claude « Studio » à trois fenêtres, session 11 %, semaine 54 %, Fable 87 % utilisés ; un compte Codex) :

- par défaut, la barre affiche `46% - 13%  |  84%` (icônes comprises) ; `13%` en orange ;
- **Réglages › Général › Fenêtres Claude dans la barre** : cocher **Session 5 h** → `89% - 46% - 13%` immédiatement ; tout décocher → `13%` ; **Crédits supplémentaires** grisé tant que **Crédits supplémentaires Claude** (onglet Avancé) est désactivé ;
- recocher **Semaine** et **Semaine par modèle ou service** seulement (les réglages de la démo sont enregistrés dans `build/demo-data` et persistent d'un lancement à l'autre) ;
- avec **Un élément de barre par compte**, l'élément Claude affiche `Studio 46% - 13%` ; VoiceOver (ou l'inspecteur d'accessibilité) annonce chaque fenêtre avec son nom ;
- **Afficher le pourcentage dans la barre** décoché : l'infobulle et la valeur d'accessibilité de chaque élément restent renseignées ;
- une langue autre que le français (par exemple l'anglais) : la section et sa note sont traduites.

Historique :

1. deux comptes activés, **Historique…** du panneau principal → **Tous les comptes** ;
2. un seul compte activé → ce compte ;
3. mode un élément par compte, **Historique…** depuis l'élément Codex → le compte Codex ;
4. choisir un compte dans le menu, fermer, rouvrir depuis le panneau principal → **Tous les comptes** ;
5. fenêtre ouverte sur **Tous les comptes**, désactiver un des deux comptes → le compte restant ;
6. fenêtre ouverte sur le seul compte, en activer un second → le compte affiché reste ;
7. trois comptes, fenêtre sur l'un d'eux, le désactiver → **Tous les comptes** (la démo n'a que deux comptes : ajouter un troisième compte dans les réglages de la démo, ou faire ce scénario avec `make run`).

`make run` sert ensuite de contrôle sur les vraies données (`31% - 7%` attendu pour le compte Claude au moment de la rédaction).

## Vérifications

- `make test` (inclut `scripts/localize.py --check`) passe.
- `swift build` sans nouvel avertissement.
- Seules les trois chaînes ci-dessus sont ajoutées au catalogue.
