# Leeway

Claudy with a chance of rate limits.

<p align="center">
  <img src="docs/images/menu.png" width="490" alt="Leeway menu in dark mode showing sample account usage, forecasts and target ticks">
</p>

Leeway forecasts where each Claude Code and Codex account will land at the
weekly reset, so you see a rate limit coming days before it hits. It lives in
the macOS menu bar and compares every forecast with the target range you
choose.

Your agents can ask it too. Before they spend, they check which account and
which model still have room, and they switch or wait when one is about to run
out.

## Forecast and target

The forecast carries two paces to the reset: this week's average and the last
24 hours. Leeway compares that range with your target, 75-100% by default:

- **Room to use**: the whole forecast is below the target.
- **On target**: the forecast and the target overlap.
- **Over target**: the whole forecast is above the target. Orange when you would
  run out up to 12 hours before the reset, red when earlier.

The forecast is an estimate, not a guarantee.

## Agents

Agents can ask Leeway before they spend:

```sh
leeway status --json
leeway headroom --account Work
```

`leeway version --json` reports the build and its contract versions, so an app
that bundles the helper can pick the newer compatible copy (see the
[API](docs/api.md#bundling-the-helper)).

`leeway serve` exposes the same data on `127.0.0.1` only. Optional hooks for
Claude Code and Codex can warn, switch to a reserve account or block when an
account is over target. Nothing is steered unless you install them:

```sh
leeway integrations install
```

Rules live in `~/.config/leeway/policy.toml`; start from
[policy.toml.example](integrations/policy.toml.example). Details in the
[integration guide](integrations/README.md) and the [API](docs/api.md).

## Install

Requires macOS 14 or later, and Claude Code or Codex already signed in.

```sh
brew install --cask yarincardillo/tap/leeway
```

If Homebrew refuses an untrusted tap, run `brew trust yarincardillo/tap` first.

Or download `Leeway-<version>.dmg` from
[Releases](https://github.com/YarinCardillo/leeway/releases/latest) and drag
Leeway to Applications. The app is signed and notarized, and updates itself
through Sparkle. Turn automatic updates off in Settings, Updates.

The cask also links the `leeway` command line tool. With the DMG, link it into
any folder on your PATH:

```sh
ln -s /Applications/Leeway.app/Contents/Helpers/leeway ~/.local/bin/leeway
```

## How it reads your quota

Leeway finds the default `~/.claude` and `~/.codex` folders, Grok Bot's data
folder once Grok Bot has cached a weekly usage reading (plans without one add no account), and managed Claude profiles. Add other folders, rename accounts, or hide them in Settings.

- Claude: a minimal request through the official `claude` CLI (Haiku, no
  tools, no saved session) returns the current rate limits. Each reading
  uses a very small amount of quota.
- Codex: Leeway asks the official `codex` CLI for the account's current rate
  limits, through its app server. The answer covers the account wherever its
  sessions run, even on another machine, and uses no quota. Until the CLI
  has answered once (for example when it is not installed), Leeway reads the
  rate limit records Codex writes locally instead, which miss sessions run
  elsewhere; after that it relies on the CLI alone.
- Grok Bot: Leeway reads the weekly usage Grok Bot already caches for its own
  usage view. No request is sent, and its secrets are never opened. Grok Bot and
  Cursor share one included weekly allowance, so the reading covers both. The
  reading is as fresh as Grok Bot's last check, and Grok Bot is shown only: the
  advisor never routes agent work to it.

Readings repeat every 15 minutes by default (5 to 30 in Settings), or on
Refresh Now. A failed reading keeps the last good one, marks it out of date
and says why.

## Privacy

Leeway never reads, copies or stores credentials, and has no telemetry. History
stays in `~/Library/Application Support/leeway/history.sqlite`. The only network
traffic is what the official Claude and Codex CLIs send and the update check.

## Uninstall

Run `leeway integrations uninstall` if you installed the hooks, then
`brew uninstall --cask leeway` or move Leeway to the Trash. History and
`~/.config/leeway` stay until you delete them.

## Build from source

Xcode 26 or later with Swift 6 (for the Icon Composer app icon). Integration tests need Python 3.10 or later.

```sh
xcodebuild -project App/Leeway.xcodeproj -scheme Leeway -configuration Debug \
  -derivedDataPath .build/xcode build
open .build/xcode/Build/Products/Debug/Leeway.app

swift test
swift test --package-path App
python3 -m pytest Tests/integrations
```

[Specification](docs/spec.md), [design](docs/design.md),
[core and CLI](docs/core.md), [release process](docs/release.md),
[changelog](CHANGELOG.md). MIT license.
