# 002 — Vingt-sept langues et suivi de la langue de macOS

## But

L'interface suit par défaut la langue de macOS et peut être fixée dans **Réglages → Général**. Le widget passe de six à vingt-sept langues.

Aujourd'hui : six langues (`fr`, `en`, `it`, `es`, `de`, `pt-BR`), réglage `Settings.language` qui vaut `"fr"` par défaut, aucune notion de langue du système.

## Hors périmètre

- Pas de formes plurielles, pas de changement de `aiusage-cli`.
- `NSAppleEventsUsageDescription` et les autres textes d'`Info.plist` restent tels quels.
- Pas de relecture par des locuteurs natifs.
- Les captures de démonstration (`make screenshots`) ne sont pas régénérées.

## Langues

Ordre d'affichage du sélecteur, code et nom affiché (toujours dans la langue elle-même) :

| Code | Nom affiché | | Code | Nom affiché |
|---|---|---|---|---|
| `en` | English | | `sv` | Svenska |
| `fr` | Français | | `da` | Dansk |
| `es` | Español | | `nb` | Norsk bokmål |
| `pt-PT` | Português | | `fi` | Suomi |
| `pt-BR` | Português (Brasil) | | `ja` | 日本語 |
| `de` | Deutsch | | `ko` | 한국어 |
| `it` | Italiano | | `zh-Hans` | 简体中文 |
| `pl` | Polski | | `zh-Hant` | 繁體中文 |
| `nl` | Nederlands | | `ru` | Русский |
| `tr` | Türkçe | | `th` | ไทย |
| `id` | Bahasa Indonesia | | `uk` | Українська |
| `cs` | Čeština | | `el` | Ελληνικά |
| `ro` | Română | | `vi` | Tiếng Việt |
| `hu` | Magyar | | | |

Vingt et une langues sont nouvelles : `pt-PT`, `pl`, `nl`, `tr`, `id`, `cs`, `ro`, `hu`, `sv`, `da`, `nb`, `fi`, `ja`, `ko`, `zh-Hans`, `zh-Hant`, `ru`, `th`, `uk`, `el`, `vi`.

## Modèle (`Sources/AIUsageCore/Model/AppLanguage.swift`)

- `AppLanguage` reçoit les vingt et un nouveaux cas, dans l'ordre du tableau (lecture colonne de gauche puis colonne de droite), avec `rawValue` = code et `nativeName` = nom affiché. `allCases` suit cet ordre.
- Nouvelle constante `AppLanguage.systemSetting = "system"` : valeur de `Settings.language` qui signifie « suivre macOS ».
- Nouvelle fonction pure et testable :

  ```swift
  public static func resolve(_ setting: String, preferred: [String] = Locale.preferredLanguages) -> AppLanguage
  ```

  - `setting` égal au `rawValue` d'un cas → ce cas ;
  - sinon (`"system"`, valeur inconnue ou vide) → première correspondance de `Bundle.preferredLocalizations(from: AppLanguage.allCases.map(\.rawValue), forPreferences: preferred)` ; sans correspondance → `.english`.
  - Attendus : `["pt-PT"]` → `pt-PT` ; `["pt-BR"]` → `pt-BR` ; `["zh-Hant-TW"]` → `zh-Hant` ; `["zh-Hans-CN"]` → `zh-Hans` ; `["nb-NO"]` → `nb` ; `["fr-CA", "en"]` → `fr` ; `["xx"]` → `en`. Si `Bundle.preferredLocalizations` ne donne pas ces résultats (par exemple pour `["no"]` ou `["zh-TW"]`), compléter par une correspondance explicite ; ces deux cas doivent donner `nb` et `zh-Hant`.

## Réglage (`Settings.language`, `UsageStore`)

- La valeur par défaut de `Settings.language` devient `"system"`. Un `settings.json` existant contient déjà une langue explicite : elle est conservée telle quelle (un utilisateur resté sur `"fr"` reste en français).
- `UsageStore.applyLanguage` écrit dans `UserDefaults` (clé `AIUsageLanguage`, et domaine volatil en mode démo) le **code résolu** par `AppLanguage.resolve`, jamais `"system"`. `L()` et `appLocale()` continuent de lire cette clé et ne changent pas ; leur repli `"fr"` reste.
- La langue du système est lue au lancement et à chaque changement des réglages. Pas d'observation en continu : un changement de langue de macOS est pris en compte au prochain lancement.
- `DemoScreenshots` et `renderDemo` continuent de fixer une langue explicite. Dans `renderDemo`, la boucle sur `AppLanguage.allCases` est limitée aux six langues d'origine (`fr`, `it`, `es`, `de`, `pt-BR`, hors anglais) pour ne pas produire vingt-six captures.

