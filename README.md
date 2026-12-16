# Santty

Santty is a macOS terminal emulator written in Swift. It is a native AppKit
frontend using the original precompiled Ghostty VT library, SwiftTerm external-frame
rendering/platform components and a virtualized AppKit NSScrollView. Ghostty alone
owns terminal semantics; there is no second emulator or old-backend fallback.
See the [cutover evidence and remaining acceptance gates](docs/plans/terminal-native-cutover.md)
and the [post-cutover feature and optimization roadmap](docs/plans/terminal-native-roadmap.md).

## Features

- **Native macOS terminal** — A Swift and AppKit interface powered by the Ghostty terminal core, for macOS 14.0 and later.
- **[Rendering engine](docs/terminal-rendering.md)** — Choose Core Graphics (default) or Metal in Settings without restarting terminal sessions.
- **[Workspaces](docs/workspaces.md)** — Organize terminals into independent workspaces with tabs, split panes and saved layouts.
- **[Herdr workspaces](docs/herdr.md)** — Keep local and remote terminal sessions running between app launches with herdr-core.
- **[Window sidebar](docs/window-sidebar.md)** — Keep terminals, browsers, workspaces and agents beside your main workspace.
- **[Agents](docs/agents.md)** — Track agent status, read completion messages and jump to their terminals across local and remote machines.
- **[Command palette](docs/command-palette.md)** — Search commands, workspaces, tabs, panes and agents from one place.
- **[Scroll Mode (experimental)](docs/scroll-mode.md)** — Use Vim-style keys to navigate, select and copy live terminal output and Native Agent conversations.
- **[Pane names](docs/pane-names.md)** — Name terminal and browser panes, then hold Command to reveal their labels.
- **[Automatic input sources](docs/input-sources.md)** — Switch input sources by foreground program and use English input in the command palette.
- **[CLI](docs/cli.md) and [agent skill](docs/agent-skill.md)** — Read and search terminal output without changing focus; optionally manage panes, layouts and terminal input with separate permissions.
- **[Automatic updates](#publish-an-update-sparkle)** — Receive signed updates through Sparkle in configured builds.

## Development

### Requirements

- macOS 14.0 or later
- Xcode 26 or later (Swift 6.2) with the macOS SDK installed
- [mise](https://mise.jdx.dev/) for the pinned Tuist version
- Tuist 4.156.0, installed through `mise`

### Generate the Xcode Workspace

Install Tuist dependencies and generate the workspace:

```sh
mise run tuist:install
mise run tuist:generate
```

For a full regenerate:

```sh
mise run tuist:regen
```

Generated Xcode files are intentionally not committed.

Mise prepares pinned SwiftTerm `28c6d1d` and original precompiled Ghostty VT
1.0.0 under ignored `Vendor/native-terminal`, verifies downloads and applies the
eight renderer/PTY patches in `Patches/`. The C core is never rebuilt. Production
history remains **8 MiB** per terminal. Hidden panes keep parsing and draining
transport credit without painting; Local stop/drain is awaited before removal.
Run `mise run terminal:prepare` before direct `tuist generate` or after patch edits.
Regular generation includes the native production backend and formal
`SanttyTerminalTests`, which import the application module with isolated private
transports. See [terminal development and validation](docs/terminal/README.md). Move an old
vendor directory aside before changing its pin. Full shell/terminfo, GUI, IME,
AX/VoiceOver, sleep/cross-screen and energy acceptance remain explicit gates.

### Build

Open `Santty.xcworkspace` in Xcode and build the `Santty` scheme, or build from
the command line:

```sh
xcodebuild \
  -workspace Santty.xcworkspace \
  -scheme Santty \
  -configuration Debug \
  -destination 'platform=macOS' \
  build
```

For Release:

```sh
xcodebuild \
  -workspace Santty.xcworkspace \
  -scheme Santty \
  -configuration Release \
  -destination 'platform=macOS' \
  build
```

The app bundle is written under Xcode DerivedData, for example:

```text
~/Library/Developer/Xcode/DerivedData/.../Build/Products/Debug/Santty.app
~/Library/Developer/Xcode/DerivedData/.../Build/Products/Release/Santty.app
```

### Test

Run the unit tests:

```sh
xcodebuild \
  -workspace Santty.xcworkspace \
  -scheme Santty \
  -configuration Debug \
  -destination 'platform=macOS' \
  test
```

### Signing Notes

The repo carries no private signing values. `Project.swift` reads two
environment variables at `tuist generate` time (note: Tuist only forwards
`TUIST_*` variables to manifests):

- `TUIST_SANTTY_DEVELOPMENT_TEAM` — Apple Development Team ID
- `TUIST_SANTTY_BUNDLE_IDENTIFIER` — base bundle ID (Debug appends `.dev`)

Without them you get a locally-signed (adhoc) build with the placeholder
bundle ID `dev.santty.local` — enough to build and run the app.

To use your own Apple Developer account, create `mise.local.toml`
(gitignored, loaded automatically by mise):

```toml
[env]
TUIST_SANTTY_DEVELOPMENT_TEAM = "YOUR_TEAM_ID"
TUIST_SANTTY_BUNDLE_IDENTIFIER = "com.yourdomain.santty"
```

Then regenerate the workspace:

```sh
mise run tuist:generate
```

The maintainer's Release builds additionally enable Hardened Runtime and use
automatic signing with the "Apple Development" identity; the `release:*`
mise tasks export with the "Developer ID Application" certificate and
notarize via `asc` (see [Package a Local Release](#package-a-local-release)).

### Cleanup

Clean generated Tuist artifacts:

```sh
mise run tuist:clean
```

Clean local packaging output:

```sh
rm -rf build
```

## Releases

### Package a Local Release

Run the full pipeline (archive → Developer ID export → notarize → zip → appcast):

```sh
mise run release:package
```

This requires a "Developer ID Application" certificate in the login keychain,
`TUIST_SANTTY_DEVELOPMENT_TEAM` set in `mise.local.toml` (see [Signing Notes](#signing-notes)), and configured `asc` credentials (used for notarization via Apple's
Notary API).

Or run the steps individually:

```sh
# Build an archive
mise run release:archive

# Export the app from the archive, signed with Developer ID
mise run release:export

# Notarize the app with Apple and staple the ticket
mise run release:notarize

# Create a distributable zip from the notarized app
mise run release:zip

# Generate the Sparkle appcast
mise run sparkle:generate-appcast
```

To build, export, and install locally (without notarization or packaging), quit
Santty first, then run:

```sh
mise run release:install
```

This replaces `/Applications/Santty.app` with the Developer ID–signed Release
build and does not launch it. It requires write access to `/Applications`.

The packaged artifacts will be:

```text
build/export/Santty.app
build/Santty.zip
build/appcast.xml
```

### Publish an Update (Sparkle)

Santty uses [Sparkle](https://github.com/sparkle-project/Sparkle) for automatic
updates. Sparkle is only compiled in when two environment variables are set at
`tuist generate` time (typically via `mise.local.toml`, see [Signing Notes](#signing-notes)):

- `TUIST_SANTTY_SPARKLE_FEED_URL` — the appcast URL the app polls
- `TUIST_SANTTY_SPARKLE_PUBLIC_KEY` — the EdDSA public key (`SUPublicEDKey`)

Without them the built app ships without any Sparkle keys: the updater never
starts and the update UI (menu item, settings pane section) is hidden. Forks
that want updates must point these at their own appcast and key pair.

The official builds read their appcast from:

```text
https://github.com/zolazhou/Santty/releases/latest/download/appcast.xml
```

Each GitHub release includes `Santty.zip` and `appcast.xml` for Sparkle.
macOS gets `santtyd` inside Santty.app. Linux hosts use the standalone
`santtyd-linux-x86_64` and `santtyd-linux-aarch64` assets. Keep these names
unchanged so `santtyd update` can download the matching executable.
Use `santtyd update --tag v1.5.0` to select a specific Santty release.
The daemon reports its own binary and protocol versions.

#### One-Time Key Setup

Build the project once so SwiftPM fetches the Sparkle artifacts. `mise.toml`
then sets `SPARKLE_BIN` to the Sparkle tools directory (available via
`mise activate`, `mise run`, and `mise x`).

Generate the EdDSA signing key (private key goes to the login keychain):

```sh
mise run sparkle:generate-keys
```

Put the printed public key into `TUIST_SANTTY_SPARKLE_PUBLIC_KEY` in
`mise.local.toml`, then regenerate the workspace.

#### Release Steps

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Project.swift`
   (Sparkle compares `CFBundleVersion`), then regenerate:

   ```sh
   mise run tuist:generate
   ```

2. Install the matching open-source Swift toolchain and Static Linux SDK
   as described in [the Linux build script](Scripts/build-santtyd-linux.sh).
   To check both architectures locally, run `mise run santtyd:build-linux`.
   The macOS-only `release:package` task does not need this SDK.

3. Commit and push the release changes. With a clean working tree and an
   authenticated [GitHub CLI](https://cli.github.com/), run the following command.

   ```sh
   mise run release:publish
   ```

   This builds both Linux binaries in `build/santtyd-linux/`, runs
   `release:package`, and publishes all four assets with generated notes.
   The tag `v<CFBundleShortVersionString>` targets the commit being built.

Older builds pick up the update on their next scheduled check, or immediately
via Santty menu → Check for Updates....
