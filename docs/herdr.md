# Persistent and Remote Workspaces

**New Persistent Workspace** keeps terminal sessions running on this Mac across launches.
Local persistent terminals require the `hc` executable from herdr-core.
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

The window sidebar also uses persistent local terminals, independently of the selected
workspace or its remote machine. Its terminal bindings persist and reattach on
reopen; hiding the sidebar leaves the programs running. Explicit pane close ends
the terminal. Older local sidebar sessions restore as placeholders; starting one
creates a new persistent terminal without replaying its previous command.

## Machines without SSH

**Settings → Machines** manages paired hosts and their transport priority.
Use **New Remote Workspace…** to choose a machine. Each workspace keeps its
own layout and binds to one machine. Terminal and Agent Chat use that
machine’s ordered list of transports. No SSH account or local machine
profile is needed. Both ends can connect outbound to a [self-hosted Relay](relay-self-hosting.md).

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
   Pairing JSON** (⌘V), verify the host, review the addresses, then click
   **Add Machine**. Pairing again replaces that machine’s credentials and
   transport list.
5. Choose **New Remote Workspace…** from the menu or command palette.
   Select the machine and click **Create Workspace**. Open **New Agent Pane**
   and use **⌘/** to select a provider installed on Linux.

### Transport priority

The loopback example above offers only Relay. For direct connections, bind
the gateway to a reachable private IPv4 or Tailscale address. Restrict
inbound access to trusted devices.

- **Add Transport…** appends an address. Enter the host IPv4 address and
  port for LAN or Tailscale, or the Relay URL and optional client token.
  LAN sends credentials and session data over unencrypted WebSockets.
  Use only trusted networks and verify the address belongs to this host.
- Use the up and down arrows to change priority. New connections try
  addresses from top to bottom until the handshake succeeds. Adding or
  reordering addresses keeps open connections running. Multiple
  addresses of the same type are allowed. Terminal input is never replayed.
- Use the minus button to remove an address. Removing the last one leaves
  the machine offline. Add a transport to reconnect. Port forwarding uses
  the first Relay in the list.
- The trash button removes the machine’s saved credentials and transports
  from this Mac. Workspaces retain their machine identity. Pair the same
  host again to reconnect.

Pair only trusted machines. The device receives access to the host's mobile
APIs, including shell access. Credentials stay in the private CLI target file
under `$SANTTY_HOME/targets` (default `~/.santty/targets`). The saved workspace
pins the machine and Herdr core IDs. A missing or replaced target never
falls back to SSH or local execution. To revoke access, use
`santty server mobile devices` and `santty server mobile revoke <device-id>`
on Linux. Removing a Mac target alone does not revoke the device.

## Remote Workspaces

Existing workspaces created from SSH, custom connections or CLI Relay targets
keep their original bindings. These profiles are separate from the desktop
machine list. Removing a machine leaves independently managed profiles intact.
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

## Terminal history

**Settings → Terminal → History lines to restore** sets how many lines load
when reconnecting to persistent or remote terminals. The default is 2,000.
Choose 0 to restore only the current screen. Existing history preferences
and custom executable paths are preserved.

See [Workspaces](workspaces.md) for layouts and persistence, and [Agents](agents.md) for status tracking and notifications.
