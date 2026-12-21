# Building ForceHiDPI-Multi

These instructions build the application from this source tree with the
supplied `Makefile`. Official signed and notarised releases are available at
[apps.amar.com/forcehidpi-multi](https://apps.amar.com/forcehidpi-multi/).

## Requirements

- An Apple Silicon Mac running macOS 26.0 or later.
- The Apple Command Line Tools (`xcode-select --install`). The full Xcode
  application is not required.
- Python 3, only when building with update support.

The package declares Swift tools version 5.9. Version 1.0.17 was compiled
and verified with Apple Command Line Tools 27.3 and Swift 6.4.4.

The application has no third-party package dependencies. It uses private
macOS display interfaces, declared in `Sources/CPrivateAPI`.

## Build the application

```sh
make app
```

This compiles a release build, assembles the bundle and signs it ad hoc for
local use:

```
.build/release/ForceHiDPI-Multi.app
```

Open it from Finder or with `open .build/release/ForceHiDPI-Multi.app`.

## Makefile targets

| Target | Result |
|---|---|
| `make app` | Builds and signs `ForceHiDPI-Multi.app`. |
| `make build` | Compiles the release executable only, at `.build/release/ForceHiDPI`. |
| `make test` | Runs the unit tests with `swift test`. |
| `make sparkle` | Downloads the pinned Sparkle release used for update support. |
| `make artwork` | Regenerates the icon and installer artwork from `scripts/artwork.swift`. |

## Options

Set these on the `make` command line.

| Variable | Default | Purpose |
|---|---|---|
| `BUILD_DIR` | `.build` | Build output directory. |
| `APP_SIGN_IDENTITY` | `-` (ad hoc) | Code-signing identity. A named identity signs with the hardened runtime and a secure timestamp. |
| `UPDATES` | unset | Set to `1` to include Sparkle update support. |
| `UPDATE_FEED` | Official Amar feed | Appcast URL used when `UPDATES=1`. |
| `UPDATE_PUBLIC_KEY` | Official Amar key | Sparkle Ed25519 public key used when `UPDATES=1`. |

For example, to sign with your own identity:

```sh
make app APP_SIGN_IDENTITY="Developer ID Application: Example Name (TEAMID)"
```

## Update support

A default build contains no update framework and never checks for updates.

```sh
make app UPDATES=1
```

This downloads Sparkle 2.11.0 from the Sparkle project's GitHub releases,
verifies its checksum and embeds the framework in the application.

> **Note:** With the default settings, a build made with `UPDATES=1`
> connects to the official Amar release feed. It may offer to replace your
> build, including any changes you have made, with the official release. To
> keep a customised build, leave updates disabled or set `UPDATE_FEED` and
> `UPDATE_PUBLIC_KEY` to your own.

`UPDATE_FEED` must be an HTTPS URL ending in `/appcast.xml`.

When you switch from a build with updates to one without, use a fresh
`BUILD_DIR` or remove the previous application bundle first.

## Standalone executable and launch agent

`make build` produces the executable on its own, without an application
bundle. The application bundle manages Start at Login through macOS. The
standalone executable cannot, so it relies on a launch agent instead.

The supplied `com.amar.forcehidpi-multi.agent.plist` is that launch agent.
It starts the executable at login and restarts it if it exits with an
error. It expects the executable at `/usr/local/bin/force-hidpi-multi`.

The public build system has no installation target for the executable or
the launch agent. Installing them is a manual step.

## Sparkle script tests

The update settings in `scripts/sparkle.py` have their own Python tests,
separate from `make test`:

```sh
python3 -m unittest discover -s scripts
```

## Artwork and branding

`make artwork` regenerates brand assets that the MIT License does not cover.
Read [BRANDING.md](BRANDING.md) before distributing a build or a derivative
product.
