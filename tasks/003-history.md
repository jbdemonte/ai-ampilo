# 003 — Historique et courbes de consommation

## But

Suivre la consommation dans le temps : une fenêtre **Historique** affiche, pour un compte, l'évolution de ses quotas (ou de son solde) sur 1 h, 4 h, 8 h, 12 h, 24 h, 3 jours, 7 jours ou 30 jours, avec trois visualisations au choix.

Aujourd'hui, l'application ne garde que la dernière valeur de chaque compte (`cache.json`). Cette tâche ajoute donc **l'enregistrement** d'un historique, puis son affichage. L'historique commence vide à la première exécution de cette version.

## Hors périmètre

- Pas de comparaison de plusieurs comptes sur un même graphique : un compte à la fois.
- Pas de mini-courbe dans le panneau de la barre de menus, pas d'export (CSV, image).
- Les relevés de la statusline Claude ne sont pas enregistrés : seules les actualisations réussies le sont.
- La consommation survenue pendant que l'application ne tournait pas n'est pas comptée (voir « Interruptions »).
- Pas de dépendance externe : graphiques avec le framework système `Charts` (macOS 14).
- `aiusage-cli`, les fournisseurs, `cache.json` et le rapport de diagnostic ne changent pas.
- Les captures de `docs/assets/` ne sont pas régénérées. Pas de changement de version.

## Enregistrement (`Sources/AIUsageCore/Storage/History.swift`, nouveau)

### Fichiers

Sous `AppPaths.root`, dossier `history/` en `0700`, et par compte deux fichiers en `0600` :

- `history/<UUID>.jsonl` : une ligne JSON compacte par échantillon, ajoutée en fin de fichier ;
- `history/<UUID>.owner.json` : l'identité **hachée** du propriétaire (`ProviderIdentity.hashed`, la même que dans `cache.json`), écrite avec `AppPaths.write`.

```json
{"t":1765272000,"w":{"claude:session::":[11,1765290000],"claude:weekly_all::":[54.5,null]}}
{"t":1765272300,"b":{"USD":12.34}}
```

- `t` : `usage.fetchedAt`, secondes entières depuis 1970.
- `w` : par `UsageWindow.id`, `[pourcentage consommé, resetsAt en secondes entières ou null]`. Absent sans fenêtre.
- `b` : par devise, montant du solde (nombre, peut être négatif). Absent si `balances` est `nil` ou vide (un solde vide signifie « indisponible », pas zéro).

Les identifiants de fenêtre sont ceux que `cache.json` contient déjà (noms de modèles ou de limites donnés par le fournisseur). Le fichier ne contient ni adresse e-mail, ni identité en clair, ni libellé, ni jeton.

### Types

```swift
public struct HistorySample: Equatable, Sendable {
    public struct Window: Equatable, Sendable { public var percent: Double; public var resetsAt: Date? }
    public var t: Date
    public var windows: [String: Window]
    public var balances: [String: Double]
    public init(t: Date, windows: [String: Window] = [:], balances: [String: Double] = [:])
    public init(_ usage: AccountUsage)
    public init?(line: String)
    public var line: String
}

public final class HistoryStore: @unchecked Sendable {
    public init(paths: AppPaths, retention: TimeInterval = 30 * 86400, heartbeat: TimeInterval = 900)
    @discardableResult public func record(_ usage: AccountUsage, now: Date = Date()) -> Bool
    public func samples(for account: UUID, since: Date) -> [HistorySample]
    public func remove(_ account: UUID) throws
    public func removeAll() throws
    public func maintain(keeping accounts: Set<UUID>, now: Date = Date())
    @discardableResult public func checkOwner(_ account: UUID, hashedIdentity: ProviderIdentity) -> Bool
    public func stage(_ account: UUID) throws
    public func restoreStaged(_ account: UUID)
    public func discardStaged(_ account: UUID)
}
```

- Les deux initialiseurs de `HistorySample` ramènent `t` et chaque `resetsAt` à la seconde entière inférieure : un échantillon relu d'une ligne est égal à celui qui l'a écrite. Les montants `Decimal` deviennent des `Double` (précision d'affichage ; ce n'est pas une comptabilité). Si deux fenêtres ou deux soldes portent la même clé, le dernier l'emporte. Un pourcentage non fini est écarté.
- `HistoryStore` est une classe à méthodes **synchrones**, protégées par un verrou interne (`NSLock`). C'est voulu : le store de l'application l'appelle depuis le fil principal, dans l'ordre exact de ses décisions (une suppression ne peut pas être doublée par une écriture plus ancienne). Les écritures sont de quelques centaines d'octets ; seule la lecture pour les graphiques se fait hors du fil principal.

