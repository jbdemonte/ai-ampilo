# AI Ampilo

**Your AI quotas in the macOS menu bar, just like a battery.**

AI Ampilo shows how much allowance you have left on your Claude Code and Codex subscriptions, with experimental support for Gemini CLI, Grok Build, Copilot CLI, and Cursor CLI, plus the prepaid API balance for DeepSeek. Click the menu bar to see every quota window and its next reset.

If a quota is 87% used, the widget shows **13% remaining**.

<p align="center">
  <img src="docs/assets/usage-panel-dark.png" alt="AI Ampilo open from the macOS menu bar on the Monterey desktop, showing sample Claude and Codex accounts in dark appearance." width="390">
</p>

<p align="center"><sub>Your quotas, right in the macOS menu bar.<br>Native windows on the desktop, with fictional accounts and email addresses.</sub></p>

<details>
  <summary>See the light appearance</summary>
  <p align="center">
    <img src="docs/assets/usage-panel.png" alt="AI Ampilo’s native quota panel in light appearance, open beneath the macOS menu bar on the same Monterey wallpaper." width="390">
  </p>
</details>

Built with Swift and SwiftUI for **macOS 14 or later**, with no third-party runtime dependencies. An independent project released under the [MIT license](LICENSE).

Current builds still use the filename `AIUsage.app` and appear as “AI Usage” in macOS. The commands and paths below match these builds.

## Features

- **Your quotas at a glance** in the menu bar, accounts separated by `|`: for Claude, one value per chosen quota window, by default the weekly windows, including those per model or service, for example `31% - 7%` for the weekly and weekly Fable windows; the lowest remaining percentage for other providers; the prepaid balance for DeepSeek.
- **Choose the Claude windows** shown in the menu bar in Settings › General: 5-hour session, weekly, weekly per model or service, extra credits. If none of them is available, the lowest value is shown.
- **Subscription credits** appear alongside the percentages in both menu bar modes and below the gauges in the panel. Claude and Grok show a prepaid amount, such as `31% - 7% - €12.50`. Codex shows a credit count, such as `99% - 250 cr`, or ∞ for unlimited credits. An unavailable balance is omitted. DeepSeek keeps its own balance display.
- **Right-click or Control-click** AI Ampilo in the menu bar to choose which values to show for each account. For example, uncheck **Credit balance** under Codex to keep its percentage and hide its credits in the bar. The panel and history still show the balance. Check it again to restore it. Your choices persist across restarts and both menu bar modes. To hide subscription balances everywhere and pause their history, turn off **Show subscription credit balances** in Settings › General.
- **Use colors in the menu bar** in Settings › General is on by default. Turn it off to display warnings in the standard text color. This keeps panel colors, history charts and notifications unchanged.
- **Reorder accounts** in Settings › Accounts by dragging a row or selecting it and using the up and down arrows. The list determines the left-to-right order in both menu bar modes.
- Every quota window in the panel: session, weekly, model-specific, or subscription allowance, depending on the provider.
- Usage history charts for one account or all of them at once, stacked or overlaid: remaining quota, pace, and cumulative consumption over 1 hour to 1 year.
- Multiple Claude and Codex accounts with custom names, such as “Claude - Work” and “Claude - Personal”.
- Configurable refresh interval, last-known values during network outages, and refresh after waking from sleep.
- Optional alerts at 20% remaining and when a quota is exhausted, disabled by default.
- Launch at login, light and dark appearances.
- 27 languages: English, Français, Español, Português, Português (Brasil), Deutsch, Italiano, Polski, Nederlands, Türkçe, Bahasa Indonesia, Čeština, Română, Magyar, Svenska, Dansk, Norsk bokmål, Suomi, 日本語, 한국어, 简体中文, 繁體中文, Русский, ไทย, Українська, Ελληνικά, and Tiếng Việt.

The widget tracks **subscription allowance**, which may be shared with other tools from the same provider. For DeepSeek, it displays the prepaid API balance. It does not track individual requests or token costs.

