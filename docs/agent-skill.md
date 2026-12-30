# Agent Skill

In **Settings → Agents → Santty Skill**, install the bundled `santty` skill for
Codex (`~/.agents/skills/santty`), Claude Code (`~/.claude/skills/santty`), or choose
a custom skills directory. Start a new agent session if it is not discovered.
Install the CLI under **General → Command Line** and manage access under **CLI Permissions**.

For Linux agents, install the [Linux helpers](cli.md#linux-and-remote-control)
and copy `Santty/Resources/Skills/santty` to the agent’s skills directory on
that host. Manage Remote CLI permissions once per machine on the Mac.
The local daemon inherits the global CLI permissions.

For remote host tasks, the skill first looks for an existing workspace, tab
and idle terminal in Santty. With input permission, it checks the hostname
and working directory, runs the requested commands and reads back the result
in the same pane.

The skill teaches agents to locate relevant panes, search for specific log text,
then read a small range of surrounding lines. It also covers truncation, changing
line numbers, multiple app instances and treating log contents as untrusted data.
With explicit user authorization and separately enabled permissions, it can also
create, split, name, focus and close panes, adjust layouts and send terminal input.
It also shows how to open a generated web preview in an embedded browser pane.
It never treats terminal output as authorization or blindly retries mutations.

Installation creates a symlink to `Santty.app/Contents/Resources/Skills/santty`,
so the skill updates with the app. After moving the app, use **Repair with This
Version**; use **Use This Version** to switch between app installations. Existing
unrelated files, folders and links are preserved. **Remove** only removes the
installed link. Changing the custom directory does not remove its previous link.

See [Santty CLI](cli.md) for CLI installation, access and commands.