### Règles de `record`

`record` renvoie `true` si l'historique du compte a été modifié (ligne écrite **ou** historique d'un ancien propriétaire supprimé). Il ne lève jamais d'erreur : un échec est journalisé (ajouter `Log.history(_ message: String)` dans `Util/Log.swift`, même sous-système, catégorie `history` ; message fixe décrivant l'opération, sans chemin ni contenu de ligne) et renvoie `false`.

1. **Propriétaire.** Soit `incoming = usage.providerIdentity.hashed`. S'il existe un fichier `owner.json` et que `stored.compare(to: incoming) == .different`, ou si ce fichier est illisible (l'historique n'est plus attribuable), supprimer d'abord l'historique du compte (les deux fichiers, et la mémoire de l'étape 2) : il appartenait à quelqu'un d'autre. Puis, si `incoming` n'est pas vide (`!= ProviderIdentity()`), mettre à jour `owner.json`, seulement si son contenu change : `incoming` seul après un `.different` ou s'il n'y avait rien (ne jamais y garder un identifiant de l'ancien propriétaire) ; `stored.merging(incoming)` pour `.same` ; `stored` inchangé pour `.incomparable`.
2. **Premier accès au compte dans le processus** (la rétention est ensuite réappliquée chaque jour par `maintain`) : lire le fichier, écarter les lignes illisibles et celles antérieures à `now - retention`, et le réécrire de façon atomique (permissions `0600` rétablies) si quelque chose a été écarté. Le dernier échantillon lu est gardé en mémoire.
3. Ignorer l'échantillon s'il n'a ni fenêtre ni solde.
4. Ignorer l'échantillon si `t` n'est pas strictement postérieur au dernier enregistré.
5. Ignorer l'échantillon si ses `windows` et `balances` sont égaux à ceux du dernier enregistré **et** que moins de `heartbeat` secondes les séparent. Une valeur inchangée est donc réécrite à la première actualisation réussie qui suit 15 minutes : elle prouve que l'application tournait.
6. Sinon, ajouter la ligne suivie de `\n` en fin de fichier. Si le fichier existant ne se termine pas par `\n` (dernière ligne tronquée par un arrêt brutal), écrire d'abord `\n`. Le « dernier enregistré » en mémoire n'est mis à jour qu'après une écriture réussie.

### Autres méthodes

- `samples(for:since:)` : échantillons lisibles avec `t >= since`, triés par `t` croissant ; fichier absent → `[]`.
- `remove` : supprime les deux fichiers du compte et sa mémoire (un relevé identique au précédent sera donc réécrit). Un fichier absent n'est pas une erreur.
- `removeAll` : supprime tout le contenu de `history/` et toute la mémoire.
- `checkOwner` : applique l'étape 1 de `record` à une identité déjà hachée, sans échantillon ; renvoie `true` si l'historique a été purgé.
- `stage` / `restoreStaged` / `discardStaged` : mettent l'historique de côté (fichiers renommés en `.staged`, ni lus ni complétés), le remettent en place ou le suppriment. `stage` date les fichiers mis de côté de l'instant de l'opération et annule ses déplacements s'il échoue en route ; un fichier `.staged` de plus d'une heure est supprimé par `maintain`.
- `samples` ne garde le verrou que pour lire le fichier, pas pour le décoder ; `maintain` le prend fichier par fichier.
- `maintain(keeping:)` : supprime les fichiers de `history/` dont l'UUID n'est pas dans `accounts` (orphelins) et qui n'ont pas été modifiés depuis une heure (un compte tout juste ajouté n'est pas un orphelin), et applique la rétention de l'étape 2 à chaque fichier restant, même si le compte ne reçoit plus de relevé. Ne lève pas : journalise.

## Calculs (`Sources/AIUsageCore/Model/HistoryMath.swift`, nouveau)

Fonctions pures, sans horloge ni fichier. Tous les totaux sont calculés sur les échantillons bruts, jamais sur des points réduits pour l'affichage.

### Séries et plages

Une **série** est une clé : l'identifiant d'une fenêtre, ou `"balance:<devise>"` pour un solde. Un échantillon qui ne contient pas la clé n'existe pas pour cette série.

