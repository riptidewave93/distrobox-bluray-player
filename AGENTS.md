# AGENTS.md

Implementation reference for `setup-bluray-player.sh`: architecture, non-obvious
constraints, and the rules that keep the script non-interactive and re-runnable.
User-facing docs live in `README.md` and should stay terse. Design rationale and
gotchas belong here.

## Overview

Sets up Blu-ray playback inside a distrobox container on immutable/atomic Fedora
(Bazzite, Bluefin, Aurora, etc.) without modifying the host. A single bash
script, `setup-bluray-player.sh`, is the entire implementation.

Components:

* mpv with the `bd://` protocol (via libbluray).
* Decryption via MakeMKV's `libmmbd`, symlinked over the AACS/BD+ sonames.
  This is the only backend. The old `free` one (`libaacs` + `KEYDB.cfg`) was
  dropped because it is AACS 1.0 only and can't play 4K UHD.
* GPU + optical drive passthrough for hardware-decoded playback on Wayland.

## Design goals

* Re-runnable and mostly idempotent. Running twice is safe.
* No base-OS changes. All packages and the MakeMKV build stay in the container, and only user-home helper files are written.
* Non-interactive by default: `--yes`, pre-answered EULA, skippable key prompt.
* Works across AMD/Intel/NVIDIA GPUs.

## Repository layout

```
setup-bluray-player.sh   # entire implementation
README.md                # user-facing quick start (keep terse)
AGENTS.md                # this file
```

The script generates, but does not ship:

* `~/.local/bin/play-bluray` (host launcher)
* `~/.MakeMKV/settings.conf` (host, when a key is provided)

The MakeMKV build runs in a `mktemp -d` directory that an `EXIT` trap removes. Never create build or scratch directories in the home directory.

## Architecture

### Host vs. container split

The host handles anything needing real device visibility or user home files.
That covers device detection (`/dev/sr*`, `/dev/sg*`, `/dev/dri`, `/dev/nvidia*`), container
creation, the `play-bluray` wrapper, the MakeMKV key prompt, and argument parsing.

The container (via `run_in_box`) handles all `dnf`/rpmfusion work, the MakeMKV
build, libmmbd symlinks, and the mpv + libbluray + Mesa install.

### `run_in_box` and quoting

```bash
run_in_box() { distrobox enter "$CONTAINER_NAME" -- bash -c "$1"; }
```

The argument is a single-quoted heredoc-like string. To inject an outer-script
variable, break out of the single quotes with the `'"$VAR"'` concatenation trick:

```bash
curl ... "https://.../makemkv-oss-'"$MAKEMKV_VER"'.tar.gz"
cd "makemkv-oss-'"$MAKEMKV_VER"'"
```

Every `run_in_box` body starts with `set -euo pipefail`. Preserve this quoting
pattern when editing container blocks.

### libmmbd symlinks

A separate `run_in_box` after the build removes the distro `libaacs` and
`libbdplus` packages, then points the AACS/BD+ sonames at libmmbd:

```bash
sudo ln -sf "$LIBMMBD" /usr/lib64/libaacs.so.0
sudo ln -sf "$LIBMMBD" /usr/lib64/libbdplus.so.0
```

The packages own `libaacs.so.0`/`libbdplus.so.0`, so leaving them installed lets
any `dnf update` of them silently restore the real libs. Nothing in the container
depends on them (libbluray `dlopen`s the sonames). A missing libmmbd fails setup,
since without it there is no decryption at all.

## Configuration

```bash
CONTAINER_NAME="bluray-player"
IMAGE="registry.fedoraproject.org/fedora-toolbox:44"
MAKEMKV_VER="2.0.0"    # must match https://www.makemkv.com/download/
```

`MAKEMKV_VER` is maintained by hand, because the website tarballs are not
discoverable programmatically. Pin `IMAGE` to a specific Fedora tag (never
`:latest`). A new major version can break the MakeMKV build step, as Fedora 45
does today (see Gotchas).

## Execution flow

1. Parse args, check prereqs (`distrobox`, `podman`/`docker`).
2. Detect devices → build `--device` flags.
3. Create the container (with `--nvidia` and device flags) if missing.
   `--force-recreate` removes it first.
4. Install core packages (mpv, libbluray, Mesa drivers, RPM Fusion ffmpeg).
5. Build + install MakeMKV (oss then bin), remove `libaacs`/`libbdplus`, create
   libmmbd symlinks, then prompt for the MakeMKV key on the host.
6. Write the `play-bluray` wrapper.
7. Print summary.

## Gotchas and rules

