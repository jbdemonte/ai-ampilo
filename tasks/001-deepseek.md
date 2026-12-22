# 001 — Support de DeepSeek (API à clé, solde prépayé)

## But

Ajouter DeepSeek comme fournisseur. Contrairement aux autres, DeepSeek n'a ni CLI ni quota d'abonnement : c'est une API à clé, avec un **solde prépayé**. Le widget affiche ce solde.

L'utilisateur choisit, par compte, d'où vient la clé :

1. **Clé saisie** dans les réglages : le widget la range dans le trousseau macOS, jamais dans ses fichiers.
2. **Élément existant du trousseau** : l'utilisateur donne le nom du service et du compte d'un mot de passe générique déjà présent. Le widget le lit sans le copier ni le modifier. Exemple réel : service `duo-deepseek`, compte `duo`.

## Hors périmètre

- Aucune notification pour DeepSeek (les seuils 80 % / 100 % n'ont pas de sens sur un solde).
- Pas de jauge ni de seuil « solde bas » configurable.
- Pas de suivi de consommation en jetons ni d'historique.
- Pas de changement à `aiusage-cli`.
- Pas d'ajout automatique du compte au premier lancement.

## API DeepSeek

`GET https://api.deepseek.com/user/balance`, en-têtes `Authorization: Bearer <clé>` et `Accept: application/json`. Réponse 200 :

```json
{"is_available": true,
 "balance_infos": [{"currency": "USD", "total_balance": "110.00",
                    "granted_balance": "10.00", "topped_up_balance": "100.00"}]}
```

Les montants sont des chaînes décimales. `balance_infos` peut contenir plusieurs devises (`USD`, `CNY`). Seul `total_balance` est utilisé.

Validation stricte : `is_available` booléen ; `balance_infos` tableau ; chaque `total_balance` conforme à `^-?[0-9]+(\.[0-9]+)?$` ; chaque `currency` conforme à `^[A-Z]{3}$`. Sinon `ErrorKind.malformed`. Un tableau vide n'est accepté que si `is_available` est faux.

Codes HTTP : 200 → lecture ; 401 → `keyInvalid` ; 403 → `accessDenied` ; 429 → `ProviderFailure(.rateLimited, retryAfter:)` (réutiliser `ClaudeProvider.retryAfter`) ; 5xx → `server` ; autre → `malformed`. Utiliser le `HTTPClient` existant (pas de cookies, pas de redirection, délai 20 s). Ne jamais journaliser ni exposer le corps de la réponse.

## Modèle (`Sources/AIUsageCore/Model/Models.swift`)

- `Provider` : nouveau cas `deepseek`, en dernier. `title` « DeepSeek », `symbol` un SF Symbol disponible sur macOS 14 (par exemple `water.waves`). `installURL` : `https://platform.deepseek.com/api_keys`.
- Nouvelle propriété `Provider.usesAPIKey` (vraie pour `deepseek` seulement). `experimental` et `supportsConfigDirectory` sont faux pour `deepseek`, `automaticallyAdded` aussi. Attention : `supportsConfigDirectory` vaut aujourd'hui `!experimental`, il faut le découpler. `minimumInterval` : 120.
- Nouvelle propriété `Provider.supportsMultipleAccounts` : vraie si `supportsConfigDirectory || usesAPIKey`. Le menu « + » (`SettingsView.swift`, condition `.disabled`) l'utilise à la place de `supportsConfigDirectory` : un deuxième compte DeepSeek est permis, un deuxième compte Cursor reste refusé.
- `Account` reçoit trois champs optionnels (les `accounts.json` existants doivent continuer à se décoder) :
  - `apiKeySource: APIKeySource?` avec `enum APIKeySource: String, Codable, Sendable { case stored, keychainItem }` ;
  - `apiKeychainService: String?`, `apiKeychainAccount: String?` (tous deux obligatoires et non vides si `keychainItem`).
- Nouveau type `Balance: Codable, Hashable, Sendable { currency: String; amount: Decimal }`.
- `AccountUsage` reçoit `balances: [Balance]?` et `balanceAvailable: Bool?` (optionnels, `nil` pour les autres fournisseurs, paramètres d'`init` avec valeur par défaut `nil`). `CachedAccountUsage` les conserve et les restaure ; un `cache.json` existant doit continuer à se décoder.
- `ErrorKind` : `keyMissing` (« Clé API introuvable dans le trousseau ») et `keyInvalid` (« Clé API refusée par le fournisseur »).
- `AppPaths.validate` : pour un fournisseur `usesAPIKey`, exiger `configDirMode == .cliDefault` et **ne pas** appliquer le contrôle de doublon de dossier : plusieurs comptes DeepSeek sont permis.

Aucune donnée dérivée de la clé (ni condensat) n'est écrite sur disque. `providerIdentity` reste vide pour DeepSeek.

## Trousseau (`Sources/AIUsageCore/Providers/APIKeyStore.swift`, nouveau)

Toutes les opérations passent par `/usr/bin/security`, comme le lecteur Claude existant : l'app est signée ad hoc, donc `Security.framework` redemanderait l'accès à chaque nouvelle version.

```swift
public protocol APIKeyStoring: Sendable {
    func read(account: Account) async throws -> String
    func save(_ key: String, for account: Account) async throws
    func delete(for account: Account) async throws
}
```

Implémentation `KeychainAPIKeyStore` :

- Élément du widget (`stored`) : service `com.jbd.AIUsage.deepseek`, compte = `account.id.uuidString`.
- `read` :
  - `stored` → `find-generic-password -s <service> -a <uuid> -w` ;
  - `keychainItem` → `find-generic-password -s <apiKeychainService> -a <apiKeychainAccount> -w` ; service ou compte vide ou absent → `keyMissing`. Le compte est obligatoire : sans lui, `security` prendrait le premier élément du service et le widget pourrait envoyer à DeepSeek un secret qui n'est pas le sien. Le service `com.jbd.AIUsage.deepseek` est réservé aux éléments du widget : le refuser ici (`keyMissing`) ;
  - `apiKeySource` nil → `keyMissing` ;
  - code de sortie 44 → `keyMissing` ; autre code non nul → `process` ;
  - retirer le saut de ligne final ; la clé doit être conforme à `^[A-Za-z0-9._-]{1,256}$`, sinon `keyMissing`. Une clé non conforme n'est jamais envoyée au réseau.
- `save` (source `stored` uniquement) : valider la clé avec la même expression **avant** de lancer tout processus (échec → `keyInvalid`) ; la borne de 256 caractères tient la commande loin du tampon de 4 096 octets de `security -i`, qui tronquerait sinon la clé en silence. Puis lancer `/usr/bin/security -i` et écrire sur son **entrée standard** `add-generic-password -U -s com.jbd.AIUsage.deepseek -a <uuid> -w <clé>\n`. La clé ne doit jamais figurer dans les arguments d'un processus. Comme `security -i` peut sortir avec 0 après un échec, relire ensuite et comparer ; différence → `ErrorKind.storage`. Les sorties brutes de `security` ne sont jamais reprises dans une erreur, un journal ou un fichier. `ProcessRunning.run` n'accepte pas d'entrée : utiliser `ProcessSession.collect(timeout:input:)` ou étendre le protocole, au choix, tant que c'est testable avec un faux.
- `delete` : `delete-generic-password -s com.jbd.AIUsage.deepseek -a <uuid>` ; code 44 ignoré, autre code non nul → `ErrorKind.storage`. Ne supprime **jamais** un élément désigné par `keychainItem`.
- Les valeurs de service et de compte saisies par l'utilisateur sont passées comme arguments distincts (pas de shell).

## Fournisseur (`Sources/AIUsageCore/Providers/DeepSeekProvider.swift`, nouveau)

`DeepSeekProvider: UsageProvider`, initialisé avec `keys: any APIKeyStoring` et `http: any HTTPClient`. `fetch` lit la clé, appelle l'API et renvoie `AccountUsage(accountId:, identity: .init(plan: "apiKey")…, windows: [], source: "deepseek-balance", balances:, balanceAvailable:)`. Le paramètre `binary` est ignoré.

Attention : `plan == "apiKey"` déclenche aujourd'hui dans `AccountSection` le texte « Compte API, pas de quota d’abonnement » (cas Codex). Ne pas l'afficher quand `balances` est non nil ; à défaut, laisser `identity` à nil.

## Moteur (`UsageEngine.swift`)

Pour un fournisseur `usesAPIKey`, ne pas chercher de binaire : appeler le fournisseur avec `binary: ""`. Le fournisseur DeepSeek est injectable par `UsageEngine.init` (paramètre avec valeur par défaut), pour les tests hors ligne. Le reste (porte de débit, délai de 45 s, journalisation) est inchangé. `renew` reste réservé à Claude.

## Magasin (`UsageStore.swift`)

- `detectBinaries` ignore les fournisseurs `usesAPIKey`.
- `login` ne fait rien pour un fournisseur `usesAPIKey`.
- `keyMissing` et `keyInvalid` suivent la branche par défaut : `.error(message, dernière valeur)`.
- `remove` : pour un compte `apiKeySource == .stored`, supprimer d'abord l'élément du trousseau. En cas d'échec, ne pas supprimer le compte et renseigner `storageError` (« Impossible de supprimer la clé du trousseau »), comme le fait déjà l'échec de désinstallation de la statusline : l'utilisateur peut réessayer. Un compte `keychainItem` est supprimé sans toucher au trousseau.
- Nouvelle méthode asynchrone qui lève une erreur, seule voie d'enregistrement d'un compte `usesAPIKey` depuis l'éditeur (création et modification), avec une clé saisie facultative. `add`/`update` avalent aujourd'hui les erreurs d'écriture de `accounts.json` : ici elles doivent remonter (écrire avec `paths.write`, comme `rename`). Ordre imposé :
  1. valider le compte et la clé éventuelle, sans effet de bord ;
  2. `stored` avec clé saisie : écrire la clé dans le trousseau ; une clé identique à celle enregistrée ne change rien et garde l'historique ;
  3. `stored` sans clé saisie : vérifier par une lecture qu'un élément du widget existe réellement, sinon échec « Saisissez une clé API » (vaut aussi pour le passage `keychainItem` → `stored`) ;
  4. écrire `accounts.json` ; si l'écriture échoue pour un **nouveau** compte, supprimer la clé créée à l'étape 2 ; l'état en mémoire n'est modifié qu'après réussite ;
  5. seulement après l'étape 4, si le compte passe de `stored` à `keychainItem`, supprimer l'élément du widget (échec → `storageError`, le changement reste acquis). L'élément désigné est lu à l'étape 1 : s'il est introuvable, rien n'est modifié ni supprimé.
- **Changement de clé ou de référence** (nouvelle clé saisie, changement de source, de service ou de compte du trousseau) : annuler la lecture en cours (`active[id]?.cancel()`), effacer `states[id]` et réécrire le cache avant de relancer. Le cache est indexé par UUID et le compte peut rester identique : sans cela, une réponse tardive ou un 401 laisserait à l'écran et sur disque le solde de l'ancienne clé. Renommer le compte n'efface rien.
- La méthode ne lance pas d'actualisation elle-même : l'éditeur en demande une seule (`refresh(.account, only:)`) après un enregistrement réussi, pour « Enregistrer » comme pour « Vérifier ». Si la porte de débit la refuse, `store.deferred[id]` porte l'échéance : l'éditeur affiche « possible dans N s » ; l'actualisation planifiée prendra le relais, pas de relance automatique.

## Interface

**Éditeur de compte** (`SettingsView.swift`), pour `usesAPIKey` :

- Masquer : sélecteur de dossier de configuration, « Se connecter… », « Copier la commande », mention expérimentale.
- Afficher un sélecteur « Clé API » à deux choix : « Saisir une clé » (`stored`, défaut d'un nouveau compte) et « Élément du trousseau existant » (`keychainItem`).
  - `stored` : un `SecureField`. La clé enregistrée n'est jamais réaffichée ; si un élément existe déjà, afficher « Clé enregistrée dans le trousseau » et laisser le champ vide (vide = conserver la clé existante). L'enregistrement passe par la méthode du magasin décrite plus haut ; tout échec affiche un message et laisse l'éditeur ouvert. Messages : « Saisissez une clé API » (aucune clé), « Clé API au format invalide » (validation), message de `ErrorKind.storage` sinon.
  - `keychainItem` : champs « Service » (indication `duo-deepseek`) et « Compte » (indication `duo`), tous deux obligatoires. Texte d'aide : le widget lit cet élément sans le modifier.
- Lien « Obtenir une clé… » vers `installURL`. « Vérifier » enregistre puis demande une seule actualisation, sans fermer l'éditeur.

**Liste des comptes** : sous le nom, à la place du chemin de configuration, afficher « Clé enregistrée dans le trousseau » ou « Trousseau : <service> ». Le menu « + » permet d'ajouter plusieurs comptes DeepSeek.

**Onglet Avancé** : la section « CLIs » ne liste pas les fournisseurs `usesAPIKey`.

**Formatage** : une seule fonction partagée (dans `AIUsageCore`) formate un `Balance` en devise avec `appLocale()` (ex. `110,00 $US`) ; le panneau et les deux barres de menus l'utilisent.

**Panneau** (`UsageViews.swift`, `AccountSection`) : quand `balances` est non nil, afficher une ligne par devise — libellé « Solde » à gauche, montant à droite. Si `balanceAvailable == false`, montants en rouge et texte « Solde insuffisant pour appeler l’API », affiché aussi quand `balances` est vide (cas valide, à distinguer de l'absence de données). Ne pas afficher « Aucune fenêtre de quota disponible ». Conserver la ligne « maj il y a … ». Pour un fournisseur `usesAPIKey`, remplacer « Reconnecter… » par rien (garder « Vérifier ») et ne jamais proposer « Installer… ».

**Barre de menus** : il existe deux implémentations, à traiter toutes les deux — `MenuBarLabel` (`UsageViews.swift`, élément unique) et `AppDelegate.syncStatusItems` (`AIUsageApp.swift`, un élément par compte). Pour un compte à solde :

- afficher le montant de la première devise à la place du pourcentage, en rouge si `balanceAvailable == false` ; « — » sans donnée ou si `balances` est vide (rouge dans ce second cas) ;
- le réglage `showPercent` commande aussi l'affichage du montant ;
- infobulle et valeur d'accessibilité annoncent « Solde » et le montant (ou « Solde insuffisant pour appeler l’API »), pas « Quota restant ».

## Localisation

Ajouter chaque nouvelle chaîne à `Sources/AIUsage/Resources/Localizable.xcstrings` (source `fr`, traductions `en`, `de`, `es`, `it`, `pt-BR`, état `translated`), puis régénérer avec `make localize`. `scripts/localize.py --check` doit passer.

## README

Mettre à jour : phrase d'introduction, tableau des fournisseurs (DeepSeek : solde prépayé de l'API, plusieurs comptes, clé API), tableau des sources de données, phrase « it is not an API billing tracker » (préciser l'exception du solde DeepSeek), section confidentialité (une clé saisie est rangée dans le trousseau de session ; un élément existant est lu sans être copié ; rien de la clé dans le cache, les journaux ou le diagnostic), prérequis (pas de CLI pour DeepSeek).

`README.md` contient déjà des modifications non validées sans rapport : ne toucher qu'aux passages ci-dessus.

## Tests (hors ligne, `Tests/AIUsageCoreTests/`)

Avec de faux `HTTPClient`, `APIKeyStoring` et exécuteur de processus :

- décodage : une devise, deux devises, `is_available` faux avec tableau vide, montants ou devises invalides → `malformed` ;
- codes 401, 403, 429 (avec `Retry-After`), 500 → erreurs attendues ; la requête porte bien `Authorization: Bearer <clé>` vers l'URL exacte ;
- `KeychainAPIKeyStore` : arguments exacts pour `stored` et `keychainItem` ; compte absent ou service réservé → `keyMissing` sans lancer de processus ; code 44 → `keyMissing` ; clé mal formée ou de plus de 256 caractères → refusée, à la lecture (sans requête réseau) comme à l'écriture (sans lancer `security`) ; `save` ne transmet la clé que par l'entrée standard, jamais dans les arguments ; `delete` ne cible jamais un élément externe ;
- moteur : un compte DeepSeek s'actualise sans binaire installé ;
- compatibilité : un ancien `accounts.json` et un ancien `cache.json` se décodent ; `balances` survit à un aller-retour par `CachedAccountUsage` ;
- `AppPaths.validate` accepte deux comptes DeepSeek et refuse toujours deux comptes Cursor ; `supportsMultipleAccounts` vaut vrai pour DeepSeek, faux pour Cursor ;
- moteur, avec un fournisseur DeepSeek injecté : une actualisation `.account` refusée par la porte de débit renvoie `.skipped` avec un délai.

La logique d'enregistrement du magasin (ordre trousseau / `accounts.json`, purge de l'ancien solde) vit dans la cible exécutable, qui n'a pas de tests : la placer autant que possible dans `AIUsageCore` pour la tester, sinon la vérifier à la main selon les critères ci-dessous.

Les tests ne touchent ni au réseau ni au vrai trousseau. Commande : `make test`.

## Critères d'acceptation

- `make test` passe.
- Un compte DeepSeek configuré sur l'élément `duo-deepseek` / `duo` affiche le solde dans le panneau et les deux modes de barre de menus, sans demande d'autorisation du trousseau (trousseau déverrouillé, élément créé par `/usr/bin/security`).
- Un compte à clé saisie fonctionne après redémarrage de l'app ; `accounts.json`, `settings.json`, `cache.json`, les journaux et le diagnostic ne contiennent ni la clé ni un dérivé.
- Remplacer la clé d'un compte par une clé refusée n'affiche plus l'ancien solde, y compris après redémarrage.
- Supprimer un compte à clé saisie retire son élément du trousseau ; supprimer un compte `keychainItem` laisse l'élément externe intact.
- Le comportement des six fournisseurs existants est inchangé.
