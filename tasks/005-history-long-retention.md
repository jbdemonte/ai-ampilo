# 005 — Historique : garder les mesures longtemps

## But

L'historique (specs `tasks/003-history.md` et `tasks/004-history-all-accounts.md`, livrées) efface trop : tout relevé de plus de 30 jours, et tout l'historique d'un compte dès que son propriétaire change ou que son fichier propriétaire est illisible. Un relevé pèse 40 à 150 octets : deux ans tiennent en quelques dizaines de mégaoctets.

1. Garder **deux ans** de relevés.
2. Ne plus rien effacer quand le propriétaire change : **archiver** l'ancien historique.
3. Proposer les plages **90 j** et **1 an**.
4. Rester rapide avec des fichiers vingt-quatre fois plus gros : ne jamais décoder un fichier entier sur le fil principal, ne lire que la plage affichée.

Les seules suppressions restantes : le bouton **Effacer l’historique** des réglages (tout, archives comprises), la suppression d'un compte, et l'expiration à deux ans.

## Stockage (`Sources/AIUsageCore/Storage/History.swift`)

Le format des lignes et des fichiers ne change pas. Un fichier de relevés est en ordre chronologique (un relevé plus ancien que le dernier n'est jamais écrit).

### Rétention

- Valeur par défaut de `retention` : `730 * 86400`.
- `record` ne réécrit plus jamais le fichier. À la première utilisation d'un compte (`loadIfNeeded`), il ne lit que la **fin** du fichier pour retrouver le dernier relevé : lire les 64 derniers kilo-octets (ou tout le fichier s'il est plus petit), prendre la dernière ligne qui se décode ; `nil` si aucune. Le fichier entier n'est jamais décodé sur ce chemin.
- L'expiration n'est appliquée que par `maintain` (quotidien, hors du fil principal, inchangé dans son déclenchement). Pour chaque fichier de relevés : chercher la position du premier relevé à garder (`t >= now - retention`) avec la recherche décrite ci-dessous ; si elle n'est pas au début, réécrire atomiquement le fichier avec les octets à partir de cette position (droits `0600`). Une ligne illisible n'est plus retirée : elle est ignorée à la lecture.
- La réparation d'une dernière ligne tronquée lors d'un `append` ne change pas.

### Lecture d'une plage

`samples(for:since:)` garde sa signature et son résultat (relevés décodables avec `t >= since`, triés), mais ne décode que la partie utile :