* After extracting MakeMKV, `cd` into the explicit `makemkv-oss-$VER` dir, never `makemkv-oss-*`. The leftover tarball makes the glob match two paths (`cd: too many arguments`). Use `cd "$build"` between the oss and bin builds.
* The bin `make` step (not `make install`) aborts on the MakeMKV EULA prompt. Pre-create its marker `tmp/eula_accepted` in the build dir before `make`. Piping `yes` or sed-patching the Makefile are unreliable.
* Never mask `dnf install` with `|| true`. Install is atomic, so one absent package name fails the whole transaction, and the mask hides it. This bit us on `gcc-c++`, and on `java-21`, which F44 lacks. Pin to packages that exist.
* Use one ffmpeg. The player install pulls RPM Fusion full `ffmpeg`, so the MakeMKV build must use `ffmpeg-devel`, not Fedora's `libav*-free-devel`. The `-free` libs conflict with the full `ffmpeg-libs`.
* Fedora 45 can't build MakeMKV 2.0.0. Its ffmpeg 9.0 removed the `AVCodec` fields `libffabi` uses (`ch_layouts`, `sample_fmts`, `supported_samplerates`). F44 ships ffmpeg 8.1 and builds fine. Stay on `fedora-toolbox:44` until a MakeMKV release supports ffmpeg 9 (checked 2026-12-06).
* Pass `/dev/dri` as a directory (`--device /dev/dri`). File/by-path forms error with "No such file". NVIDIA nodes are added individually plus host-side `--nvidia` (when `/dev/nvidia0` exists). Best results need host `nvidia-container-toolkit`.
* Wayland passthrough is automatic. distrobox already shares the host Wayland/X11 sockets and `/run/user/$UID`. Re-mounting them (`--volume /run/user/$UID`, `/tmp/.X11-unix`) makes podman fail with `duplicate mount destination`.
* No window with audio only is a VO/display problem. Pass `--vo=gpu-next --gpu-context=auto --force-window=immediate`. Use `auto`, never a hardcoded `=wayland`, which hard-fails to audio-only. Isolate with `--vo=wlshm`.
* A black window with audio playing means a missing HEVC decoder. Fedora's `ffmpeg-free`/`mesa-va-drivers` strip it. Install RPM Fusion `ffmpeg ffmpeg-libs` + `mesa-*-freeworld` via `dnf install --allowerasing` (not `swap`, to stay idempotent). mpv logs `Failed to initialize a decoder for codec 'hevc'` even with `--hwdec=no`.
* The `play-bluray` wrapper defaults `--bluray-device=/dev/sr0` and `bd://` when the user omits them, and passes everything else through to mpv. The default device is prepended, not appended, so it always precedes any `bd://` URL. bd:// fails if the device option comes after it.
* If `play-bluray` exits silently, suspect `--no-terminal`, which swallows every mpv error. The wrapper uses `--quiet` instead (no status line, errors still print).
* If the disc can't be ejected after playback, look for an orphaned helper. libmmbd runs `makemkvcon guiserver` as an mpv child holding `/dev/sr0` + `/dev/sg1`. A clean mpv quit stops it, but SIGKILL/crash orphans it (`--pid host`, reparented to `systemd --user`) and eject stays busy. The wrapper kills orphaned helpers after mpv exits, sparing ones whose parent is still mpv or the MakeMKV GUI. The tray showing locked is normal: udev's `cdrom_id --lock-media` holds it so the button raises an eject request.
* `bd://` is treated as local, so mpv's cache is off by default and a slow read starves the decoder. The wrapper forces `--cache=yes` plus a large forward buffer and `--cache-pause-*` to rebuffer on underrun. The other cache flags do nothing without `--cache=yes`. Flags precede the passthrough args so users can override.
* A drive that disconnects mid-playback is a USB problem, not a disc problem. `dmesg` shows `hostbyte=DID_ERROR` → `usb ... USB disconnect` → re-enumeration (no `Sense Key`/`Medium Error`). External slim BD drives brown out under load. The fix is power/cable/port (Y-cable, powered hub, rear/USB-2 port, `usbcore.autosuspend=-1`), not software. The drive is already `usb-storage` (BOT) not UAS, so the `usb-storage.quirks` workaround doesn't apply.
* Repeated `split lock detection: ... bus_lock trap` from a MakeMKV thread means the kernel is throttling it as a penalty, and that throttle is the stutter. Host fix `kernel.split_lock_mitigate=0`. It stays out of the script (no base-OS changes).
* If Steam Game Mode dims or sleeps mid movie, mpv's idle inhibit isn't reaching Steam. Under gamescope mpv is an X11 client, and Steam only honors `org.freedesktop.ScreenSaver.Inhibit` on D-Bus. The wrapper runs a host `python3` (PyGObject) helper that holds an inhibit until mpv exits. It must stay running because the spec drops an inhibit when its sender disconnects, so a one-shot `gdbus call` won't work.
* `No protocol handler ... bd://` means the libmmbd symlinks are missing or the MakeMKV key is invalid. Re-run setup and check the key.
* The host side checks `^app_Key` in `~/.MakeMKV/settings.conf` and prompts for a key. The build pre-creates a skeleton file.

## Disc menus (not shipped, VLC + legacy JDK recipe)

Menus are intentionally unsupported. mpv only does title playback and never
drives libbluray's menu mode, so it can't show HDMV or BD-J menus regardless of
Java. The verified path, if we ever want them, is VLC + a legacy JDK:

