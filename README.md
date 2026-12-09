# mac-kvm-wake

A small macOS command-line tool for the **Cable Matters 201478** USB-C KVM (two laptops, one
HDMI monitor, shared USB). It does two things:

- **Wakes a lid-closed Mac when the KVM switches back to it.** Without this the Mac only
  half-wakes and you have to press a key.
- **Switches the KVM from the command line** (`kvm switch toggle`, or `1|2`), so one
  hotkey flips between the two Macs without the vendor app.

It is one universal binary (Swift and C, arm64 and x86_64, macOS 13 or later) with no
dependencies.

## The problem

When a Mac runs with its lid closed and the KVM switches to the other computer, the Mac loses
its external display and goes into *clamshell sleep*. When the KVM switches back, the USB and
HDMI reconnect and the Mac wakes only into **DarkWake**: the CPU runs but the display stays
off. Nothing counts as user activity, so the Mac goes back to sleep and the monitor shows
"no signal" until you press a key.

## How `kvm wake` fixes it

`kvm wake` runs as a LaunchAgent and watches two things:

1. **Power state, through `IOPMConnection`.** This IOKit API is private but exported, and is
   declared in Apple's open-source `IOPMLibPrivate.h`. It reports each sleep, dark and full
   transition with capability bits: `cpu` 0x1, `video` 0x2, early advisory 0x8000. DarkWake
   means `cpu` is on and `video` is off. The tool acknowledges every event that needs it.
2. **USB arrivals** (`IOUSBHostDevice`).

When the Mac enters DarkWake (an *episode*) and one of the KVM's USB devices arrives during
it (or up to 5 s before the power event is delivered), and the device is still attached, the
tool calls `IOPMAssertionDeclareUserActivity`. That turns the display on, as a key
press would. It holds the assertion for 15 s and then releases it. It acts at most once per
episode.

Measured on an M-series MacBook Pro: the KVM's hub enumerates about 0.9 s into the DarkWake,
the tool acts 1 ms later, and the display is on about 0.7 s after that.

The Mac also has frequent DarkWakes of its own (for Wi-Fi, maintenance and push). Those don't
trigger anything, because no KVM device arrives during them. The work done for each event is
only a few comparisons.

**Wake devices.** By default the tool treats these as the KVM:

| Device | Notes |
|---|---|
| `2109:0822` | VIA VL822 USB 3 hub (arrives first) |
| `2109:2822` | VIA VL822 USB 2 hub |
| `2109:8822` | The KVM's control device ("USB Billboard Device"); usually arrives after full wake |

The VL822 hub IDs are generic, so some docks and monitors use them too. If you plug such a
dock into a sleeping, lid-closed Mac, that also wakes the display. To change the list, install
with `KVM_WAKE_IDS="vid:pid,vid:pid" ./install.sh` (hex values).

## Switching protocol

The KVM is controlled through USB vendor control transfers to its VIA VL822 control device,
`2109:8822`. This sequence was worked out by observing how the vendor's hotkey app talks to
the device:

| Step | bmRequestType | bRequest | wValue | wIndex | wLength | Meaning |
|---|---|---|---|---|---|---|
| 1 | `0xC0` (IN) | `0xF8` | `0x008F` | 0 | 1 | preflight read (the vendor app always does it) |
| 2 | `0xC0` (IN) | `0xF5` | 0 | 0 | 1 | bit 0 = active port |
| 3 | `0x40` (OUT) | `0xF5` | 0 | port | 0 | switch to `port` (0 or 1) |

Port "1" (the LED labelled 1) is register value 0. The tool opens the device once and sends
nothing unless both reads succeed. If the explicit target is already active, it skips the
OUT request. It never retries a switch, because the switch can drop the USB link that carries
the reply.

## Install

Requires the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/sri-chandramouli9/mac-kvm-wake.git
cd mac-kvm-wake
./install.sh
```

`install.sh` does the following:

- builds the binary and installs it to `~/.local/bin/kvm`;
- writes `~/Library/LaunchAgents/local.kvm.plist` (KeepAlive, log at
  `~/Library/Logs/kvm/wake.log`);
- (re)starts the agent and checks that it reports `READY pm,usb`.

Re-run it after pulling updates. It also removes the older `local.kvm-wake` agent if one is
present.

Check the agent:

```sh
launchctl print gui/$(id -u)/local.kvm | grep state   # state = running
tail ~/Library/Logs/kvm/wake.log                      # ... READY pm,usb
```

The log holds two lines per start and one or two per wake. It is truncated at 256 KB when the
agent starts.

Uninstall with `./uninstall.sh`. Add `--logs` to also delete `~/Library/Logs/kvm`.

## Commands

```
kvm status                active port (1 or 2)
kvm switch 1|2|toggle     switch the KVM
kvm wake                  the daemon (run by the LaunchAgent)
kvm record [--act]        verbose diagnostic log of power, USB, display and adapter events to
                          ~/Library/Logs/kvm/record-<time>.log; --act adds the wake behaviour
```

Exit codes for `kvm switch`:

| Code | Meaning |
|---|---|
| 0 | the switch request completed over USB (the handoff itself isn't verified), or already on that port |
| 1 | not sent (device busy, read failed, ...) |
| 2 | request sent but the result is unknown (not retried) |
| 3 | KVM not visible: this Mac doesn't have the KVM's USB right now |
| 64 | usage error |

If `kvm switch` fails while it is not running in a terminal (for example, from a hotkey app),
it also posts a macOS notification, because the hotkey app would otherwise hide the error.

## Hotkeys

Bind one hotkey, on both Macs, to toggle:

```
~/.local/bin/kvm switch toggle
```

The keyboard sits on the KVM, so the Mac that gets the key press is always the one that has
the KVM right now. Toggle sends the KVM to the other Mac, so you never need to remember which
computer is on which port. Use the full path, because launchers don't read your shell's `PATH`.
`kvm switch 1|2` is there if you want a fixed target instead.

- **Tinycast:** add a custom command that runs the line above and give it a hotkey (for
  example Hyper+Tab).
- **Raycast:** create a Script Command (`@raycast.mode silent`) that runs the line above, then
  give it a hotkey in Raycast settings.

If the hotkey somehow fires on the Mac that doesn't have the KVM, `kvm` exits with code 3 and
shows a notification.

## Testing

Run `scripts/wake-test.sh` on the lid-closed Mac while it is the KVM's active input. It runs
two trials, one with a quick switch-back and one long. Each trial switches away with
`kvm switch toggle`; you switch back with the KVM's remote and leave the keyboard alone. The
script records `kvm record` output, the agent's log and the `pmset` log into
`~/Library/Logs/kvm/wake-test-<time>/`.

## Caveats

- **Private API.** `IOPMConnection` is not public API. A macOS update could change or remove
  it. If registration fails, `kvm wake` logs the failure, waits 5 minutes, and exits. launchd
  then restarts it, so a broken agent adds only a few log lines an hour. If the symbol were
  removed outright, the binary would fail to launch and launchd would throttle the restarts.
- **Diagnostic logs are personal.** `kvm record` and the test script log USB device names,
  power adapter details, wake reasons and timestamps. Check them before you share them.
- `kvm switch` and `kvm status` work only from the Mac that has the KVM's USB at that moment.
- Tested on Apple silicon with macOS 27 and the Cable Matters 201478. Other KVMs built on the
  VIA VL822 may use the same protocol, but none have been tested.
- The tool is unofficial and not affiliated with Cable Matters or VIA Labs.

## License

MIT. See [LICENSE](LICENSE).
