# Better Monitor Control

![Better Monitor Control](thumbnail.webp)

A better way to configure displays on the **Umbriel** Wayland compositor with Noctalia Shell. Adjust scaling, refresh rate, internal and external brightness, drag-and-drop monitor layout, and Extend/Mirror mode from a single compact panel, with changes saved directly to your Umbriel config.

## Features

- **Umbriel-native persistence:** Patches `[output.<name>]` in `~/.config/umbriel/config.toml`, validates the temporary file with `umbriel config validate -c` before replacing it, and triggers `config-reload` over Umbriel's native IPC so settings apply immediately and persist across reboots.
- **1-click scaling with automatic repacking:** Switch between `1x`, `1.25x`, `1.5x`, `2x`, and `3x` in one click. Adjacent monitors are repacked and centered automatically to avoid overlaps or gaps (preserving the active panel monitor's anchor), and the floating panel re-centers for the new logical resolution.
- **Per-monitor refresh rate presets:** Reads supported refresh rates for the active resolution from `umbriel outputs` and shows them as a 1-row button bar.
- **Unified internal and external brightness:** Reads laptop sysfs backlight (`/sys/class/backlight/*`) directly, and controls external displays via per-bus `ddcutil` (`--bus <N>`) with cached bus detection and write coalescing so dragging the slider does not flood the I2C bus.
- **Drag-and-drop layout:** Arrange displays left, right, above, below, or swap them. Directional drop zones ignore redundant no-op drops and lift the dragged card while moving.
- **Zero-copy Extend / Mirror mode (`OVERLAY` parity):** Switch between Extend and Mirror with an adaptive `Source → Mirrored` preview where clicking a target display switches the mirror source. Uses a self-contained zero-copy Wayland `OVERLAY` mirror (via `ext-image-copy-capture-v1`, `zwlr-layer-shell-v1`, and DMA-BUF direct scanout with automatic `wl_shm` fallback) so both displays stay 100% identical across Workspace Overview (`Super+W`), Spread Overview, panels, notifications, lockscreen, cursor, fractional scales, and mismatched aspect ratios—with zero extra window rules and zero workspace disruption. Works out of the box with Python (`overlay_mirror.py`) and auto-switches to the optional native C11 binary (`overlay_mirror.c`) if compiled.
- **Event-driven live updates:** Subscribes to Umbriel's `outputs` stream only while the panel is open (0% CPU when idle, no polling), auto-selects the monitor where the panel is opened, and follows Noctalia's active theme and `shell.corner_radius_scale`.

## Plugin

| Field | Value |
| --- | --- |
| ID | `1kaye/better-monitor-control` |
| Entries | Panel: `panel` |

## Requirements

- **Compositor:** **Umbriel only** (`umbriel` on `PATH` and `~/.config/umbriel/config.toml`). Other compositors (Hyprland, Niri, Sway, etc.) are not supported.
- **`ddcutil`** (optional, required for external monitor brightness over DDC/CI) with the `i2c-dev` kernel module loaded and user access to `/dev/i2c-*`:
  ```sh
  sudo pacman -S --needed ddcutil
  sudo modprobe i2c-dev
  echo i2c-dev | sudo tee /etc/modules-load.d/i2c-dev.conf
  sudo usermod -aG i2c "$USER"
  ```
- **Mirror mode backend** (both provide identical zero-copy DMA-BUF Direct Scanout via `libgbm.so.1` + automatic `wl_shm` fallback):
  - **Option 1 (Default — Zero-setup Python):** Uses the bundled `overlay_mirror.py` with standard `python3` out of the box. No compilation or extra packages needed.
  - **Option 2 (Optional — Native C11 backend for lower RAM & instant startup):** Compile the single-file, zero-external-header `overlay_mirror.c` with any C compiler (no `libwayland-dev`, no `libgbm-dev`, no root needed):
    ```sh
    mkdir -p ~/.local/bin
    cc -O2 -o ~/.local/bin/umbriel-mirror /path/to/better-monitor-control/overlay_mirror.c -ldl
    ```
    The plugin automatically detects `~/.local/bin/umbriel-mirror` (or `<pluginDir>/umbriel-mirror`) and prefers it over `overlay_mirror.py` with no config changes needed. Remove `~/.local/bin/umbriel-mirror` at any time to fall back to Python.

## Usage

Toggle the floating panel via IPC:

```sh
noctalia msg panel-toggle 1kaye/better-monitor-control:panel
```

Recommended Umbriel keybind in `~/.config/umbriel/config.toml`:

```toml
[keybinds]
"Mod+Shift+M" = { action = "spawn noctalia msg panel-toggle 1kaye/better-monitor-control:panel", repeat = false }
```

No `[[window_rule]]` is required for Mirror mode.

## IPC

```sh
noctalia msg plugin 1kaye/better-monitor-control:panel all refresh
noctalia msg plugin 1kaye/better-monitor-control:panel all select <connector>
noctalia msg plugin 1kaye/better-monitor-control:panel all mode <extend|mirror>
noctalia msg plugin 1kaye/better-monitor-control:panel all brightness <0-100>
```

## Notes

- **Compositor support:** Built strictly for **Umbriel**. It writes `[output.<name>]` (`scale`, `mode`, `position`) to `~/.config/umbriel/config.toml` via an atomic temporary file `~/.config/umbriel/.config.toml.tmp` validated with `umbriel config validate -c`.
- **Spawned commands:**
  - `umbriel outputs` — reads available refresh rates per monitor.
  - `umbriel config validate -c ~/.config/umbriel/.config.toml.tmp` — validates config before applying.
  - `noctalia msg brightness-set <connector> <0-100>` — adjusts internal laptop backlight.
  - `ddcutil detect --brief`, `ddcutil [--bus N] getvcp 10 --brief`, `ddcutil [--bus N] setvcp 10 <0-100> --noverify` — reads and sets external monitor brightness.
  - `~/.local/bin/umbriel-mirror` (if installed) or `python3 overlay_mirror.py` with `[--stop] --state <path> ...` — runs the zero-copy Wayland `OVERLAY` mirror daemon, isolates mirrored targets at runtime (`umbriel config set/unset output.<name>.position`), guards focus/layers via `umbriel subscribe outputs,layers`, and restores Extend positions cleanly on stop or hotplug.
  - `sh -c "sleep 0.15 && noctalia msg panel-close ... && noctalia msg panel-open ..."` — re-centers the floating panel after scale changes on the panel's output.
- **No network access:** The plugin makes zero network requests.
- **Mirror mode persistence:** Mirror mode is a runtime Wayland overlay and resets to Extend after reboot; changing scaling while mirroring updates only `scale` in `config.toml` without overwriting your saved Extend positions.
