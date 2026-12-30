# magic-trackpad-hz

Unlocks ~111 Hz (9 ms) polling on wired USB Apple Magic Trackpads on macOS instead of the default 66.7 Hz (15 ms).

## Why

When you plug in a Magic Trackpad over USB, macOS (`HSTouchHIDService`) sends HID Feature Report `0x99` (`MTScanRate`) with `15000` µs (66.7 Hz). This makes scrolling on the Magic Trackpad feel slow/laggy compared to the Macbook's built-in trackpad.

This daemon watches for USB attach and system wake via IOKit and writes `7500` µs to Report `0x99`, unlocking the trackpad's native ~111 Hz rate (tested on `0x0265`).

Wired USB only: Bluetooth is skipped because `bluetoothd` enforces a 15 ms sniff interval on Apple Silicon and reverts changes within ~50 ms. Blame Apple for this.

## Usage

```sh
make
./magic-trackpad-hz --status   # show current Report 0x99 value
./magic-trackpad-hz --once     # apply once and exit
./magic-trackpad-hz            # run in foreground (Ctrl-C to stop)
```

Pass `-i <us>` to test another interval (default `7500`).

## Install / Uninstall

```sh
git clone https://github.com/fragilebody/magic-trackpad-hz.git
cd magic-trackpad-hz
make install     # installs ~/.local/bin/magic-trackpad-hz + LaunchAgent
make uninstall
```