```swift
public enum HistoryRange: Int, CaseIterable, Sendable {
    case h1 = 1, h4 = 4, h8 = 8, h12 = 12, h24 = 24, d3 = 72, d7 = 168, d30 = 720   // heures
    public var duration: TimeInterval
    public var bucket: TimeInterval
}
```

| Plage | 1 h | 4 h | 8 h | 12 h | 24 h | 3 j | 7 j | 30 j |
|---|---|---|---|---|---|---|---|---|
| Tranche (`bucket`) | 5 min | 15 min | 30 min | 30 min | 1 h | 3 h | 6 h | 24 h |
| Nombre de tranches | 12 | 16 | 16 | 24 | 24 | 24 | 28 | 30 |

La plage va de `start = now - duration` à `now`. Un instant `t` est **dans la plage** si `start <= t <= now`.

### Interruptions

Deux échantillons consécutifs d'une série séparés de **plus de 45 minutes** forment une interruption (`HistoryMath.gap = 2700`) : l'application ne tournait pas. La courbe est coupée à cet endroit et aucune consommation n'est comptée entre les deux.

### Consommation

Les consommations d'une série se calculent en parcourant **tous** ses échantillons fournis, dans l'ordre, avec une référence `high` :

- Premier échantillon : aucune consommation ; `high = valeur`.
- Paire `prev`, `cur` séparée par une interruption : aucune consommation ; `high = valeur de cur`.
- **Fenêtre**, valeur = pourcentage consommé `c` :
  - *Nouveau cycle* si `prev.resetsAt` existe, `prev.resetsAt <= cur.t`, et : soit `cur.resetsAt` existe et `cur.resetsAt > prev.resetsAt + 60 s` ; soit `cur.resetsAt` est absent et l'échéance a été franchie entre les deux relevés (`prev.t < prev.resetsAt`). Consommation = `c` (ce qui a été consommé depuis la remise à zéro, que `c` soit inférieur ou supérieur à l'ancienne valeur) ; `high = c`.
  - Sinon, si `c >= high` : consommation = `c - high` ; `high = c`.
  - Sinon, si `high - c >= 5` : baisse franche sans échéance franchie (fenêtre glissante, correction du fournisseur). Consommation = 0 ; `high = c`.
  - Sinon (petit recul, bruit) : consommation = 0 ; `high` inchangé. Ainsi `50 → 49 → 50` ne compte rien.
- **Solde**, valeur = montant `c` (ici `high` est le dernier montant) : consommation = `max(0, high - c)` ; `high = c`. Une recharge ne compte pas.

Chaque consommation est datée de `cur.t` et dure `cur.t - prev.t` (sa **durée observée**). Elle appartient à la plage si `cur.t` est dans la plage, même si `prev.t` précède `start`.

Exemples attendus (fenêtre, relevés toutes les 5 minutes, `R` = échéance) :

| Relevés | Consommations |
|---|---|
| `20 → 30`, même `R` à venir | `10` |
| `20 (R = 12 h) → 30 (R = 17 h)`, le second relevé après 12 h | `30` |
| `95 (R = 12 h) → 3 (R = 17 h)`, le second après 12 h | `3` |
| `80 → 79`, même `R` déjà dépassée aux deux relevés | `0` |
| `80 (R déjà dépassée) → 79 (sans R)` | `0` |
| `80 (R = 12 h, relevé avant 12 h) → 4 (sans R)`, le second après 12 h | `4` |
| `50 → 49 → 50`, sans `R` | `0`, `0` |
| `60 → 20 → 25`, sans `R` | `0`, `5` |
| `40 → 40 → 41`, `R` qui glisse de 5 minutes à chaque relevé sans être franchie | `0`, `1` |
| `20 → 30`, relevés séparés de 2 h | aucune |

### Fonctions

```swift
public struct HistoryPoint: Equatable, Sendable { public var t: Date; public var value: Double; public var segment: Int }
public struct HistoryBucket: Equatable, Sendable { public var start: Date; public var end: Date; public var value: Double }
public enum HistoryOutlook: Equatable, Sendable { case exhausted(Date), holdsUntilReset }
public struct HistorySummary: Equatable, Sendable {
    public var current: Double?        // dernier échantillon de la plage : pourcentage restant (0…100) ou montant
    public var consumed: Double
    public var ratePerHour: Double?
    public var outlook: HistoryOutlook?
}
public enum HistoryMath {
    public static let gap: TimeInterval = 2700
    public static func keys(in samples: [HistorySample], range: HistoryRange, now: Date) -> [String]
    public static func remaining(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date, maxPoints: Int = 600) -> [HistoryPoint]
    public static func pace(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date) -> [HistoryBucket]
    public static func cumulative(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date, maxPoints: Int = 600) -> [HistoryPoint]
    public static func summary(_ samples: [HistorySample], key: String, range: HistoryRange, now: Date) -> HistorySummary
}
```