[Connect an AI server](docs/ai-servers.md) to discover models and chart observed input and output tokens. This experimental integration works with OpenAI-compatible discovery, Prometheus counters and an open JSON format.

## Usage history

Changes and periodic readings are recorded locally, so the **History…** button in the panel can chart how each quota was spent: what remains, the pace per time slice, or the cumulative consumption, from the last hour to the last year. With two or more enabled accounts, History opens on **All accounts** from the main panel; from an individual account’s menu bar item, it opens on that account. Quota measurements are kept for up to two years. Server histories also have a 128 MiB retention limit per account at maintenance time. Each series gets a summary with its hourly rate and an estimate of when it runs out.

**Credit balance** shows Claude and Grok funds in their original currency and Codex credits in units. Tracking starts with the first successful balance reading after the update. A dot marks that reading. A line connects readings up to 45 minutes apart. Each change is recorded, with a checkpoint every 15 minutes while readings stay the same. Missing and unlimited balances do not produce points. Pace and cumulative consumption count decreases in the balance. A top-up leaves past consumption intact.

Each account’s quota windows share a chart. Each credit unit has its own chart and scale. Select a series to hide or show it independently. With **All accounts**, you can stack these charts or overlay them on one scale. In the overlay, balances are rescaled for plotting. Hover values and summaries keep the original units.

Turning off **Show subscription credit balances** hides the credit curves and pauses recording of new subscription balances. Turning it back on restores access to earlier readings. DeepSeek history is independent of this setting.

<p align="center">
  <img src="docs/assets/history-all-dark.png" alt="AI Ampilo’s History window in dark appearance showing all accounts stacked: remaining quota curves over 24 hours for sample Claude and Codex accounts, with a summary card per series." width="760">
</p>

<details>
  <summary>See a single account in light appearance</summary>
  <p align="center">
    <img src="docs/assets/history.png" alt="AI Ampilo’s History window in light appearance showing the remaining session and weekly quotas of one sample Claude account over 24 hours." width="760">
  </p>
</details>

## Providers

| Provider    | Quota information                                                           | Accounts                                               | Status                     |
|-------------|-----------------------------------------------------------------------------|--------------------------------------------------------|----------------------------|
| Claude Code | Session, weekly and model-specific windows, optional spending gauge and prepaid balance | Multiple, using separate CLI configuration directories | Tested with a real session |
| Codex CLI   | Quota windows and credits returned by `app-server`                            | Multiple, using separate CLI configuration directories | Tested with a real session |
| Gemini CLI  | Shared daily allowance or model-specific quotas, depending on the version   | Default CLI session                                    | Experimental               |
| Grok Build  | Weekly or monthly allowance and available prepaid balance                   | Default CLI session                                    | Experimental               |
| Copilot CLI | Limited allowances exposed by `account.getQuota`                            | Default CLI session                                    | Experimental               |
| Cursor CLI  | Included allowances and available caps through the CLI session              | Default CLI session                                    | Experimental               |
| DeepSeek    | Prepaid API balance                                                         | Multiple, each with its own API key                    | API key required           |
| AI server | Model list and optional cumulative token counters | Multiple servers, with or without a Bearer key | Experimental |

The four experimental CLI adapters have offline tests, but their connections still need validation with real accounts. Provider formats may change. Missing, unlimited, or unrecognized quotas appear as unavailable; the widget does not invent a full gauge.

Install and sign in to only the CLIs you want to monitor. The widget does not install CLIs or provide subscriptions. DeepSeek needs no CLI, only an API key.

### Compatibility and validation limits

- Use a subscription login to read subscription quotas. A Codex session authenticated with an API key does not provide a subscription allowance. Claude credentials must include the `user:profile` scope; inference-only credentials are not sufficient.
- Provider endpoints and CLI output formats are not stable contracts for this widget. In particular, Cursor uses a web usage endpoint, and Gemini relies on terminal output. Changes upstream may require an adapter update.
- Claude renewal with a genuinely expired token, and the exact Keychain service name after signing in to a newly created dedicated account, still need real-world validation. If automatic Keychain matching fails, the Claude account editor provides a manual service selector.

