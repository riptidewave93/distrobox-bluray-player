#!/bin/bash
# Blu-ray player setup in a distrobox (mpv + MakeMKV libmmbd), with no base OS changes.

set -euo pipefail

CONTAINER_NAME="bluray-player"
IMAGE="registry.fedoraproject.org/fedora-toolbox:44"
FORCE_RECREATE=false
MAKEMKV_VER="2.0.0" # Update as needed from https://www.makemkv.com/download/ or forum

log() {
  echo "[setup-bluray] $*"
}

die() {
  echo "[setup-bluray] ERROR: $*" >&2
  exit 1
}

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

while [[ $# -gt 0 ]]; do
  arg="$1"
  shift
  handled=false
  if [[ "$arg" == "--container-name" ]]; then
    CONTAINER_NAME="$1"
    shift
    handled=true
  fi
  if [[ "$arg" == "--image" ]]; then
    IMAGE="$1"
    shift
    handled=true
  fi
  if [[ "$arg" == "--force-recreate" ]]; then
    FORCE_RECREATE=true
    handled=true
  fi
  if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --container-name NAME   (default: $CONTAINER_NAME)
  --image IMAGE           (default: $IMAGE)
  --force-recreate        Nuke container
  --help

Re-run is safe/idempotent. Checks ~/.MakeMKV/settings.conf for key.
EOF
    exit 0
  fi
  if [[ "$handled" == "false" ]]; then
    die "Unknown argument: $arg. Use --help for usage."
  fi
done

if ! command_exists distrobox; then
  die "distrobox required"
fi
if ! command_exists podman && ! command_exists docker; then
  die "podman/docker required"
fi

DEVICES=""
GUI_FLAGS=""
shopt -s nullglob
for dev in /dev/sr* /dev/sg*; do
  DEVICES+=" --device $dev"
done
if [[ -d /dev/dri ]]; then
  DEVICES+=" --device /dev/dri"
  GUI_FLAGS=" --group-add video" # dri access for video decode/render on AMD/Intel
fi
for dev in /dev/nvidia*; do
  DEVICES+=" --device $dev"
done
if [[ -z "$DEVICES" ]]; then
  log "WARNING: no optical or GPU devices found"
fi

# -r/-w honors logind ACLs, not bare group membership, and each optical sg node shares its sr node's access.
groups=""
for dev in /dev/sr*; do
  if [[ -r "$dev" && -w "$dev" ]]; then
    continue
  fi
  g=$(stat -c '%G' "$dev")
  if [[ " $groups " != *" $g "* ]]; then
    groups+=" $g"
  fi
done
shopt -u nullglob
groups="${groups# }"
if [[ -n "$groups" ]]; then
  log "WARNING: no access to optical device(s), add your user to group(s): $groups"
  log "  sudo usermod -aG ${groups// /,} $USER   # then log out and back in"
fi

container_exists() {
  distrobox list --no-color 2>/dev/null | grep -q "$CONTAINER_NAME"
}

if [[ "$FORCE_RECREATE" == "true" ]] && container_exists; then
  distrobox stop "$CONTAINER_NAME" --yes 2>/dev/null || true
  distrobox rm -f "$CONTAINER_NAME" || true
fi

if ! container_exists; then
  # distrobox already shares the Wayland/X11 sockets and /run/user/$UID, and re-mounting them fails.
  create_args=(--image "$IMAGE" --name "$CONTAINER_NAME" --yes)
  if [[ -e /dev/nvidia0 ]]; then
    create_args=(--nvidia "${create_args[@]}")
  fi
  additional="${DEVICES}${GUI_FLAGS}"
  if [[ -n "${additional// }" ]]; then
    create_args+=(--additional-flags "${additional# }")
  fi
  distrobox create "${create_args[@]}"
fi
sleep 1

run_in_box() { distrobox enter "$CONTAINER_NAME" -- bash -c "$1"; }

run_in_box '
  set -euo pipefail
  sudo dnf install -y https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-$(rpm -E %fedora).noarch.rpm
  sudo dnf update -y
'

run_in_box '
  set -euo pipefail
  sudo dnf install -y mpv libbluray \
    mesa-dri-drivers mesa-vulkan-drivers libva vulkan-loader \
    mesa-libGL mesa-libEGL libglvnd libglvnd-glx ffmpeg ffmpeg-libs \
    mesa-va-drivers-freeworld mesa-vulkan-drivers-freeworld
'

log "Installing MakeMKV..."
run_in_box '
  set -euo pipefail
  sudo dnf install -y expat-devel ffmpeg-devel qt5-qtbase-gui qt5-qtbase-devel zlib-devel openssl-devel make gcc gcc-c++ pkg-config libcurl-devel
  build=$(mktemp -d)
  trap "rm -rf \"$build\"" EXIT
  cd "$build"
  curl -fL -O "https://www.makemkv.com/download/makemkv-oss-'"$MAKEMKV_VER"'.tar.gz"
  curl -fL -O "https://www.makemkv.com/download/makemkv-bin-'"$MAKEMKV_VER"'.tar.gz"
  tar xf "makemkv-oss-'"$MAKEMKV_VER"'.tar.gz"
  cd "makemkv-oss-'"$MAKEMKV_VER"'"
  ./configure
  make -j$(nproc)
  sudo make install
  cd "$build"
  tar xf "makemkv-bin-'"$MAKEMKV_VER"'.tar.gz"
  cd "makemkv-bin-'"$MAKEMKV_VER"'"
  # The bin Makefile aborts on its EULA prompt, and this marker accepts it where piping yes does not.
  mkdir -p tmp
  echo accepted > tmp/eula_accepted
  make -j$(nproc)
  mkdir -p tmp && echo accepted > tmp/eula_accepted
  sudo make install
  echo "MakeMKV build complete."
  mkdir -p ~/.MakeMKV
  if [ ! -f ~/.MakeMKV/settings.conf ]; then
    echo "[app]" > ~/.MakeMKV/settings.conf
  fi
'
run_in_box '
  set -euo pipefail
  # Packaged libaacs/libbdplus would overwrite the symlinks on dnf update.
  for pkg in libaacs libbdplus; do
    if rpm -q "$pkg" >/dev/null; then sudo dnf remove -y "$pkg"; fi
  done
  LIBMMBD=$(find /usr -name "libmmbd.so.0*" 2>/dev/null | head -1)
  if [[ -z "$LIBMMBD" ]]; then
    echo "libmmbd not found after MakeMKV install" >&2
    exit 1
  fi
  sudo ln -sf "$LIBMMBD" /usr/lib64/libaacs.so.0
  sudo ln -sf "$LIBMMBD" /usr/lib64/libbdplus.so.0
'

settings="$HOME/.MakeMKV/settings.conf"
mkdir -p "$(dirname "$settings")"
has_key=false
if grep -q '^app_Key' "$settings" 2>/dev/null; then
  has_key=true
  log "MakeMKV key found."
fi
if [[ "$has_key" == "false" ]]; then
  log "No MakeMKV key in $settings. Get one from https://www.makemkv.com/forum2/viewtopic.php?f=5&t=1053"
  read -r -p "Paste key now (or Enter to skip): " key || true
  if [[ -n "$key" ]]; then
    echo "app_Key = \"$key\"" >> "$settings"
    log "Key saved."
  fi
fi

LAUNCHER_DIR="${HOME}/.local/bin"
LAUNCHER_PATH="${LAUNCHER_DIR}/play-bluray"
mkdir -p "$LAUNCHER_DIR"

cat > "$LAUNCHER_PATH" <<'LAUNCHER_EOF'
#!/bin/bash
CONTAINER="__CONTAINER_NAME__"
DEFAULT_DEVICE="/dev/sr0"

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ -n "$WAYLAND_DISPLAY" ]]; then
  export WAYLAND_DISPLAY
