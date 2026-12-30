# Changelog

This file lists the official releases of ForceHiDPI-Multi published as
source in this repository. Signed downloads are available at
[apps.amar.com/forcehidpi-multi](https://apps.amar.com/forcehidpi-multi/).

## 1.1.0 (build 71) — 2026-12-30

### Added

- Remember the display arrangement for each combination of connected monitors and restore it on activation.
- Restore a virtual monitor’s last HDR setting when it reconnects, including on another port.
- Return windows to a reconnected monitor unless you moved them in the meantime.

## 1.0.20 (build 64) — 2026-12-23

### Added

- See the running copy’s location and update feed beside its version in About.
- Choose each virtual desktop’s refresh rate before activation or while running, including 75 Hz.
- Expose 60 and 75 Hz in macOS Displays for compatible virtual desktops.
- Compare panel timings, variable refresh support, HDR and desktop headroom before and after mirroring.

### Fixed

- Preserve desktop position and vertical alignment when switching virtual refresh rates.
- Distinguish the monitor’s starting rate from the current virtual rate and supported variable range.

## 1.0.18 (build 47) — 2026-12-21

### Changed

- Virtual desktops take their HDR mode from the physical monitor at activation. Reactivate after changes.

### Fixed

- Use current window positions at activation and recheck windows that switch monitors.
- Try to restore each monitor’s macOS HDR setting if virtual activation changes it.

## 1.0.17 (build 39) — 2026-12-19

Initial public source release.