## Interface (`SettingsView.swift`, onglet Général)

Le sélecteur « Langue » propose d'abord « Système » (valeur `"system"`, nouvelle chaîne à traduire), puis un séparateur (`Divider()`), puis les vingt-sept langues par leur nom affiché, dans l'ordre du tableau. Le changement s'applique immédiatement, comme aujourd'hui.

## Catalogue et fichiers générés

- `Sources/AIUsage/Resources/Localizable.xcstrings` : chaque entrée reçoit les vingt et une nouvelles langues, état `translated`. La chaîne « Système » est ajoutée, traduite dans les vingt-six langues autres que le français.
- `make localize` génère `Sources/AIUsageCore/Resources/<code>.lproj/Localizable.strings` pour chaque langue. `scripts/localize.py --check` doit passer : il refuse toute traduction manquante et tout écart d'arguments de format (`%d`, `%@`).
- `Info.plist` : `CFBundleLocalizations` liste les vingt-sept codes.
- SwiftPM met en minuscules les dossiers régionaux (`pt-BR` → `pt-br`) ; `L()` gère déjà ce cas. Vérifier par le test existant que `pt-PT`, `zh-Hans` et `zh-Hant` se chargent.

### Déroulement de la traduction

Pour éviter d'éditer à la main un catalogue de plus d'un mégaoctet :

1. Nouveau script `scripts/import-translations.py <dossier>` : pour chaque fichier `<code>.json` du dossier (objet plat `{"clé source en français": "traduction"}`), il fusionne les traductions dans le catalogue avec l'état `translated`. Il échoue si un fichier contient une clé absente du catalogue, s'il lui manque une clé du catalogue, ou si une valeur est vide. Il conserve la mise en forme actuelle du catalogue (`json.dumps(..., ensure_ascii=False, indent=2)` et saut de ligne final identique à l'existant) et ne touche pas aux langues non fournies.
2. Un fichier par nouvelle langue dans `translations/` (dossier validé dans le dépôt, il sert de source lisible pour les relectures futures) : `translations/pt-PT.json`, `translations/pl.json`, etc. Chaque fichier contient toutes les clés du catalogue, « Système » comprise.
3. `python3 scripts/import-translations.py translations`, puis `make localize`.

La liste des clés à traduire est l'ensemble des clés de `strings` dans le catalogue, plus « Système ».

### Règles de traduction

- Textes d'interface courts : rester concis, la barre de menus et le panneau font 320 points de large.
- Conserver à l'identique les arguments de format (`%d`, `%@`), les noms de produits et de marques (Claude, Codex, Gemini, Grok, Copilot, Cursor, DeepSeek, Terminal, macOS), `CLI`, `API`, les noms de commandes, de fichiers et de domaines.
- Utiliser le vocabulaire d'Apple dans chaque langue pour les termes du système : Trousseau (Keychain), Réglages (Settings), barre des menus, ouverture de session. En cas de doute, garder « Keychain ».
- Garder la ponctuation typographique du texte source : points de suspension `…`, apostrophe `’`, espaces et symboles (`·`, `—`).
- Registre neutre et poli, celui de macOS dans la langue (vouvoiement ou forme impersonnelle selon l'usage d'Apple).
- Pour `ja`, `ko`, `zh-Hans`, `zh-Hant`, `th` : pas d'espace avant la ponctuation, ponctuation de la langue.

## README

- Ligne « Six languages: … » → « 27 languages », suivi de la liste des noms affichés.
- Section réglages : préciser que l'interface suit la langue de macOS par défaut et qu'elle peut être fixée dans **Settings → General**.

`README.md` contient des modifications non validées sans rapport : ne toucher qu'à ces deux passages.

## Tests (`Tests/AIUsageCoreTests/`, hors ligne)

- `AppLanguage.resolve` : tous les attendus listés plus haut ; une langue explicite est respectée quelle que soit la préférence du système ; `"system"`, `""` et une valeur inconnue suivent la préférence.
- `Settings()` a `language == "system"` ; un `settings.json` avec `"language": "fr"` se décode en `"fr"`.
- Le test existant `everySelectableLanguageHasPackagedTranslations` passe pour les vingt-sept langues.
- `AppLanguage.allCases` compte vingt-sept cas, aux codes et noms du tableau, dans l'ordre.

Commande : `make test`.

## Critères d'acceptation

- `make test` et `python3 scripts/localize.py --check` passent.
- Sur un Mac en français sans `settings.json`, l'interface est en français ; avec macOS dans une langue non prise en charge, elle est en anglais.
- Le sélecteur affiche « Système » puis les vingt-sept langues ; choisir 日本語 bascule immédiatement le panneau et les réglages en japonais.
- Un utilisateur existant garde la langue enregistrée dans son `settings.json`.
