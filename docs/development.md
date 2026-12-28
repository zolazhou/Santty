# Development

## Architecture

Santty is a native macOS AppKit terminal emulator written in Swift. It uses the
original precompiled Ghostty VT library for terminal semantics, SwiftTerm
external-frame rendering and platform components, and a virtualized AppKit
`NSScrollView` for history. Ghostty alone owns terminal semantics; there is no
second emulator or legacy backend fallback.

See the [cutover evidence and remaining acceptance gates](plans/terminal-native-cutover.md),
the [post-cutover feature and optimization roadmap](plans/terminal-native-roadmap.md),
and [terminal development and validation](terminal/README.md).

## Requirements

- macOS 14.0 or later
- Xcode 26 or later (Swift 6.2) with the macOS SDK installed
- [mise](https://mise.jdx.dev/) for the pinned Tuist version
- Tuist 4.156.0, installed through `mise`
- Stable Rust and Cargo with the native macOS target for Debug builds

The macOS project builds and signs the Rust `santtyd` helper during the app build.
Release also needs `rustup target add aarch64-apple-darwin x86_64-apple-darwin`.
Both apps use `Packages/SanttyAgentClient`. For standalone client tests, build
`cargo build --locked -p santtyd -p santty-relay` first, then run
`swift test --package-path Packages/SanttyAgentClient`. Set `SANTTYD_BIN` to
test a specific executable. The live Herdr and editor tests need `hc` and `nvim`.

## Generate the Xcode Workspace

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

`mise` prepares pinned SwiftTerm `28c6d1d` and original precompiled Ghostty VT
1.0.0 under ignored `Vendor/native-terminal`, verifies downloads, and applies the
eight renderer/PTY patches in `Patches/`. The C core is never rebuilt. Production
history remains **8 MiB** per terminal. Hidden panes keep parsing and draining
transport credit without painting; Local stop/drain is awaited before removal.
Run `mise run terminal:prepare` before direct `tuist generate` or after patch edits.
Regular generation includes the native production backend and formal
`SanttyTerminalTests`, which import the application module with isolated private
transports. See [terminal development and validation](terminal/README.md). Move an old
vendor directory aside before changing its pin. Full shell/terminfo, GUI, IME,
AX/VoiceOver, sleep/cross-screen and energy acceptance remain explicit gates.

## Build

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

## Test

Run the unit tests:

```sh
xcodebuild \
  -workspace Santty.xcworkspace \
  -scheme Santty \
  -configuration Debug \
  -destination 'platform=macOS' \
  test
```

## Signing Notes

The repo carries no private signing values. `Project.swift` reads two
environment variables at `tuist generate` time (note: Tuist only forwards
`TUIST_*` variables to manifests):

- `TUIST_SANTTY_DEVELOPMENT_TEAM` — Apple Development Team ID
- `TUIST_SANTTY_BUNDLE_IDENTIFIER` — base bundle ID (Debug appends `.dev`)

Without them you get a locally-signed (adhoc) build with the placeholder
bundle ID `dev.santty.local` — enough to build and run the app.

To use your own Apple Developer account, create `mise.local.toml`
(gitignored, loaded automatically by `mise`):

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
notarize via `asc` (see [Package a Local Release](releasing.md#package-a-local-release)).

## Cleanup

Clean generated Tuist artifacts:

```sh
mise run tuist:clean
```

Clean local packaging output:

```sh
rm -rf build
```

For packaging, notarization, and publishing Sparkle releases, see
[Releasing](releasing.md).
