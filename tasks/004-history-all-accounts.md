# 004 — Historique : tous les comptes à la fois

## But

La fenêtre Historique (spec `tasks/003-history.md`, déjà livrée) n'affiche qu'un compte à la fois. Ajouter une entrée **Tous les comptes** qui montre les séries de tous les comptes activés en même temps, bien que leurs échelles diffèrent (pourcentages de quota, soldes en devises), avec deux dispositions au choix : **Empilés** (un graphique par compte) ou **Superposés** (un seul graphique).

Rien ne change dans l'enregistrement ni dans les fichiers `history/`. La vue d'un seul compte garde exactement son comportement actuel.

## Hors périmètre

- Conversion entre devises, total de plusieurs comptes, second axe vertical.
- Mémoriser le compte choisi d'une ouverture à l'autre.
- Solde dans l'historique de démonstration.

## Calcul (`Sources/AIUsageCore/Model/HistoryMath.swift`)

Une fonction pure de plus :

```swift
/// Rescales points so that their highest value reaches `top`. Used to draw a balance on a percentage axis.
public static func scaled(_ points: [HistoryPoint], to top: Double) -> [HistoryPoint]
```

- `maximum` = la plus grande `value` des points. Si la liste est vide → `[]`.
- Si `maximum <= 0` ou `top <= 0` : toutes les valeurs deviennent `0`.
- Sinon chaque valeur devient `max(0, value) * top / maximum`. `t` et `segment` sont inchangés, l'ordre aussi.

## Interface (`Sources/AIUsage/Views/HistoryView.swift`)

### Portée

```swift
enum HistoryScope: Hashable { case account(UUID), all }
enum HistoryLayout: String, CaseIterable { case stacked, overlaid }   // titres : L("Empilés"), L("Superposés")
```

- L'état `selection: UUID?` devient une portée. `HistoryView(store:account:preset:)` garde sa signature : `account` non nul → `.account(id)` ; `nil` → premier compte activé. `HistoryWindow.show(store:account:)` ne change pas.
- Le `Picker` de compte, affiché seulement s'il y a au moins deux comptes activés, reçoit en première entrée **Tous les comptes** (`Label(L("Tous les comptes"), systemImage: "square.stack.3d.up")`), suivie d'un `Divider()`, puis des comptes comme aujourd'hui.
- Si la portée est `.all` et qu'il ne reste qu'un compte activé, ou si le compte choisi n'est plus activé : revenir au premier compte activé (état vide s'il n'y en a plus).
- `HistoryPreset` reçoit `scope: HistoryScope? = nil` (prioritaire sur `account` quand il est fourni), `layout: HistoryLayout = .stacked`, et ses échantillons deviennent `samples: [UUID: [HistorySample]]`.

### Séries

Une série est désormais identifiée par le compte **et** la clé :

```swift
struct HistorySeries: Hashable, Sendable { var account: UUID; var key: String }
```

Les états et résultats aujourd'hui indexés par clé (`activeKeys`, `Derived.keys/points/buckets/summaries`, couleur, libellé, valeurs de survol, cartes) passent à `HistorySeries`. L'ordre des séries : comptes dans l'ordre de `store.enabledAccounts`, puis pour chacun l'ordre de `HistoryMath.keys`. En portée `.account`, la liste ne contient que les séries de ce compte : le rendu doit être identique à l'actuel.

