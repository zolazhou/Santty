# Herdr Workspaces

**New Herdr Workspace** creates terminals in the installed local `hc` (herdr-core).
Santty saves tabs, splits and terminal bindings locally on this Mac. Layout edits
in other Herdr clients do not change this window. Switching workspaces or quitting
Santty leaves the programs running in herdr-core. On reopen, Santty checks the
core identity before reattaching to the saved terminal addresses.

Closing a pane, tab or workspace ends the terminals Santty owns. External
viewers, including those saved by earlier versions, only detach on close.
Connection errors show a retry action; an uncertain creation is reconciled using
the pane label; a missing ambiguous result never starts a duplicate shell. Core
loss recovery (`keep`) starts a fresh shell, never reruns a lost command. `hc` is
found on PATH, in `~/.local/bin`, or in the standard Homebrew binary directories;
Santty does not install or update it.

The window sidebar also uses local Herdr terminals, independently of the selected
workspace or its remote machine. Its terminal bindings persist and reattach on
reopen; hiding the sidebar leaves the programs running. Explicit pane close ends
the terminal. Older local sidebar sessions restore as placeholders; starting one
creates a new local Herdr terminal without replaying its previous command.

## Machines without SSH

**Settings → Machines** pairs this Mac with a host running `santtyd`.
Terminal and Agent Chat share the machine's transport. A local `hc machine`
profile and an SSH account are both optional. For Relay, both ends connect
outbound to your [self-hosted Relay](relay-self-hosting.md).

1. On Linux, install `santty` and `santtyd` 1.5.20 or later together. Make
   `hc` available on the daemon's PATH. Install and authenticate the desired
   [agent](agents.md) under that Linux account.
2. From a trusted host console, start the server and enable its gateway on
   loopback. Use your Relay URL and registration token. Add
   `--client-token "$RELAY_CLIENT_TOKEN"` to the relay command if required.

   ```sh
   santty server start
   santty server mobile enable --host 127.0.0.1
   santty server mobile relay --url https://relay.example.com --token "$RELAY_HOST_TOKEN"
   santty server mobile status --json
   ```

3. Once Relay is connected, run `santty server mobile pair --json` on Linux.
   Copy the complete JSON privately. It expires after five minutes.
4. On the Mac, go to **Settings → Machines → Add Machine…**. Choose **Paste
   Pairing JSON** (⌘V), verify the host, and click **Add Machine**. Existing
   CLI Relay targets appear automatically. Pairing the same host again updates
   its entry and refreshes its addresses.
5. Click **Create Workspace** next to the machine. Open **New Agent Pane**
   and use **⌘/** to select a provider installed on Linux.

### Choosing a transport

The loopback example above offers only Relay. For direct connections, bind
the gateway to a reachable private IPv4 or Tailscale address and generate
fresh pairing JSON. Restrict inbound access to trusted devices. A machine
with several advertised transports offers a picker. Relay is selected first
when available. **Automatic** tries LAN, Tailscale, then Relay on each new
connection. Selecting one transport restricts retries to that transport.
LAN uses unencrypted WebSockets, so use LAN and Automatic only on trusted
networks. Changing transports reconnects open panes to the same host and
does not replay terminal input. Port forwarding still requires Relay.

Pair only trusted machines. The device receives access to the host's mobile
APIs, including shell access. Credentials stay in the private CLI target file
under `$SANTTY_HOME/targets` (default `~/.santty/targets`). The saved workspace
pins the machine and Herdr core IDs. A missing or replaced target never
falls back to SSH or local execution. To revoke access, use
`santty server mobile devices` and `santty server mobile revoke <device-id>`
on Linux. Removing a Mac target alone does not revoke the device.

## Remote Workspaces

**New Remote Herdr Workspace…** also offers **Herdr Profiles…** for machines configured with
`hc machine add`. Terminals run on that machine through the local core proxy;
Santty keeps the layout locally and continues using Ghostty, floating panes and
Scroll Mode. Saved bindings use the permanent remote core ID, so renaming a
machine alias does not replace its terminals. Remote cwd and process metadata
come from core; remote file paths are not opened on this Mac, and remote shells
do not receive Santty's local control socket.

Disconnected machines show their connection status and stop accepting input.
After reconnecting, Santty attaches a fresh screen and exits the old Scroll Mode;
it never replays input typed during a disconnection. Closing a remote pane, tab or
workspace kills its terminals before removing their bindings. A failed close
retains them for retry. Closing Santty only detaches viewers. None of these actions
remove the shared machine connection. Machine setup, SSH login, hc updates and
core settings remain managed through `hc machine`.

## Settings and Diagnostics

**Settings → Herdr → Connection Details** configures the `hc` executable.
**Herdr → Terminal History** sets the history loaded when a
terminal attaches (default 2000 lines, 0 for the current screen only). Paths are
validated before applying; a failed check leaves the current connection intact.
Check Connection and Reconnect show the active core identity and version without
restarting core or ending terminal processes. The panel lists configured remote
machines and can create a workspace on one. Copy Diagnostics includes connection
identity, versions, machine states and the recent error category, excluding
terminal text, environment variables, custom connection commands and raw errors.
Set fonts and themes under **Terminal** and keyboard rules under **Input Sources**.

See [Workspaces](workspaces.md) for layouts and persistence, and [Agents](agents.md) for status tracking and notifications.
