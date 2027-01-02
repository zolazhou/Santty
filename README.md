<h1 align="center">Santty</h1>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT License" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14+" />
  <a href="https://github.com/zolazhou/Santty/releases/latest"><img src="https://img.shields.io/github/v/release/zolazhou/Santty" alt="Latest Release" /></a>
</p>

<p align="center">
  <img src="docs/assets/santty-screenshot.png" alt="Santty showing tiled terminals, a coding agent pane, and the workspace sidebar" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/zolazhou/Santty/releases/latest">Download</a>
  ·
  <a href="#features">Features</a>
  ·
  <a href="#documentation">Docs</a>
  ·
  <a href="docs/development.md">Build from Source</a>
</p>

Santty is a native macOS terminal built for organizing workspaces, tiled panes, and coding agents side by side — powered by the [Ghostty](https://ghostty.org) terminal core.

- **Native macOS** — Written in Swift and AppKit for macOS 14+, with switchable Core Graphics or Metal rendering.
- **Terminals & agents together** — Run shells, built-in agent chat panes (Claude Code, Codex, Antigravity, OpenCode, pi), and browsers in the same tiled layout.
- **Persistent local & remote sessions** — Keep terminals running across app restarts or on remote machines with [Herdr](docs/herdr.md).
- **Open source & local-first** — MIT licensed, with signed automatic updates via Sparkle.

## Install

1. Download the latest `Santty.zip` from [GitHub Releases](https://github.com/zolazhou/Santty/releases/latest).
2. Unzip it and drag **Santty.app** into `/Applications`.

Requires **macOS 14.0** or later. Official builds support automatic updates via **Santty → Check for Updates…**.

To build from source, see the [Development Guide](docs/development.md).

## Features

- **[Workspaces & Split Panes](docs/workspaces.md)** — Organize projects into independent workspaces with tabs, tiled splits, floating panes, and saved layouts.
- **[Persistent Local & Remote Terminals](docs/herdr.md)** — Keep sessions running between launches or connect to remote hosts with Herdr workspaces.
- **[Relay Workspaces](docs/herdr.md#relay-workspaces-without-ssh)** — Use Terminal and Agent Chat on Linux over a self-hosted Relay without SSH.
- **[Agents](docs/agents.md)** — Chat with built-in coding agents right in a pane, track agent status across local and remote machines, and jump straight to active terminals from completion notifications.
- **[Window Sidebar](docs/window-sidebar.md)** — Keep persistent terminals, workspaces, agents, or a browser docked beside your main workspace.
- **[Command Palette](docs/command-palette.md) & [Pane Names](docs/pane-names.md)** — Search commands, workspaces, tabs, panes, and agents from one place, and hold `⌘` to peek at named panes.
- **[Scroll Mode (Experimental)](docs/scroll-mode.md)** — Navigate, select, and copy live terminal output and agent conversations with Vim-style keys.
- **[Rendering Engine](docs/terminal-rendering.md)** — Switch between Core Graphics (default) and Metal in Settings without restarting your terminals.
- **[Automatic Input Sources](docs/input-sources.md)** — Switch keyboard input sources automatically by foreground program, and stay in English inside the command palette.
- **[CLI](docs/cli.md) & [Agent Skill](docs/agent-skill.md)** — Control authorized workspaces from macOS or Linux. Read and search pane output without stealing focus, or grant separate permissions for pane control and terminal input.

## Documentation

For contributors, maintainers, and implementation details:

- [Development Guide](docs/development.md) — Architecture overview, Xcode/Tuist setup, building, testing, and code signing
- [Releases & Updates](docs/releasing.md) — Local packaging, notarization, Sparkle updates, and Linux `santty` and `santtyd` release assets
- [Terminal Internals & Validation](docs/terminal/README.md) — Terminal contracts, regression suites, and probes

## License

MIT — see [LICENSE](LICENSE).
