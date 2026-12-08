# TermX

[![License: GPL v2](https://img.shields.io/badge/License-GPL_v2-blue.svg)](LICENSE-GPL-2.0)

Linux terminal for iPhone and iPad. Boots Debian trixie (arm64) on a
native Linux 6.18.60 kernel and opens into a shell.

## Features

Kernarium provides:

- Linux 6.18.60 kernel compiled to native arm64 through User-mode
  Linux

TermX adds:

- Debian trixie guest with working `apt` and `fastfetch` installed
- Persistent data disk sized at install (2-32 GiB, default 2 GiB)
- Ghostty terminal (`libghostty`) with tmux windows
- Docker after `sudo apt install docker.io`
- Localhost proxy: guest `127.0.0.1` services answer on the phone
- In-app JIT pairing through StikJIT
- Background keep-alive toggle; it uses Location Always

## Requirements

- iPhone or iPad, iOS 27 or later
- SideStore, AltStore, or LiveContainer with a developer certificate

## Install

1. Download the IPA (31 MiB) from
   [Releases](https://github.com/spyboi-dev/termx/releases).
2. Sideload it with SideStore, AltStore, or LiveContainer.
3. Open TermX, pick a disk size, and tap Install. The first launch
   downloads the Debian image.

## How it works

The app loads the Kernarium runtime at start. Guest memory is the
device RAM minus a 1 GiB reserve; a vsock bridge forwards localhost
ports.

## Build

See [BUILD.md](BUILD.md). CI builds the runtime framework; copy it
into `termx/Frameworks/`, then run `./build.sh` in `termx/`.

## License

GPL-2.0-or-later (`LICENSE-GPL-2.0`). Based on
[imxieyi/Kernarium](https://github.com/imxieyi/Kernarium) (GPL-2.0);
UI modeled on [hbang/NewTerm](https://github.com/hbang/NewTerm)
(Apache-2.0); rendering by Ghostty's `libghostty` (MIT).