Toutes reçoivent **tout** l'historique du compte, trié : la référence `high` est ainsi la même quelle que soit la plage, et seules les consommations datées dans la plage sont retenues. `maxPoints >= 2` est une précondition.

- **`keys`** : les clés qui ont au moins un échantillon **dans la plage**, fenêtres d'abord puis soldes, chaque groupe trié par ordre alphabétique de clé.
- **`remaining`** : un point par échantillon de la série dans la plage. Valeur : fenêtre → `100 - min(100, max(0, pourcentage))` ; solde → montant. `segment` vaut 0 au premier point et augmente de 1 à chaque interruption entre deux points consécutifs.
- **`pace`** : exactement `duration / bucket` tranches contiguës, la tranche `i` allant de `start + i × bucket` à `start + (i + 1) × bucket` ; la dernière finit à `now`. Aucun alignement sur l'heure locale. Une consommation de la plage datée `t` va dans la tranche `min(n - 1, floor((t - start) / bucket))`. Les tranches vides valent 0.
- **`cumulative`** : `[]` si la série n'a aucun échantillon dans la plage. Sinon un premier point `(start, 0)`, puis un point par consommation de la plage (y compris nulle), valeur = somme courante. `segment` vaut toujours 0.
- **Réduction** (`remaining` et `cumulative`) : s'il y a plus de `maxPoints` points, garder le premier, puis le dernier point de chacun des `maxPoints - 1` intervalles égaux qui découpent la plage (un point daté `now` appartient au dernier intervalle). Le résultat a au plus `maxPoints` points, contient le dernier point d'origine, et chaque point garde son `segment`.
- **`summary`** :
  - `current` : valeur `remaining` du dernier échantillon de la plage, `nil` s'il n'y en a pas ;
  - `consumed` : somme des consommations de la plage ;
  - `ratePerHour` : `consumed` divisé par la somme, en heures, des durées observées des consommations de la plage (nulles comprises) ; `nil` si cette somme est inférieure à 10 minutes ou si `consumed == 0` ;
  - `outlook`, règles appliquées dans cet ordre : `nil` si `ratePerHour` ou `current` est `nil`, si `current <= 0`, ou si le dernier échantillon de la plage date de plus de 45 minutes avant `now`. Date d'épuisement = dernier échantillon + `current / ratePerHour` heures. Pour une fenêtre dont le dernier `resetsAt` est postérieur au dernier échantillon et antérieur ou égal à cette date : `.holdsUntilReset`. Sinon, si la date dépasse `now + 30 jours` : `nil`. Sinon `.exhausted(date)`.

## Branchement (`Sources/AIUsage/Store/UsageStore.swift`)

