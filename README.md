# distrobox-bluray-player

Blu-ray and 4K UHD Blu-ray player via distrobox (mpv + MakeMKV's libmmbd).

* Decryption via MakeMKV's libmmbd (AACS 1.0/2.0, BD+)
* All packages inside container (no base OS changes)

## Quick start

```bash
git clone https://github.com/riptidewave93/distrobox-bluray-player.git
cd distrobox-bluray-player
chmod +x setup-bluray-player.sh
./setup-bluray-player.sh
```

## Prerequisites

* Atomic Fedora (Bazzite etc.) with distrobox + podman
* Optical drive + GPU visible on host
* NVIDIA: script auto-passes `--nvidia` to distrobox create if /dev/nvidia0 detected (recommended for Wayland + accel)
* Internet + Blu-ray disc you own

## Usage

Enter container:

```bash
distrobox enter bluray-player
```

### Play a disc

```bash
# Recommended: device option before the URL
distrobox enter bluray-player -- mpv --vo=gpu-next --hwdec=auto --gpu-context=auto --bluray-device=/dev/sr0 bd://
# or use the wrapper (forces a window)
play-bluray                                # defaults to /dev/sr0
play-bluray --bluray-device=/dev/sr1 bd://   # override device/URL
```

The wrapper in `~/.local/bin/play-bluray` (ensure it's in PATH) adds the
gpu-next/hwdec render flags. Its cache/buffer flags read ahead, so a slow disc
buffers instead of stuttering. It supplies `--bluray-device=/dev/sr0` and `bd://`
if omitted. Any other arguments pass through to mpv and override the defaults.
It also keeps the screen awake while mpv is open, including in Steam Game Mode.

### Rendering

* AMD/Intel: `/dev/dri` + Mesa (script passes `--device /dev/dri` and `--group-add video`).
* NVIDIA: auto `--nvidia`, host `nvidia-container-toolkit` recommended.
* distrobox shares the host Wayland/X11 sockets automatically, so no extra mounts are needed.

## Command line options

| Flag                    | Description                                              |
|-------------------------|----------------------------------------------------------|
| `--container-name NAME` | Name of the distrobox (default: `bluray-player`)         |
| `--image IMAGE`         | Container base image (default: `fedora-toolbox:44`)      |
| `--force-recreate`      | Remove and recreate the container                        |
| `--help`                | Show help                                                |

Re-running the script is safe and mostly idempotent.

## Decryption

The script builds MakeMKV in the container and symlinks its `libmmbd` over
`libaacs.so.0` and `libbdplus.so.0`, so libbluray decrypts through MakeMKV. This
handles 4K UHD (AACS 2.0, via a LibreDrive-capable drive) as well as 1080p discs.
The distro `libaacs`/`libbdplus` packages are removed so a `dnf update` can't
restore them over the symlinks.

## Desktop integration (optional)

```bash
distrobox-export --app mpv
distrobox-export --app makemkv
```

(Or use DistroShelf.)

## Menus (not supported)

Disc menus (HDMV and BD-J/Java) are not supported. mpv only does title
playback and never drives libbluray's menu mode. Playback skips straight to the
main title, which is fine for most use. Menus do work under VLC with a legacy
JDK, and `AGENTS.md` documents that path if we ever switch players.

## Troubleshooting

### Devices not visible

* Check: `ls /dev/sr* /dev/sg* /dev/dri /dev/nvidia*`
* NVIDIA: script auto uses `--nvidia` (pair with host nvidia-ctk for best results).

### Title never starts

* Check the libmmbd symlink: `distrobox enter bluray-player -- ls -l /usr/lib64/libaacs.so.0`. Re-run the script if it isn't `libmmbd`.
* Check the MakeMKV key, and that MakeMKV itself reads the disc: `distrobox enter bluray-player -- makemkvcon info disc:0`.
* See the error with `BD_DEBUG_MASK=0x90 mpv -v --bluray-device=/dev/sr0 bd://`.

### MakeMKV needs a key or license

* Script checks/prompts for key during setup.
* Get key: https://www.makemkv.com/forum2/viewtopic.php?f=5&t=1053
* License pre-accepted on install.

### mpv not found after export

* Use full `distrobox enter ... -- mpv` or ensure PATH.

### Black video, audio plays

Missing HEVC codec (Fedora strips it from `ffmpeg-free`/`mesa-va-drivers`). Re-run the setup script, or fix by hand:

```bash
distrobox enter bluray-player -- sudo dnf install -y --allowerasing ffmpeg ffmpeg-libs mesa-va-drivers-freeworld
```

### No window, audio only

This is a display/VO issue. Run from a desktop session, not ssh. Test the software VO to isolate it:

```bash
distrobox enter bluray-player -- mpv --vo=wlshm --force-window=immediate --idle --no-terminal
```

Window appears → display works, issue is GPU/VO context (try `--vo=x11` under XWayland). No window → check the session, or `nvidia-container-toolkit` on NVIDIA hosts.

### Drive disconnects mid-playback

`dmesg` shows `hostbyte=DID_ERROR` then `usb ... USB disconnect` (no `Sense Key`/`Medium Error`). The USB drive is dropping off the bus, not hitting a bad disc. External slim BD drives brown out under load. Fix the power/connection: dual-USB "Y" cable or powered hub, a rear motherboard port (USB 2.0 is fine), a shorter cable, or disable autosuspend (`usbcore.autosuspend=-1`). No buffer setting helps, because a disconnected drive has nothing to read.

## Updating

Re-run with desired flags. Use `--force-recreate` for a clean container.

## Contributing

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org)
(`feat:`, `fix:`, `docs:`, `refactor:`, `chore:`, …). See `AGENTS.md` for code
and documentation style.

## Files and credits

* Container, `~/.local/bin/play-bluray`, `~/.MakeMKV/settings.conf`.

Sources: Arch Wiki (Blu-ray), MakeMKV forum, Bazzite docs.

## Legal

The MIT license covers only this repository's own files: the setup script and
docs. It grants no rights to, and does not alter the license of, the third-party
software the script downloads, builds, or installs (MakeMKV, ffmpeg,
etc.). Each keeps its own license and terms. This project
ships none of them and no decryption keys.

Circumventing copy protection is regulated differently by jurisdiction (e.g.
DMCA, EUCD). Complying is your responsibility. Use only with discs you own.

## License

MIT, see [LICENSE](LICENSE). Applies to this repo's code/docs only (see Legal).
