# Releases

## Package a Local Release

Run the full pipeline (archive → Developer ID export → notarize → zip → appcast):

```sh
mise run release:package
```

This requires a "Developer ID Application" certificate in the login keychain,
`TUIST_SANTTY_DEVELOPMENT_TEAM` set in `mise.local.toml` (see
[Signing Notes](development.md#signing-notes)), and configured `asc` credentials
(used for notarization via Apple's Notary API).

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

## Publish an Update (Sparkle)

Santty uses [Sparkle](https://github.com/sparkle-project/Sparkle) for automatic
updates. Sparkle is only compiled in when two environment variables are set at
`tuist generate` time (typically via `mise.local.toml`, see
[Signing Notes](development.md#signing-notes)):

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
macOS gets both Rust helpers inside `Santty.app`. Linux hosts use
`santty-linux-x86_64` or `santty-linux-aarch64` alongside the matching
`santtyd-linux-x86_64` or `santtyd-linux-aarch64` asset. Keep these names
unchanged so `santtyd update` can download the matching executable.
Use `santtyd update --tag v1.5.0` to select a specific Santty release.
The daemon reports its own binary and protocol versions.

### One-Time Key Setup

Build the project once so SwiftPM fetches the Sparkle artifacts. `mise.toml`
then sets `SPARKLE_BIN` to the Sparkle tools directory (available via
`mise activate`, `mise run`, and `mise x`).

Generate the EdDSA signing key (private key goes to the login keychain):

```sh
mise run sparkle:generate-keys
```

Put the printed public key into `TUIST_SANTTY_SPARKLE_PUBLIC_KEY` in
`mise.local.toml`, then regenerate the workspace.

### Release Steps

Desktop (macOS) and iOS versions are maintained independently in their own
xcconfig files so releasing one never modifies the other:

- Desktop (macOS): `Santty/Version.xcconfig` (`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`)
- iOS: `SanttyiOS/Version.xcconfig` (`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`)

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in
   `Santty/Version.xcconfig` (Sparkle compares `CURRENT_PROJECT_VERSION` /
   `CFBundleVersion`), then regenerate if needed:

   ```sh
   mise run tuist:generate
   ```

2. Install stable Rust with Cargo. On macOS, install both Rust targets with
   `rustup target add aarch64-apple-darwin x86_64-apple-darwin`.
   The Release build combines the two slices with `lipo` and signs the helper
   inside the app. `release:export` checks both architectures and the Developer ID
   signature before notarization.

   For Linux assets on macOS, install Zig, `cargo install cargo-zigbuild --locked`
   and `rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl`.
   `mise run santtyd:build-linux` builds both architectures. Native Linux builds
   need `musl-tools` and the host Rust musl target only.
   Run `mise run santtyd:deploy-linux` on Linux to install the resulting binary
   in `${SANTTY_HOME:-$HOME/.santty}/bin` and restart a running daemon.
   Pass `--no-restart` to keep it running or specify an SSH target to deploy remotely.

3. Commit and push the release changes. With a clean working tree and an
   authenticated [GitHub CLI](https://cli.github.com/), run the following command:

   ```sh
   mise run release:publish
   ```

   This builds both Linux helpers for both architectures in `build/santtyd-linux/`, runs
   `release:package`, and publishes all six assets with generated notes.
   The tag `v<MARKETING_VERSION>` targets the commit being built.

Older builds pick up the update on their next scheduled check, or immediately
via **Santty → Check for Updates…**.

## iOS TestFlight Releases

Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in
`SanttyiOS/Version.xcconfig`, then run:

```sh
mise run fastlane:beta
```