## Installation

### From a disk image

The project can produce a **drag-and-drop `.dmg` installer** for a GitHub release. If you have that file:

1. Quit the previous version of the app if it is running.
2. Open the `.dmg` for your Mac’s architecture.
3. Drag **AIUsage.app** into **Applications**.
4. Open **AIUsage.app** from Applications. Its icon appears in the menu bar.

Builds are **ad hoc signed**, without Apple notarization. macOS may require explicit approval when opening a downloaded app. You do not need a paid Apple Developer account to compile and use your own build.

A published binary release is not required: you can build the project yourself using the instructions below.

### From source

Build requirements:

- A Mac with Xcode or Apple Command Line Tools providing **Swift 6+** and the macOS SDK.
- `make` and **Python 3**. Python is used for localization and tests, not by the installed app.
- For DeepSeek, an API key. For AI servers, the server URL and an optional Bearer key. For other providers, the official CLI installed and signed in.

Check your tools:

```sh
swift --version
python3 --version
make --version
```

Clone this repository, enter its root directory, and run:

```sh
make install
```

This builds a release bundle, signs it, installs it at `/Applications/AIUsage.app`, and launches it. Updates verify the new bundle before replacing the old one, preserving accounts, settings, and CLI sessions.

To install for your user only:

```sh
make install INSTALL_DIR="$HOME/Applications"
```

The script does not run `sudo`. If `/Applications` is not writable, use your user’s Applications directory.

To build and try the app without installing it:

```sh
make build
open build/AIUsage.app
```

Running `make` alone is equivalent to `make build`. The build targets the current machine’s architecture, which is included in the disk image filename. Builds have been validated on Apple Silicon; Intel builds still need validation.

## Getting started

1. On first launch, only detected Claude and Codex CLIs are added automatically, using their default sessions. Add DeepSeek explicitly and enter its API key, or choose an existing Keychain item: the editor suggests items whose service or account name contains “deepseek”, and you can also type the service and account yourself.
2. Open **Settings → Accounts → +** to add a provider or account.
3. For Claude and Codex, choose the default session, a directory dedicated to the widget, or an existing CLI configuration directory.
4. For CLI providers, **Sign in…** opens Terminal with the official CLI. Complete sign-in, then click **Verify**.
5. For Cursor, explicitly enable **Allow Cursor quotas through the web session** in the account settings. This option uses the CLI token to read quotas from `cursor.com` and is disabled by default.
6. Use **Edit… → Account name** to rename an account. The name is independent of its subscription plan.

The interface follows the language of macOS and can be set in **Settings → General**; if macOS uses a language the widget does not have, it falls back to English. Refresh interval and notifications are also under **General**. Executable paths can be set under **Advanced** if automatic detection fails. For Cursor, the widget looks for `cursor-agent` and `agent` in common installation locations.

Account and model names stay unchanged when you switch languages. Widget labels and dates immediately follow the selected language.

<p align="center">
  <img src="docs/assets/accounts.png" alt="A native macOS account settings window on the desktop, showing Claude - Studio and Codex - Personal with fictional email addresses." width="650">
  <br><sub>Enable accounts, choose their order, and customize their names in settings.</sub>
</p>

## How it works

AI Ampilo reuses your official CLI sessions, a DeepSeek API key or a server you configure. It has no central server and does not require an additional account.