1. Install `libbluray-bdj libbluray-utils vlc` in the container.
2. Use a JDK with a working SecurityManager. BD-J sandboxes disc Java via
   `SecurityManager`, which JDK 24 removed, and F44 ships only JDK 25/latest.
   Use Temurin JDK 8: SecurityManager works with no
   `-Djava.security.manager=allow` flag, and it matches the jar exactly
   (`libbluray-*-j2se` is Java 8 bytecode, class version 52). Bundle it
   self-contained in the container:
   ```bash
   curl -fsSL -o /tmp/jdk8.tgz \
     "https://api.adoptium.net/v3/binary/latest/8/ga/linux/x64/jdk/hotspot/normal/eclipse"
   mkdir -p ~/.local/lib/temurin8 && tar -C ~/.local/lib/temurin8 -xf /tmp/jdk8.tgz
   ```
3. Launch with `JAVA_HOME` pointing libbluray at the JDK, and force VLC audio to
   `pulse`. Its native `pipewire` aout in 3.0.x is broken (`sample frequency (0)`
   + stuttering):
   ```bash
   JAVA_HOME=~/.local/lib/temurin8/jdk8u<ver> vlc --aout=pulse bluray:///dev/sr0
   ```
   `BD_DEBUG_MASK=0x90` surfaces BD-J VM logs (`0x80` is the BDJ flag). Verified
   working: video + menus render, audio clean. Would live as a VLC menu launcher
   alongside the mpv title-playback wrapper.

## Diagnostics

```bash
# Manual playback (diagnostics)
distrobox enter bluray-player -- mpv --vo=gpu-next --hwdec=auto \
  --gpu-context=auto --no-terminal bd:// --bluray-device=/dev/sr0

# Inside the container
makemkvcon info disc:0
ls -l /usr/lib64/libaacs*   # should point at libmmbd
```

Checklist when playback is broken:

1. Devices visible on host? `ls -l /dev/sr* /dev/dri /dev/nvidia*`
2. Devices visible in container? `distrobox enter ... -- ls -l /dev/sr0 /dev/dri`
3. libmmbd active? `ls -l /usr/lib64/libaacs.so.0`
4. MakeMKV key present? `grep app_Key ~/.MakeMKV/settings.conf`
5. mpv VO/hwdec flags in use?
6. NVIDIA: host has `nvidia-container-toolkit` and container created with `--nvidia`?

## Testing

* Use `--force-recreate` during development. Recreate the container after editing
  device or container-creation logic.
* Re-run against an existing container that still has `libaacs` installed and
  confirm the symlinks survive.
* Verify the generated `play-bluray` wrapper contains the gpu-next flags.
* Confirm `set -e` actually halts the MakeMKV build on failure. The "complete"
  message must not appear if an earlier step failed.

## Known limitations

* No disc menus (HDMV or BD-J): mpv does title playback only. A VLC + legacy-JDK
  path works if ever needed, see "Disc menus" above.
* Very new discs may need a fresh MakeMKV beta key or a newer `MAKEMKV_VER`.
* Assumes an x86_64 Fedora toolbox image.
* `MAKEMKV_VER` must be bumped manually.

## Future ideas

* A `--verify` health-check subcommand (symlinks, key, mpv version, devices).
* `.desktop` integration that survives OS updates.
* Custom container image support.
* Disc menus in mpv once Fedora packages mpv 0.42.0 or newer. It adds HDMV and BD-J menu navigation as a "Disc Menu" edition. BD-J still needs `libbluray-bdj` and a JDK with SecurityManager (see "Disc menus").

## References

* MakeMKV download / version: https://www.makemkv.com/download/
* MakeMKV free keys: https://www.makemkv.com/forum2/viewtopic.php?f=5&t=1053
* distrobox: https://distrobox.it/
* Arch Wiki "Blu-ray"

## Contributing and style

### Code

* Comments: none by default. One line when the reason is not obvious from the code, two only when truly required. Anything longer belongs in the commit message or in Gotchas above.
* Control flow is sequential plain `if` blocks with named booleans. No `case` dispatchers, no `elif` chains, and no `&&`/`||` chains used as statements.
* Write the least code that does the job. No speculative helpers, and code with one call site stays inline.
* No cosmetic changes such as renames, reformatting or tidy ups.
* Keep the script non-interactive and re-runnable. Prefer `--yes`/pre-answered prompts and `install --allowerasing` over `dnf swap`. Never mask a real failure with `|| true`.

### Docs

* `README.md` stays terse and user-facing. `AGENTS.md` holds durable rationale and gotchas, one bullet each (symptom, cause, rule).
* Never use `;`, `--`, an em dash or a standalone `-` as punctuation. Split the sentence, or use a comma, or a colon before a list. Code is exempt.
* Headings use sentence case. Bullets use `*`. Don't open a bullet with a bold label.
* Keep sentences under 25 words. When in doubt, cut.

### Commits

* Commit messages follow [Conventional Commits](https://www.conventionalcommits.org): `feat:`, `fix:`, `docs:`, `refactor:`, `chore:`, etc.
* After a non-obvious fix, add a bullet to Gotchas and rules. After a user-visible change, update `README.md`.