- lire le fichier (sous le verrou, comme aujourd'hui, avec `Data(contentsOf:options: .mappedIfSafe)`), puis hors verrou chercher par dichotomie sur les positions d'octets le début de la première ligne dont `t >= since`. À chaque étape : avancer jusqu'au début de la ligne suivante, décoder cette ligne ; une ligne illisible est sautée en avançant à la suivante. Fonction interne partagée avec `maintain` : `static func offset(ofFirstSampleSince date: Date, in data: Data) -> Int` (`data.count` si aucun relevé ne convient).
- décoder les lignes à partir de cette position, en ignorant les illisibles et, par sécurité, celles dont `t < since`.
- `since == .distantPast` : pas de recherche, tout est décodé.

### Archivage au lieu de la purge

Nouveau dossier `history/archive/` (droits `0700`). Archiver un compte = déplacer `history/<UUID>.jsonl` et `history/<UUID>.owner.json` (ceux qui existent) vers `history/archive/<UUID>-<secondes Unix de l'archivage>.jsonl` et `.owner.json` ; si le nom existe déjà, augmenter le nombre jusqu'à trouver un nom libre. Si le fichier de relevés n'existe pas ou est vide, ne rien archiver : supprimer simplement le fichier propriétaire. L'état en mémoire du compte est remis à zéro.

- `reconcileOwner` : dans les deux cas où il supprimait les fichiers (propriétaire différent, fichier propriétaire au contenu indécodable), il **archive**. Il renvoie toujours `true` (l'historique affiché a changé). Un fichier propriétaire qui ne peut pas être ouvert continue de lever une erreur sans rien toucher (comportement actuel, à conserver).
- Nouvelle méthode publique `archive(_ account: UUID) throws`, sous le verrou.
- `remove(_:)` (suppression d'un compte) supprime aussi les archives du compte. `removeAll()` supprime tout le contenu de `history/`, donc aussi `archive/`.
- `stage`, `restoreStaged`, `discardStaged` : inchangés.
- `maintain` : dans `history/archive/`, supprimer les fichiers dont le compte n'est pas dans `accounts` (même règle « rien de récent depuis une heure » que pour les orphelins), et ceux dont la date de modification a plus de `retention`. Le dossier `archive` lui-même n'est pas un fichier de compte : l'ignorer dans le parcours de `history/`.

Les archives ne sont pas affichées dans l'application.

## Branchement (`Sources/AIUsage/Store/UsageStore.swift`)

- `applyIdentity`, cas `.different` : `history.archive(id)` au lieu de `history.remove(id)`.
- `history(for:)` devient `history(for account: UUID, since: Date) async -> [HistorySample]` ; en démonstration, filtrer l'historique synthétique sur `since`.
- Mettre à jour les commentaires qui parlent de 30 jours ou d'un mois.

## Calculs (`Sources/AIUsageCore/Model/HistoryMath.swift`)

`HistoryRange` gagne `d90 = 2160` et `d365 = 8760` (heures), après `d30` :

| Plage | 90 j | 1 an |
|---|---|---|
| Tranche (`bucket`) | 3 j | 5 j |
| Nombre de tranches | 30 | 73 |

## Interface (`Sources/AIUsage/Views/HistoryView.swift`, `Sources/AIUsage/AIUsageApp.swift`)

- Libellés des plages : `String(format: L("%d j"), 90)` et `L("1 an")`.
- Axe du temps : heure:minute jusqu'à 24 h ; jour et heure jusqu'à 7 j ; jour et mois abrégé (sans heure) au-delà.
- **Chargement limité à la plage** : la vue demande `store.history(for:since:)` avec `since = now − durée de la plage − 35 jours` (la marge sert de référence aux calculs de consommation en début de plage). La clé de chargement contient donc la plage : changer de plage relit. Pendant cette relecture, l'affichage précédent reste en place ; le calcul n'est lancé qu'avec des relevés chargés pour la plage affichée (mémoriser la plage pour laquelle les relevés ont été chargés et ne calculer que si elle est égale à la plage courante).
- Tant qu'un chargement ou un calcul est en cours depuis plus de 300 ms, un petit `ProgressView()` (`controlSize(.small)`) apparaît à droite de la ligne des visualisations.
- Captures de démonstration : adapter les appels à `history(for:since:)` (`since: .distantPast`).

## Textes

Une nouvelle chaîne : `1 an` — en `1 y`, it `1 a`, es `1 a`, de `1 J`, pt-BR `1 a`. À coder : l'ajouter aux vingt et un fichiers `translations/<code>.json` (forme courte, cohérente avec la traduction existante de `%d j` dans chaque fichier). Le catalogue `Localizable.xcstrings`, les `.strings` générés et le `README.md` sont mis à jour ensuite par la personne qui relit : ne pas les ouvrir.

## Tests (`Tests/AIUsageCoreTests/HistoryTests.swift`)

Adapter les tests existants aux nouvelles règles (30 jours → deux ans ; expiration par `maintain` seulement ; archivage au lieu de purge), et ajouter :

- `samples(since:)` donne le même résultat que le filtrage d'une lecture complète, pour un `since` avant le premier relevé, entre deux relevés, égal à un relevé, après le dernier, avec une ligne illisible au milieu et avec un fichier d'une seule ligne ;
- le premier `record` après recréation du store retrouve le dernier relevé (déduplication) sans réécrire un fichier qui contient des lignes expirées ou illisibles ; avec une dernière ligne tronquée, le dernier relevé valide sert de référence ;
- `maintain` retire les relevés de plus de deux ans et garde les autres octet pour octet ;
- propriétaire A puis B : le relevé de A est dans `history/archive/` avec son fichier propriétaire, l'historique courant ne contient que B ; deux archivages dans la même seconde ne s'écrasent pas ; propriétaire au contenu indécodable : archivé aussi ;
- `remove` supprime les archives du compte et pas celles d'un autre ; `removeAll` supprime tout ; `maintain` supprime les archives d'un compte absent et celles de plus de deux ans, et garde les autres ;
- `pace` : 30 tranches pour 90 j, 73 pour 1 an, contiguës de `start` à `now`.

Commande : `make test`.

## Critères d'acceptation

- `make test` passe ; `make build` sans avertissement nouveau.
- Avec un fichier de deux ans (≈ 200 000 lignes), `record` et l'ouverture de la fenêtre sur 24 h restent instantanés ; la plage 1 an s'affiche en quelques secondes avec l'indicateur de chargement.
- Changer le propriétaire d'un compte ne supprime plus aucun relevé du disque.