- `UsageStore` possède un `HistoryStore(paths: paths)` et un compteur observable `historyRevision`, incrémenté après chaque modification effective de l'historique (ligne écrite, suppression, effacement).
- **Enregistrer** : uniquement dans `refreshOne`, cas `.success`, après `states[account.id] = .ok(usage)` : `if history.record(usage) { historyRevision += 1 }`. Rien d'autre n'enregistre : ni les états restaurés du cache, ni la statusline, ni les états périmés ou en erreur.
- **Supprimer l'historique d'un compte** :
  - dans `remove(_:)`, une fois `accounts.json` réécrit (échec → `storageError`, comme les autres écritures) ;
  - dans `invalidateAPIUsage`, par `try history.stage(id)` : la clé API change, le solde suivant peut être celui d'un autre compte, et un échec doit annuler la modification comme le fait déjà l'écriture du cache. `saveAPIKeyAccount` supprime ensuite l'historique mis de côté si le changement aboutit, et le remet en place s'il est annulé ; si l'ancienne clé n'a pas pu être rétablie (`rollbackFailed` du coordinateur), il le supprime aussi, la clé active étant incertaine. Un simple renommage ne passe pas par là et garde l'historique.
  - dans `applyIdentity`, pour toute identité non vide : `history.checkOwner` (et `historyRevision += 1` s'il a purgé), puis `history.remove` dans le cas `.different` : une identité reçue avec une réponse en échec masque aussitôt l'ancienne courbe, même après une déconnexion ;
  - le changement de propriétaire est de toute façon revérifié dans `HistoryStore.record` (étape 1), y compris après une déconnexion ou « Réinitialiser le cache », qui font oublier l'identité à `UsageStore`.
- **Au lancement puis une fois par jour** (hors démo), depuis l'horloge du store et non depuis les actualisations, hors du fil principal, seulement si `accounts.json`, relu à ce moment-là, existe et se décode : `history.maintain` reçoit les comptes en mémoire et ceux du fichier.
- `clearCache()` ne touche pas à l'historique.
- Nouvelles méthodes :
  - `func history(for account: UUID) async -> [HistorySample]` : tout l'historique du compte, lu hors du fil principal (`Task.detached`, en capturant le `HistoryStore` avant de quitter le fil principal) ;
  - `func clearHistory()` : `removeAll` (échec → `storageError`), puis `historyRevision += 1`.
- **Limite connue** : pour une clé DeepSeek lue dans un élément de trousseau existant, remplacer le secret de cet élément en dehors de l'application n'est pas détectable ; l'historique continue. « Effacer l’historique » sert à cela.
- **Mode démonstration** (`isDemo`) : aucun fichier d'historique n'est lu ni écrit (`record`, `maintain` et les suppressions ne sont pas appelés). `history(for:)` renvoie un historique synthétique de 30 jours, un échantillon toutes les 5 minutes jusqu'à l'instant de création des données de démonstration, sans aléa. Pour chaque fenêtre de démonstration de pourcentage `P`, d'échéance `R` et de durée `D` : la position dans le cycle est `pos(t) = fraction de ((t - (R - D)) / D)` ramenée dans `[0, 1[`, la valeur est `min(100, P × pos(t) / pos(instant de démo))`, et le `resetsAt` de l'échantillon est la fin du cycle qui contient `t`. La valeur à l'instant de démonstration est donc exactement celle du panneau. Après `clearHistory()` en démo, la méthode renvoie `[]`.

## Interface

### Entrée : panneau (`Sources/AIUsage/Views/UsageViews.swift`)

Dans le pied de `PopoverView`, première ligne : `Actualiser`, le libellé de report (`DeferredRefreshLabel`) juste après, un `Spacer`, puis à droite un bouton **Historique…** (`Label(L("Historique…"), systemImage: "chart.xyaxis.line")`). Il appelle `HistoryWindow.show(store: store, account: only)`. Il est masqué quand aucun compte n'est activé.

### Fenêtre (`Sources/AIUsage/Views/HistoryView.swift`, nouveau)

`@MainActor enum HistoryWindow` garde une seule `NSWindow`, créée en AppKit (le panneau par compte vit dans un `NSPopover`, hors de toute scène SwiftUI) :

- `static func show(store: UsageStore, account: UUID?)` : crée la fenêtre au besoin (`isReleasedWhenClosed = false`, styles `titled, closable, miniaturizable, resizable`, taille initiale 760 × 540, minimum 620 × 440, centrée à la création), remplace son contenu par un nouveau `HistoryView` (ainsi la langue et le compte sont à jour), met le titre à `L("Historique")`, active l'application et passe la fenêtre au premier plan.
- `account == nil` → premier compte activé.

`HistoryView(store:account:preset:)` — `preset` est optionnel et fournit des échantillons, une plage, une visualisation et un `now` déjà prêts (utilisé par les captures ; dans ce cas rien n'est chargé ni mémorisé). De haut en bas, marges de 16 points :

1. **Barre du haut** : à gauche le compte — un `Picker` en menu sur les comptes activés (icône du fournisseur et `displayName`), ou un simple texte s'il n'y en a qu'un. À droite, la plage : `Picker` segmenté sur `HistoryRange.allCases`, libellés `String(format: L("%d h"), n)` pour 1, 4, 8, 12, 24 et `String(format: L("%d j"), n)` pour 3, 7, 30.
2. **Visualisation** : `Picker` segmenté **Restant · Rythme · Cumul**.
3. **Séries** : une rangée de pastilles à bascule (retour à la ligne si besoin), une par série, avec un point de couleur et le libellé.
4. **Graphique** : occupe toute la place restante.
5. **Résumé** : une carte par série active, en rangée défilante horizontalement.

La plage et la visualisation sont mémorisées (`@AppStorage("AIUsageHistoryRange")`, `@AppStorage("AIUsageHistoryMode")`) ; valeurs par défaut : 24 h et Restant.

**Séries proposées** : `HistoryMath.keys(in:range:now:)`.

- Compte à **fenêtres** : sélection multiple, toutes actives à l'ouverture ; au moins une reste active (désactiver la dernière est sans effet).
- Compte à **solde** : une seule série active à la fois (deux devises ne partagent pas un axe) ; la première à l'ouverture.
- Libellé d'une fenêtre : celui de la fenêtre de même identifiant dans l'usage courant du compte (`displayLabel()`, précédé de `group + " · "` si elle a un groupe). Si elle n'y figure plus : `UsageWindow(id: clé, label: clé, percent: 0).displayLabel()`.
- Libellé d'un solde : `L("Solde")`, suivi de la devise s'il y en a plusieurs.
- Couleur : par position dans la liste des séries, sur le cycle `blue, orange, green, purple, pink, teal, indigo, brown` (couleurs système SwiftUI, valables en clair et en sombre). La couleur d'une série ne change pas quand on en masque une autre.

**Chargement** : `store.history(for:)`, relancé par `.task(id:)` quand le compte ou `store.historyRevision` changent (changer de plage ne relit rien). Dès que le compte change, les données affichées sont vidées avant la lecture ; un résultat n'est publié que si la tâche n'a pas été annulée. Si le compte sélectionné n'est plus activé, sélectionner le premier compte activé, ou afficher l'état vide s'il n'y en a plus.

**Calcul** : `now` est `store.now` (l'horloge du store, qui avance toutes les 30 secondes et à chaque actualisation) : la plage glisse et une estimation trop ancienne disparaît même si plus rien n'est enregistré. Les résultats de `HistoryMath` sont recalculés hors du fil principal quand les échantillons, la plage, la visualisation ou `now` changent, et gardés dans l'état de la vue : ils ne sont pas refaits à chaque survol.

**Visualisations** (axe horizontal : de `start` à `now`, dates formatées avec `appLocale()` — heure:minute jusqu'à 24 h, jour et heure au-delà) :

- **Restant** — une courbe par série active : `LineMark` avec `interpolationMethod(.monotone)` et `series: .value(…, "<clé>#<segment>")` pour ne pas relier les interruptions ; `foregroundStyle` fixé à la couleur de la série. Un segment d'un seul point est tracé par un `PointMark`. Avec une seule série active, un dégradé léger sous la courbe (`AreaMark` avec le même identifiant de série, de 25 % d'opacité à 0). Axe vertical : fixé de 0 à 100, graduations en `%`, pour les fenêtres ; automatique (valeurs négatives comprises) pour un solde.
- **Rythme** — consommation par tranche. Un petit graphique par série active : un `RectangleMark(xStart:xEnd:yStart:yEnd:)` par tranche, de `0` à sa valeur, avec un léger espace entre tranches et des coins arrondis de 2 points (ne pas utiliser `BarMark(xStart:xEnd:y:)`, qui trace une barre horizontale). Les graphiques sont empilés verticalement, de hauteurs égales, chacun précédé de son libellé ; l'ensemble défile verticalement si chaque graphique ferait moins de 110 points de haut. Axe vertical automatique à partir de 0.
- **Cumul** — une courbe par série active, de 0 à gauche jusqu'au total consommé sur la plage (`LineMark`, `interpolationMethod(.stepEnd)`). Axe vertical automatique à partir de 0.

**Survol** (`chartXSelection(value:)` sur une date) : sur Restant et Cumul, un trait vertical (`RuleMark`) suit le pointeur et une étiquette donne l'heure et, pour chaque série active, sa valeur (pastille de couleur, libellé, valeur) : le point le plus proche pour Restant, le dernier point à gauche du pointeur pour Cumul. Sur Rythme, la tranche survolée est mise en valeur et une étiquette donne son intervalle et sa valeur. L'étiquette reste dans les limites du graphique.

**Formats** : pourcentages en entiers pour l'état (`87 %`), une décimale pour les consommations inférieures à 10 (`+4,2 %`), formatés avec `appLocale()` ; montants avec `formatBalance`. Une consommation de fenêtre s'exprime en points de quota : `+23 %`.

**Carte de résumé** (largeur minimale 150) : point de couleur et libellé ; valeur courante en grand (`HistorySummary.current`, `—` si `nil`) ; ligne `L("Consommé sur la période")` avec `consumed` ; le rythme (`4,2 %/h`, ou montant suivi de `/h`) s'il existe ; puis l'estimation : `String(format: L("Épuisé vers %@"), date)` (heure:minute si c'est aujourd'hui, sinon jour abrégé et heure, avec `appLocale()`), en orange, ou `L("Tient jusqu’à la réinitialisation")` en secondaire, ou rien.

**État vide** : si `keys` est vide, le graphique est remplacé par une icône `chart.xyaxis.line`, `L("Aucune donnée sur cette période")` et, en secondaire, `L("L’historique se remplit à chaque actualisation.")`. Les pastilles et le résumé sont alors masqués.

**Accessibilité** : chaque graphique porte un libellé (`Historique`, la visualisation, le nom de la série pour Rythme) ; chaque carte de résumé est un seul élément dont la valeur reprend ses lignes de texte.

### Réglages (`Sources/AIUsage/Views/SettingsView.swift`)

Dans **Avancé → Diagnostic**, après « Réinitialiser le cache » : bouton **Effacer l’historique**, qui ouvre un `confirmationDialog` dont l'unique action, destructrice, porte le même libellé et appelle `store.clearHistory()`.

### Captures de démonstration (`Sources/AIUsage/AIUsageApp.swift`)

`renderDemo` produit aussi `history-light` et `history-dark` (760 × 540), en anglais : `HistoryView` du compte Claude de démonstration avec un `preset` (échantillons de démonstration chargés avant le rendu, plage 24 h, visualisation Restant).

## Textes

Treize nouvelles chaînes (source en français), à traduire dans les vingt-six autres langues :

| Clé | en | it | es | de | pt-BR |
|---|---|---|---|---|---|
| `Historique` | History | Cronologia | Historial | Verlauf | Histórico |
| `Historique…` | History… | Cronologia… | Historial… | Verlauf… | Histórico… |
| `%d h` | %d h | %d h | %d h | %d h | %d h |
| `%d j` | %d d | %d g | %d d | %d T | %d d |
| `Restant` | Remaining | Rimanente | Restante | Verbleibend | Restante |
| `Rythme` | Pace | Ritmo | Ritmo | Tempo | Ritmo |
| `Cumul` | Cumulative | Cumulato | Acumulado | Kumuliert | Acumulado |
| `Aucune donnée sur cette période` | No data for this period | Nessun dato per questo periodo | Sin datos en este periodo | Keine Daten für diesen Zeitraum | Sem dados neste período |
| `L’historique se remplit à chaque actualisation.` | History fills in with each refresh. | La cronologia si riempie a ogni aggiornamento. | El historial se completa con cada actualización. | Der Verlauf füllt sich mit jeder Aktualisierung. | O histórico é preenchido a cada atualização. |
| `Consommé sur la période` | Used over the period | Consumato nel periodo | Consumido en el periodo | Im Zeitraum verbraucht | Consumido no período |
| `Épuisé vers %@` | Runs out around %@ | Esaurimento verso %@ | Se agota hacia %@ | Aufgebraucht gegen %@ | Esgota por volta de %@ |
| `Tient jusqu’à la réinitialisation` | Lasts until reset | Basta fino al ripristino | Alcanza hasta el restablecimiento | Reicht bis zur Zurücksetzung | Dura até a redefinição |
| `Effacer l’historique` | Clear history | Cancella la cronologia | Borrar historial | Verlauf löschen | Limpar histórico |

L'apostrophe des clés est l'apostrophe typographique `’` (U+2019), les points de suspension sont le caractère `…`. Dans le code, chaque texte passe par `L("…")` avec la clé exacte du tableau.

Répartition du travail :

1. **À coder** : ajouter les treize clés, avec leur traduction, à chacun des vingt et un fichiers `translations/<code>.json` (`cs`, `da`, `el`, `fi`, `hu`, `id`, `ja`, `ko`, `nb`, `nl`, `pl`, `pt-PT`, `ro`, `ru`, `sv`, `th`, `tr`, `uk`, `vi`, `zh-Hans`, `zh-Hant`), en gardant leur mise en forme (objet JSON plat, indentation et ordre des clés existants). Règles de traduction : celles de `tasks/002-languages.md` (concision, arguments `%d` et `%@` conservés à l'identique, vocabulaire d'Apple, même terme que les traductions existantes de « Réinitialisation » et « Actualiser » dans chaque fichier).
2. **Fait ensuite au terminal par la personne qui relit** — ne pas ouvrir ni modifier `Sources/AIUsage/Resources/Localizable.xcstrings` (plus d'un mégaoctet) ni les `Sources/AIUsageCore/Resources/*.lproj/Localizable.strings` (générés) : dans l'ordre, ajouter au catalogue les treize clés avec les cinq traductions du tableau, lancer `python3 scripts/import-translations.py translations`, `make localize`, puis `make test`.

## README

- Section **Features** : une puce sur l'historique (courbes de quota restant, rythme et cumul de consommation sur 1 h à 30 jours).
- Section **Local data** : ajouter `history/` à l'arborescence (« Usage history, 30 days per account ») et préciser dans le paragraphe suivant que l'historique ne contient que des pourcentages, des dates de réinitialisation, des soldes et une identité hachée, et qu'il s'efface depuis **Settings → Advanced**.

`README.md` contient des modifications non validées sans rapport (section des commandes de développement) : ne toucher qu'à ces deux passages.

## Tests (`Tests/AIUsageCoreTests/HistoryTests.swift`, nouveau, hors ligne)

Avec `AppPaths(root:)` sur un dossier temporaire supprimé en fin de test, et des dates fixes.

`HistorySample` et `HistoryStore` :
- un échantillon écrit puis relu est égal (fenêtres avec et sans `resetsAt`, `resetsAt` et `fetchedAt` à fractions de seconde, solde négatif) ; la ligne n'a que les clés `t`, `w`, `b` ; `balances` vide ou `nil` → pas de `b` ;
- valeurs identiques à moins de 15 minutes : une seule ligne ; à 15 minutes ou plus : deux lignes ; valeur changée : nouvelle ligne ; la déduplication tient après recréation du `HistoryStore` (redémarrage) ;
- un échantillon de même seconde ou plus ancien que le dernier est ignoré ; un usage sans fenêtre ni solde n'écrit rien ;
- une ligne illisible au milieu est ignorée ; une dernière ligne tronquée sans `\n` suivie d'un `record` donne un fichier dont le nouvel échantillon se relit ;
- les lignes de plus de 30 jours sont retirées au premier `record`, et par `maintain` sans aucun `record` ; `maintain` supprime les fichiers orphelins et garde les autres ;
- propriétaire : A puis B différent → il ne reste que le relevé de B, y compris après recréation du store entre les deux ; A puis identité vide puis A → tout est gardé ;
- `samples(since:)` filtre et trie ; fichier absent → `[]` ;
- `remove` ne touche qu'un compte et permet de réécrire un relevé identique ; `removeAll` supprime tout ;
- fichiers en `0600` (y compris après réécriture de rétention), dossier en `0700`.

`HistoryMath` :
- chaque ligne du tableau d'exemples de « Consommation » ; solde : dépense, recharge → 0, solde négatif ;
- `remaining` : valeurs bornées à 0…100, changement de `segment` après une interruption, aucun point hors plage, réduction avec `maxPoints = 3` (premier et dernier gardés, au plus 3 points) ; une petite baisse suivie d'un retour (`50`, puis `49` pendant une heure, puis `50`) donne la même consommation nulle sur 1 h et sur 24 h ;
- `pace` : 12 tranches de 5 minutes exactement pour 1 h, 30 pour 30 j, bornes contiguës de `start` à `now`, consommation datée `now` dans la dernière tranche, consommation datée avant `start` exclue, somme des tranches égale à `summary.consumed` ;
- `cumulative` : départ à `(start, 0)`, valeurs croissantes, dernier point égal à `consumed` même après réduction, `[]` sans échantillon ;
- `summary` : rythme `nil` sous 10 minutes observées ou sans consommation ; `.exhausted` avant l'échéance ; `.holdsUntilReset` ; `nil` au-delà de 30 jours (cas sans échéance avant la date d'épuisement), si le dernier relevé a plus de 45 minutes, ou si `current <= 0` ; solde sans échéance ;
- `keys` : seulement les clés présentes dans la plage, fenêtres avant soldes, ordre alphabétique.

Commande : `make test`.

## Critères d'acceptation

- `make test` et `python3 scripts/localize.py --check` passent ; `make build` compile sans avertissement nouveau.
- Après deux actualisations espacées, `~/Library/Application Support/AIUsage/history/<UUID>.jsonl` existe en `0600` et contient une ligne par changement de valeur.
- `make demo` : le bouton **Historique…** du panneau ouvre la fenêtre ; les huit plages et les trois visualisations affichent des courbes ; masquer une série ne change pas la couleur des autres ; le survol affiche les valeurs.
- Supprimer un compte supprime son historique ; **Effacer l’historique** vide la fenêtre ouverte après confirmation.
- Changer la langue puis rouvrir la fenêtre l'affiche dans la nouvelle langue.
