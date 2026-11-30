# neo-compute

A single-binary MCP server (stdio) that gives Claude Code perception and
action on the desktop: Windows 11, and Linux under GNOME, KDE Plasma and
wlroots compositors. Scope and stories: `tasks/prd-neo-compute.md` and
`tasks/prd-linux-port.md`.

## Linux: reading your mice for the kill switch

Under KDE Plasma and wlroots compositors, real mouse and keyboard input
needs `--physical-input evdev`: the kill switch then reads your mice and
touchpads from `/dev/input`, the only source that tells your hand from
injected input, and pauses the agent on any button press or on more than
8 px of motion during an action. Keyboards are never read.

Give your user read access to mice and touchpads only, never to a
keyboard, with this udev rule (`tools/udev/70-neo-compute-pointers.rules`):

```
SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}!="1", ENV{ID_INPUT_MOUSE}=="1", TAG+="uaccess"
SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}!="1", ENV{ID_INPUT_TOUCHPAD}=="1", TAG+="uaccess"
```

```
sudo install -m 0644 tools/udev/70-neo-compute-pointers.rules /etc/udev/rules.d/
sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=input
```

`uaccess` grants the read to the user of the local session in front, as
systemd-logind does for audio devices. The server also refuses any node
that reports letter keys, even one marked as a pointer.

Once paused, the agent resumes only on a physical click on its label at
the top of the screen ("En pause : clique ici pour reprendre"): the click
counts only when evdev shows the same button pressed and released at the
same milliseconds, so no program of the session can resume it for you.
