<p align="center">
  <img src="docs/release.png" alt="ForceHiDPI-Multi by Amar Micro Inc." width="720">
</p>

# ForceHiDPI-Multi

ForceHiDPI-Multi brings native and virtual HiDPI to multiple external
displays on Apple Silicon Macs, including 4K monitors and other resolutions.

It is a macOS menu bar application. Each selected external monitor gets its
own sharp HiDPI desktop, using a native HiDPI mode where macOS offers one and
a virtual display where it does not.

**Signed downloads, product information and support:
[apps.amar.com/forcehidpi-multi](https://apps.amar.com/forcehidpi-multi/)**

This repository hosts the source code of each official release. Application
binaries and updates are distributed from the website.

## Features

- **Independent desktops** for several external monitors at once, each
  managed separately.
- **Native and virtual HiDPI together.** The app detects which monitors can
  run a native HiDPI mode and serves the others through virtual displays.
- **Capability analysis** that determines and remembers which combinations
  of monitors work natively on your hardware.
- **Per-display settings**: management mode, scale factor, refresh rate,
  SDR compositing and a custom name.
- **Safe changes.** Every display change is applied as a trial with a
  keep-or-revert countdown.
- **Remembered monitors.** Settings follow each physical monitor across
  docks and workstations, and can activate when displays connect.
- **Brightness control** for external monitors over DDC/CI, with a menu
  slider and configurable global shortcuts.
- **Pause for apps.** HiDPI can pause while chosen applications run, such as
  games or screen recorders, including a launch option for Steam.
- **Window restoration** after display changes, with your permission for
  Accessibility access.
- **Command-line options** to select displays, list them and report panel
  details. Run the executable with `--help`.

## HiDPI on 4K monitors

macOS does not always offer a full-resolution HiDPI mode for an external
monitor. ForceHiDPI-Multi can provide a full 3840 × 2160 desktop with 2×
HiDPI rendering on a 4K display, using a native mode where one is available
and a virtual display where it is not.

Monitors of other resolutions are handled the same way: each desktop is
sized from the monitor's own panel resolution, with a scale factor from 2×
to 4×.

<p align="center">
  <img src="docs/hybrid.png" alt="Three monitors: virtual, native and virtual HiDPI" width="720">
</p>
<p align="center"><em>Example configuration: one native and two virtual HiDPI
desktops, each at 3840 × 2160, 2× and 60 Hz.</em></p>

## Compatibility

| | |
|---|---|
| Mac | Apple Silicon |
| macOS | 26.0 or later |
| Monitors | Multiple external monitors of any resolution |
| Tested hardware | M4 Mac mini and M4 Max Mac Studio, mainly with 4K displays |

## Download

Download the signed and notarised application from the official page:

**[apps.amar.com/forcehidpi-multi](https://apps.amar.com/forcehidpi-multi/)**

## Building from source

With the Apple Command Line Tools installed on an Apple Silicon Mac:

```sh
make app
open .build/release/ForceHiDPI-Multi.app
```

See [BUILDING.md](BUILDING.md) for requirements, tests and optional update
support.

## Support

For questions, issues and feedback, please use the
[contact form](https://amar.com/#contact) on the Amar website.

## Credits

ForceHiDPI-Multi is developed by Jacques Amar at Amar Micro Inc. It builds
on the work of two open-source projects:

- **[Force HiDPI](https://github.com/sammcj/force-hidpi)** by Sam McLeod.
  ForceHiDPI-Multi was originally forked from version 1.6.1. His
  [firmware analysis](https://smcleod.net/2026/03/new-apple-silicon-m4-m5-hidpi-limitation-on-4k-external-displays/)
  explains the limitation the app addresses.
- **[MonitorControl](https://github.com/MonitorControl/MonitorControl)**.
  The DDC brightness code includes portions adapted from its original
  `Arm64DDC.swift`.

## License

The source code is released under the [MIT License](LICENSE), which carries
the copyright notices of Amar Micro Inc., Sam McLeod and MonitorControl.

The Amar name, the Amar logo and the ForceHiDPI-Multi application icon are
not covered by the MIT License. See [BRANDING.md](BRANDING.md) before
distributing a build or a derivative product.