| Provider | Data source                                                                                                     |
|----------|-----------------------------------------------------------------------------------------------------------------|
| Claude   | Reads the specific Keychain entry, requests usage and may check prepaid credits for that account. Token renewal is delegated to Claude Code. |
| Codex    | Runs `codex app-server` and sends JSON-RPC requests over standard input/output.                                 |
| Gemini   | Runs the built-in `/stats` and `/stats model` commands in a pseudo-terminal, without a generation prompt.       |
| Grok     | Runs `grok agent stdio` to read identity, included allowance and prepaid balance.                               |
| Copilot  | Runs the CLI in headless mode to read identity and quotas through RPC.                                          |
| Cursor   | Reads the CLI’s `auth.json`, then requests `cursor.com/api/usage-summary`.                                      |
| DeepSeek | Reads an API key from the Keychain (entered in settings or an existing item), then requests `api.deepseek.com/user/balance`. |
| AI server | Reads the configured model list, Prometheus endpoint or JSON endpoint over HTTP on loopback or HTTPS. |

The default refresh interval is **5 minutes**. Every trigger respects a minimum interval per account: 60 seconds for Codex and 120 seconds for other providers. Rate limits pause further attempts. For Claude, only the explicit 403 response restricting credentials to Claude Code triggers a six-hour pause. Other 403 responses on the main usage request use temporary backoff that a manual refresh can bypass while respecting the minimum interval. Waking the Mac or coming back online clears the backoff left by timeouts and network errors.

The Claude **Extra credits** gauge tracks the monthly spending limit. The prepaid balance is independent of that gauge and includes any promotional credits counted by Anthropic. By default, when usage indicates credits but omits their balance, AI Ampilo can make one additional read of the account’s prepaid credits at `api.anthropic.com`. This interface may change. Turning off subscription credit balances disables the additional request. A failed balance check leaves the quota readings intact. An ordinary 401 or 403 on that check pauses just the balance check for an hour. This setting never changes billing or enables spending.

During Claude token renewal, the last gauges remain visible with a renewal-in-progress message. Reconnection is requested only after renewal fails. Successful renewal allows one immediate retry, whether triggered by expiration or a 401 response.

During network failures, the last values remain visible with a stale-data status. After a reported reset time passes, the gauge retains the last value returned by the provider and shows **“Reset unconfirmed”**. It does not automatically return to 100%. In both menu bar modes, **≈** marks this uncertainty, for example `≈5%`; when Claude windows are shown one by one, it marks only the window concerned, for example `31% - ≈7%`. Reset times parsed from Gemini’s terminal output are approximate.

Quota windows come from provider responses. Claude’s legacy quota blocks are also discovered without a fixed list of models; provider-supplied display names are preserved.

### Local data

Widget data is stored in:

```text
~/Library/Application Support/AIUsage/
├── accounts.json       # Accounts and custom names
├── settings.json       # Preferences
├── cache.json          # Last quotas, balances and hashed identities
├── history/            # Usage history, up to two years per account
└── accounts/           # Dedicated CLI configurations, when used
```

The cache contains no authentication tokens, provider email addresses, or raw provider identifiers. Histories contain percentages, reset dates, DeepSeek balances, numeric subscription credit balances when enabled, and hashed identities. The cache keeps the latest reading. Credit balances do not trigger quota alerts. Server addresses live in account settings. Server history and cache can include model names and counters. Server Bearer keys live in the login Keychain. Nothing is deleted when the user of an account changes: the previous history moves to `history/archive/`. Clear everything from **Settings → Advanced**. Secrets remain in the CLIs’ own storage; credentials read to request quotas are not copied into the cache. A DeepSeek key entered in settings is stored in your macOS login Keychain, and an existing Keychain item is read without being copied. To suggest existing items, the widget lists Keychain item names only; it reads no secret other than the item you select. No key material appears in `accounts.json`, the cache, logs, or diagnostics. Logs and diagnostics exclude secrets and raw CLI output.

The widget does not implement OAuth itself or send generation prompts. Its operation depends on each provider’s interfaces and rules.

### Optional Claude statusline

When there is no existing command to chain, the statusline displays a compact summary of remaining quotas.

**Settings → Advanced → Claude statusline** also lets the widget read quotas supplied locally by Claude Code. An existing statusline command is preserved and chained. Disabling the option restores the previous configuration unless you have changed it in the meantime.

## Development commands

