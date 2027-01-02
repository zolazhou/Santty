# Agents

## Agent Chat

Open **New Agent Pane** and press **⌘/** to choose an agent. Santty includes
Antigravity, Codex, pi, Claude Code, OpenCode and Hermes Agent in the picker.
**Settings → Agents → Built-in Agents** shows which executables Santty can
find on this Mac and lets you override their paths.

| Agent | Default command | Setup |
| --- | --- | --- |
| Claude Code | `claude-agent-acp` | Install **Claude Agent** from **ACP Adapters** or provide the [ACP adapter](https://github.com/agentclientprotocol/claude-agent-acp) executable. The interactive `claude` command alone cannot serve this connection. |
| OpenCode | `opencode acp` | Run `opencode auth login` if needed. Santty adds `--pure` to skip external plugins only when `opencode acp --help` lists it. |
| Hermes Agent | `hermes-acp` | Install Hermes Agent on the host running `santtyd`. Run `hermes-acp --check` to verify the installation and `hermes-acp --setup` to configure it. |

Hermes requires a Hermes-capable `santtyd` (1.5.11 or later). Remote workspaces
and iOS use the host’s providers, models and credentials. A Mac executable
override applies only to local sessions.
Cold starts can take about 20 seconds. If probing fails, retry or switch to
Hermes with its default model.

An installed ACP adapter with the same ID supplies its own command and arguments
unless you set an explicit executable path. Remote workspaces use programs
installed on the remote host.

### Permissions

Every agent pane offers four Santty policies. Use `santtyd` 1.5.17 or later
on the host. Santty uses the agent’s matching mode when available and handles
approval requests itself when the agent lacks that mode.

- **Ask** prompts for approval.
- **Auto Edit** approves workspace edits and asks about shell commands.
- **Auto** lets the agent review routine actions. Without native review,
  Santty allows workspace reads, searches, edits and thinking. Antigravity
  can also forward routine actions in native Auto. Santty reviews those
  requests and allows simple read-only workspace queries such as `ls`,
  `find` and `rg`. Commands with unclear scope still need approval.
- **Full Access** answers permission requests automatically, including pending
  requests. Santty prefers a one-time Allow. Questions and forms still need answers.

Santty can only review actions that the agent submits for approval.
Hermes defaults to **Ask** on first use. Its native **Auto Edit** also allows
non-sensitive temporary edits. A Hermes model change may request permission
at startup, on resume or between messages. The selected model changes only
after Hermes confirms the switch. If the session disconnects or fails to
resume, retry the same thread.

## Herdr agent tracking

**Show Agents** (⌘⇧M by default) is available from the Pane menu, command palette and the
toolbar’s Agents button (with an unread badge when reports exist). It follows
program status from herdr-core across local and remote machines, including while
a Local workspace is selected. Programs must report OSC 7501 status; Santty does
not guess activity from process names or screen text, or install agent hooks.
Root and child records show working, blocked, error, idle and unknown states.
Ended agents leave the list; their message history remains in memory.
Only an explicit `done` report creates a completion message; a turn increment or
`idle` can also mean interruption. Initial, reconnect and missed-event snapshots
establish a baseline and do not replay old notifications.

Each agent row has a message button on the right showing its message count and
highlighting unread messages. Click it to open that agent's message history in a
popover. Root and child agents keep separate histories. Click an agent, message
or notification to open its terminal, or use Up/Down, Control-P/Control-N, Enter
and Escape in the panel.
Existing Santty panes retain their workspace, tab and floating presentation.
External terminals get a saved viewer: closing that viewer, its tab or workspace
only detaches and never kills a program started by another client. Ordinary
Santty-owned persistent terminals keep their existing close-to-end behavior. Messages and
unread state are local to this app, kept in memory with a 256-message limit.

Use **Pane → New Agents Pane** for an Agents list beside your terminals, or
**Pane → Sidebar → Add Agents** for a persistent sidebar list. Both show Agents
with per-agent message popovers, share live updates and navigation, and restore
with the saved layout. Codex, Claude Code, pi, OpenCode, Freehand, GitHub Copilot and
Antigravity use local brand icons; status dots remain separate from agent identity. Unknown
agent types retain their reported names and a generic icon. Remote workspaces show the machine name and a network icon in the Workspaces list, picker and command palette.
Original SVGs, source references and license notices are bundled in
`Santty/Resources/BrandIcons/`.

Terminal agent notifications are enabled for all agent types. Santty requests macOS
notification permission when the first banner is needed; notification delivery
can be controlled in macOS System Settings. Watching the target tab suppresses
its system banner. The directory and Messages continue updating independently.



See [persistent terminals](herdr.md) for terminal agent tracking requirements. To let an agent read pane logs, see the [CLI](cli.md) and [Agent Skill](agent-skill.md).