- **Chargement** : en portée `.all`, `store.history(for:)` pour chaque compte activé ; relancé quand la portée, `store.historyRevision` ou la liste des comptes activés changent. Les données affichées sont vidées dès que la portée change. Un résultat n'est publié que si la tâche n'a pas été annulée.
- **Calcul** : comme aujourd'hui (hors du fil principal, annulable, relancé quand les échantillons, la plage, la visualisation ou `now` changent), pour chaque compte.
- **Libellé** : en portée `.account`, inchangé. En portée `.all`, `account.displayName + " · " + libellé actuel` dans les pastilles, les cartes et l'étiquette de survol du graphique superposé ; dans un graphique empilé (titré par le compte), le libellé court suffit dans l'étiquette de survol. Le libellé d'une fenêtre se cherche dans l'usage courant du compte de la série.
- **Couleur** : par position dans la liste complète des séries, sur le cycle porté à douze couleurs dans toutes les portées : `blue, orange, green, purple, pink, teal, indigo, brown, red, mint, cyan, yellow` (les huit premières ne changent pas). Masquer une série ne change pas la couleur des autres.
- **Séries actives** :
  - portée `.account` : règles actuelles ;
  - portée `.all` : à l'ouverture, chaque compte reçoit sa règle d'ouverture actuelle (compte ayant une série de solde → sa première série seulement ; sinon toutes ses séries). Une pastille de fenêtre bascule, et en s'activant désactive les séries de solde du même compte (un graphique empilé ne mêle jamais pourcentages et devise). Une pastille de solde inactive active cette série et désactive les autres séries du même compte ; active, elle se désactive. Au moins une série reste active sur l'ensemble des comptes : désactiver la dernière est sans effet. Quand la liste des séries change (plage, actualisation) : les séries actives encore présentes le restent ; un compte qui n'avait aucune série dans la liste précédente reçoit sa règle d'ouverture ; si plus aucune série n'est active, chaque compte reçoit sa règle d'ouverture.

### Disposition

Un `Picker` segmenté **Empilés · Superposés**, à droite sur la ligne de la visualisation (`modeControl`, `Spacer`, disposition), mémorisé dans `@AppStorage("AIUsageHistoryLayout")` (défaut `stacked`). Il n'est affiché qu'en portée `.all` avec la visualisation Restant ou Cumul. En portée `.account` il n'a aucun effet.

**Rythme**, portée `.all` : comme aujourd'hui, un petit graphique par série active, avec le libellé complet (compte compris).

**Empilés** (Restant et Cumul) : un graphique par compte ayant au moins une série active, dans l'ordre des comptes, chacun précédé d'un titre `Label(account.displayName, systemImage: account.provider.symbol)` en `caption`, secondaire. Chaque graphique est exactement celui de la vue d'un seul compte pour les séries actives de ce compte (axe vertical 0–100 pour des fenêtres, automatique pour un solde ; Cumul : automatique à partir de 0 selon le maximum de ce compte ; en Restant seulement, dégradé sous la courbe si le compte n'a qu'une série active ; Cumul reste une simple ligne). Hauteurs égales, au moins 120 points chacun, l'ensemble défilant verticalement si la place manque (même principe que `paceCharts`). Tous partagent le même domaine horizontal et le même `selectedDate` : le trait de survol apparaît dans tous les graphiques, et chaque étiquette donne l'heure et les valeurs des séries de son graphique.

**Superposés** : un seul graphique pour toutes les séries actives.