fi

have_device=false
have_url=false
for arg in "$@"; do
  if [[ "$arg" == --bluray-device || "$arg" == --bluray-device=* ]]; then
    have_device=true
  fi
  if [[ "$arg" == bd://* ]]; then
    have_url=true
  fi
done

# bd:// needs the device option before it, so the default device goes first.
mpv_args=()
if [[ "$have_device" == "false" ]]; then
  mpv_args+=("--bluray-device=$DEFAULT_DEVICE")
fi
mpv_args+=("$@")
if [[ "$have_url" == "false" ]]; then
  mpv_args+=("bd://")
fi

# mpv under gamescope is an X11 client and never sends Steam the D-Bus idle inhibit, so hold one for it.
python3 -c '
from gi.repository import Gio, GLib
Gio.bus_get_sync(Gio.BusType.SESSION).call_sync("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver",
    "org.freedesktop.ScreenSaver", "Inhibit", GLib.Variant("(ss)", ("play-bluray", "Playing Blu-ray")),
    None, Gio.DBusCallFlags.NONE, -1, None)
GLib.MainLoop().run()' 2>/dev/null &
inhibit_pid=$!

# bd:// counts as local so mpv's cache is off: force it on with a big read-ahead and rebuffer on underrun.
distrobox enter "$CONTAINER" -- mpv \
  --vo=gpu-next \
  --hwdec=auto \
  --gpu-context=auto \
  --quiet \
  --audio-device=auto \
  --force-window=immediate \
  --fs \
  --cache=yes \
  --demuxer-max-bytes=1GiB \
  --demuxer-max-back-bytes=256MiB \
  --demuxer-readahead-secs=300 \
  --cache-pause=yes \
  --cache-pause-wait=3 \
  --cache-pause-initial=yes \
  "${mpv_args[@]}"
status=$?
kill "$inhibit_pid" 2>/dev/null

# libmmbd's helper outlives an mpv that dies uncleanly and keeps the drive busy.
for pid in $(pgrep -u "$(id -u)" -f 'makemkvcon guiserver'); do
  parent=$(ps -o comm= -p $(ps -o ppid= -p "$pid"))
  if [[ "$parent" != mpv && "$parent" != makemkv ]]; then
    kill "$pid"
  fi
done
exit $status
LAUNCHER_EOF

sed -i "s|__CONTAINER_NAME__|$CONTAINER_NAME|g" "$LAUNCHER_PATH"
chmod +x "$LAUNCHER_PATH"

log "Setup complete."
cat <<EOF
Container: ${CONTAINER_NAME} (image: $IMAGE)
Backend: MakeMKV (libmmbd)

Enter: distrobox enter $CONTAINER_NAME
Play:  play-bluray                              # defaults to --bluray-device=/dev/sr0 bd://
       play-bluray --bluray-device=/dev/sr1 bd://   # override device/URL, extra args pass to mpv

Re-run with flags to update. --force-recreate for clean slate.
EOF
log "Done."
