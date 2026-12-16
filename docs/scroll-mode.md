# Scroll Mode (Experimental)

Press **Shift-Command-S** or choose **Enter Scroll Mode** in the command palette
to navigate and copy text in the focused terminal or Native Agent chat. A yellow
cursor marks your position. Output stays live and entering or leaving Scroll Mode
keeps your current scroll position.

| Key                      | Action                                                                     |
| ------------------------ | -------------------------------------------------------------------------- |
| `h/j/k/l` or arrow keys  | Move the cursor                                                            |
| `0` / `$`                | Beginning / end of the displayed line                                      |
| `^`                      | First nonblank cell of the displayed line                                  |
| `w` / `b` / `e`          | Next word start / previous word start / word end (punctuation is separate) |
| `W` / `B` / `E`          | Same motions for whitespace-delimited words                                |
| `Ctrl-U/D`               | Move half a page                                                           |
| `Ctrl-B/F`, Page Up/Down | Move a page                                                                |
| `gg` / `G`, Home/End     | Beginning / end of the retained buffer                                     |
| `v` / `V`                | Toggle character / whole displayed row selection                           |
| `y` or Command-C         | Copy, preserving mode, selection, cursor and scroll position               |
| Escape                   | Cancel selection, then exit on the next press                              |
| `q`, `i` or Return       | Exit scroll mode                                                           |

Switching panes or tabs exits Scroll Mode. Copying with an empty selection
leaves the clipboard unchanged.

## Native Agent

Scroll Mode pauses automatic scrolling while replies stream in. Keyboard
scrolling follows the macOS Reduce Motion setting. Use the trackpad or mouse
wheel to interrupt a keyboard scroll.

The cursor moves through selectable text in the timeline, including prompts,
replies and code. Expand any collapsed details you want to read before entering.
Buttons, images and collapsed content are skipped. Use `G` to reach the latest
reply. Changing the pane width clears the selection as text wraps again.
Exiting returns focus to the composer with your draft intact.

## Terminal

Ghostty renders the current viewport and retained scrollback, preserving ANSI
colors, fonts and grid layout. Mouse selection and scrolling are supported.
Mouse reporting and click actions are disabled so selection cannot send input
to a running TUI or move the shell's input cursor.
Word motions also extend an active selection. They treat displayed row breaks
(including soft wraps) as word boundaries and skip blank rows.

Resizing cancels the selection because text may reflow. If ongoing output
evicts the rows you are reading, the cursor and selection anchor may move.