| Command               | Result                                                      |
|-----------------------|-------------------------------------------------------------|
| `make` / `make build` | Signed release bundle at `build/AIUsage.app`                |
| `make run`            | Build and launch the local bundle                           |
| `make install`        | Build, install in Applications, and launch                  |
| `make dmg`            | Create a disk image in `build/`                             |
| `make test`           | Check localization and run offline tests                    |
| `make demo`           | Launch with fictional data and no provider requests         |
| `make screenshots`    | Render demo screenshots into `build/demo-data/screenshots/` |
| `make screenshots-context` | Capture native demo windows on your current macOS wallpaper |
| `make localize`       | Regenerate resources from the String Catalog                |
| `make clean`          | Remove builds and compiler caches                           |
| `make help`           | List available commands                                     |

Contextual screenshots use sample accounts and your current wallpaper, with other desktop windows covered during capture. macOS screen recording permission is required.

To create a distributable installer:

```sh
make dmg
# Example on Apple Silicon: build/AIUsage-1.0.0-arm64.dmg
```

The image contains the app, an Applications shortcut, and installation instructions. Packaging verifies the bundle signature and disk image integrity. It does not publish anything to GitHub.

For GitHub, create a release with a version tag such as `v1.0.0` and attach the `.dmg` file. The version comes from `CFBundleShortVersionString` in `Sources/AIUsage/Resources/Info.plist`. Builds target your Mac's architecture: an `arm64` image is for Apple Silicon, not Intel.

Release builds use a temporary build directory, remove debug symbols, and reject embedded local home paths and known account/cache files. Packaging excludes extended attributes and does not preserve source file ownership. Your account settings, CLI credentials, quota cache, and demo screenshots are not bundled. Author attribution and the bundle identifier remain public. Upload the `.dmg` itself, rather than the whole `build/` directory.

You can also use the scripts directly:

```sh
# Install an existing bundle without launching it
scripts/install.sh --no-build --no-launch --dest-dir "$HOME/Applications"

# Package an existing bundle
scripts/dmg.sh --no-build
```

Regular tests do not access the network or Keychain. The following optional integration tests read the real Claude/Codex sessions available on your machine:

```sh
AIUSAGE_INTEGRATION=1 scripts/check.sh --filter Integration
```

The `swift run aiusage-cli` helper prints Claude/Codex quotas in the terminal and performs real reads for those two detected providers.

### Project structure

```text
Sources/AIUsage/          # SwiftUI app, menu bar, and settings
Sources/AIUsageCore/      # Providers, quotas, cache, scheduling, and localization
Sources/PTYBridge/       # C bridge for macOS pseudo-terminals
Sources/AIUsageCLI/       # Terminal and statusline helper
Tests/AIUsageCoreTests/   # Tests, fixtures, and simulated transports
scripts/                 # Build, installation, packaging, and localization
```

Provider adapters implement `UsageProvider` and return `AccountUsage` snapshots containing `UsageWindow` entries. The core stores provider-reported percentages as **used**; the interface converts them to **remaining**. Preserve provider-supplied windows and names, avoid fixed model lists, and keep unavailable data distinct from zero usage. Refresh scheduling and backoff are shared across triggers rather than implemented in views.

Use fixtures and simulated transports for adapter tests; keep real credentials and provider requests out of the regular test suite.

Translations are maintained in `Sources/AIUsage/Resources/Localizable.xcstrings`; run `make localize` after editing, then `make test`.

## Uninstalling

If you enabled the Claude statusline integration, disable it in settings first. Quit the app, then remove `AIUsage.app` from Applications.

Local data and CLI sessions are preserved. The data directory may contain dedicated account configurations; keep it if you want to reuse them.

## Contributing

Fixes, translations, and feedback on experimental providers are welcome. For quota issues, include your macOS, widget, and CLI versions, plus reproduction steps. Do not include tokens, cookies, or authentication output in issues.

## License

[MIT](LICENSE) — Copyright © 2026 JBD.