- **Restant** : axe vertical 0–100, graduations en `%`. Les séries à fenêtre sont tracées telles quelles. Chaque série de solde est tracée avec `HistoryMath.scaled(points, to: 100)`, appliqué aux points déjà réduits pour l'affichage (ceux de `HistoryMath.remaining`) : le maximum est celui des points tracés. Pas de dégradé sauf s'il n'y a qu'une série active en tout.
- **Cumul** : axe vertical automatique à partir de 0 (maximum × 1,1, comme aujourd'hui), calculé sur les séries à fenêtre actives. Chaque série de solde est tracée avec `HistoryMath.scaled(points, to: plafond)`, où `plafond` est le plus grand total des séries à fenêtre actives, ou `100` s'il n'y en a pas ou s'il vaut 0. L'axe va de 0 à `plafond × 1,1` : le solde atteint donc le plafond, sous la marge de 10 %.
- Le survol et les cartes donnent toujours les **vraies** valeurs (montant du solde avec `formatBalance`), jamais la valeur remise à l'échelle.
- Quand au moins une série de solde est active, une ligne `L("Soldes à leur propre échelle")` en `caption2`, secondaire, sous le graphique.

Les **cartes de résumé** : une par série active, toutes portées confondues, dans l'ordre des séries.

**État vide** : aucune série sur aucun compte → état vide actuel.

**Accessibilité** : le libellé d'un graphique empilé ajoute le nom du compte.

### Captures de démonstration (`Sources/AIUsage/AIUsageApp.swift`)

Adapter les deux captures existantes au nouveau `HistoryPreset` (même rendu), et ajouter `history-all-light` et `history-all-dark` (760 × 640, anglais) : portée `.all`, disposition `stacked`, 24 h, Restant, avec l'historique de démonstration de chaque compte activé.

## Textes

Quatre nouvelles chaînes (source en français) :

| Clé | en | it | es | de | pt-BR |
|---|---|---|---|---|---|
| `Tous les comptes` | All accounts | Tutti gli account | Todas las cuentas | Alle Konten | Todas as contas |
| `Empilés` | Stacked | Impilati | Apilados | Gestapelt | Empilhados |
| `Superposés` | Overlaid | Sovrapposti | Superpuestos | Überlagert | Sobrepostos |
| `Soldes à leur propre échelle` | Balances on their own scale | Saldi su scala propria | Saldos en su propia escala | Guthaben mit eigener Skala | Saldos em escala própria |

Dans le code, chaque texte passe par `L("…")` avec la clé exacte.

Répartition, comme pour la spec 003 :

1. **À coder** : ajouter les quatre clés, traduites, aux vingt et un fichiers `translations/<code>.json` (`cs`, `da`, `el`, `fi`, `hu`, `id`, `ja`, `ko`, `nb`, `nl`, `pl`, `pt-PT`, `ro`, `ru`, `sv`, `th`, `tr`, `uk`, `vi`, `zh-Hans`, `zh-Hant`), en gardant leur mise en forme. Règles de `tasks/002-languages.md` : concision, vocabulaire d'Apple, même mot pour « compte » et « solde » que les traductions déjà présentes dans chaque fichier (clés `Comptes`, `Solde`).
2. **Fait ensuite au terminal par la personne qui relit** — ne pas ouvrir ni modifier `Sources/AIUsage/Resources/Localizable.xcstrings` ni les `Sources/AIUsageCore/Resources/*.lproj/Localizable.strings` : ajout au catalogue, `python3 scripts/import-translations.py translations`, `make localize`.
3. `README.md` (modifications non validées sans rapport : ne pas y toucher en codant) : la personne qui relit complète la puce « Usage history charts » de **Features** pour mentionner la vue de tous les comptes, et ajoute des captures des courbes (`history-*` copiées dans `docs/assets/`).

## Tests (`Tests/AIUsageCoreTests/HistoryTests.swift`)

`HistoryMath.scaled` : liste vide → `[]` ; le maximum atteint `top` et les autres valeurs gardent leurs proportions ; `t` et `segment` conservés ; valeurs négatives ramenées à 0 ; maximum nul ou négatif → tout à 0 ; `top <= 0` → tout à 0.

Commande : `make test`.

## Critères d'acceptation

- `make test` passe ; `make build` compile sans avertissement nouveau.
- `make screenshots` : `history-light`/`history-dark` inchangées à l'œil ; `history-all-*` montrent un graphique par compte de démonstration, titré, avec les pastilles et cartes préfixées du nom du compte.
- Avec un seul compte activé, aucune entrée « Tous les comptes » ni sélecteur de disposition.
- En portée `.all` : basculer Empilés/Superposés garde les séries actives et leurs couleurs ; le survol affiche les vraies valeurs dans les deux dispositions ; en Restant superposé, un solde atteint la graduation 100 % à son maximum de la période et le survol y affiche son vrai montant (vérifié par la personne qui relit, sur un compte réel à solde : la démonstration n'en a pas).
