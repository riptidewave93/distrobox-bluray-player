#!/bin/bash
#
# Blu-ray player setup (distrobox + mpv + MakeMKV libmmbd).
# No base OS changes.

set -euo pipefail

# Defaults
CONTAINER_NAME="bluray-player"
IMAGE="registry.fedoraproject.org/fedora-toolbox:44"
FORCE_RECREATE=false
MAKEMKV_VER="2.0.0" # Update as needed from https://www.makemkv.com/download/ or forum

# Helpers
print_help() {
  cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --container-name NAME   (default: $CONTAINER_NAME)
  --image IMAGE           (default: $IMAGE)
  --force-recreate        Nuke container
  --help

Re-run is safe/idempotent. Checks ~/.MakeMKV/settings.conf for key.
EOF
}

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

check_makemkv_key() {
  local settings="$HOME/.MakeMKV/settings.conf"
  mkdir -p "$(dirname "$settings")"

  if [[ -f "$settings" ]] && grep -q '^app_Key' "$settings" 2>/dev/null; then
    log "MakeMKV key found."
    return
  fi
  log "No MakeMKV key in $settings. Get one from https://www.makemkv.com/forum2/viewtopic.php?f=5&t=1053"
  read -r -p "Paste key now (or Enter to skip): " key || true
  if [[ -n "$key" ]]; then
    echo "app_Key = \"$key\"" >> "$settings"
    log "Key saved."
  fi
}

# Arg parsing
while [[ $# -gt 0 ]]; do
  case "$1" in
    --container-name)
      CONTAINER_NAME="$2"
      shift 2
      ;;
    --image)
      IMAGE="$2"
      shift 2
      ;;
    --force-recreate)
      FORCE_RECREATE=true
      shift
      ;;
    --help|-h)
      print_help
      exit 0
      ;;
    *)
      die "Unknown argument: $1. Use --help for usage."
      ;;
  esac
done

# Prereqs
command_exists distrobox || die "distrobox required"
command_exists podman || command_exists docker || die "podman/docker required"

# Device detection
detect_devices() {
  local devices=""
  shopt -s nullglob
  for dev in /dev/sr* /dev/sg*; do [[ -e "$dev" ]] && devices+=" --device $dev"; done
  [[ -d /dev/dri ]] && devices+=" --device /dev/dri"      # AMD/Intel
  for dev in /dev/nvidia*; do [[ -e "$dev" ]] && devices+=" --device $dev"; done  # NVIDIA (script also adds --nvidia)
  shopt -u nullglob
  echo "$devices"
}

DEVICES=$(detect_devices)
[[ -z "$DEVICES" ]] && log "WARNING: no optical or GPU devices found"

# Warn only on real access failure (-r/-w honors logind ACLs, not bare group
# membership). Check /dev/sr* only; its optical sg sibling shares the same access.
check_device_access() {
  local groups="" dev g
  shopt -s nullglob
  for dev in /dev/sr*; do
    [[ -e "$dev" && ! ( -r "$dev" && -w "$dev" ) ]] || continue
    g=$(stat -c '%G' "$dev")
    [[ " $groups " == *" $g "* ]] || groups+=" $g"
  done
  shopt -u nullglob
  groups="${groups# }"
  [[ -z "$groups" ]] && return 0
  log "WARNING: no access to optical device(s); add your user to group(s): $groups"
  log "  sudo usermod -aG ${groups// /,} $USER   # then log out and back in"
}
check_device_access

GUI_FLAGS=""
if [[ -d /dev/dri ]]; then
  GUI_FLAGS=" --group-add video"  # helps dri access for video decode/render on AMD/Intel
fi

# Container
container_exists() {
  distrobox list --no-color 2>/dev/null | grep -q "$CONTAINER_NAME"
}

if [[ "$FORCE_RECREATE" == "true" ]] && container_exists; then
  distrobox stop "$CONTAINER_NAME" --yes 2>/dev/null || true
  distrobox rm -f "$CONTAINER_NAME" || true
fi

if ! container_exists; then
  # distrobox already shares the Wayland/X11 sockets and /run/user/$UID; don't
  # re-mount them or podman errors with "duplicate mount destination".
  create_args=(--image "$IMAGE" --name "$CONTAINER_NAME" --yes)
  [[ -e /dev/nvidia0 ]] && create_args=(--nvidia "${create_args[@]}")
  additional="${DEVICES}${GUI_FLAGS}"
  [[ -n "${additional// }" ]] && create_args+=(--additional-flags "${additional# }")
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
  mkdir -p ~/makemkv-build && cd ~/makemkv-build
  rm -rf makemkv-oss-* makemkv-bin-*
  curl -fL -O "https://www.makemkv.com/download/makemkv-oss-'"$MAKEMKV_VER"'.tar.gz"
  curl -fL -O "https://www.makemkv.com/download/makemkv-bin-'"$MAKEMKV_VER"'.tar.gz"
  tar xf "makemkv-oss-'"$MAKEMKV_VER"'.tar.gz"
  cd "makemkv-oss-'"$MAKEMKV_VER"'"
  ./configure
  make -j$(nproc)
  sudo make install
  cd ~/makemkv-build
  tar xf "makemkv-bin-'"$MAKEMKV_VER"'.tar.gz"
  cd "makemkv-bin-'"$MAKEMKV_VER"'"
  # The bin Makefile aborts on an interactive EULA prompt; pre-creating its
  # marker accepts it non-interactively (reliable where piping yes is not).
  mkdir -p tmp
  echo accepted > tmp/eula_accepted
  make -j$(nproc)
  mkdir -p tmp && echo accepted > tmp/eula_accepted
  sudo make install
  echo "MakeMKV build complete."
  mkdir -p ~/.MakeMKV
  [ -f ~/.MakeMKV/settings.conf ] || echo "[app]" > ~/.MakeMKV/settings.conf
'
run_in_box '
  set -euo pipefail
  # Packaged libaacs/libbdplus would overwrite the symlinks on dnf update.
  for pkg in libaacs libbdplus; do
    if rpm -q "$pkg" >/dev/null; then sudo dnf remove -y "$pkg"; fi
  done
  LIBMMBD=$(find /usr -name "libmmbd.so.0*" 2>/dev/null | head -1)
  [[ -n "$LIBMMBD" ]] || { echo "libmmbd not found after MakeMKV install" >&2; exit 1; }
  sudo ln -sf "$LIBMMBD" /usr/lib64/libaacs.so.0
  sudo ln -sf "$LIBMMBD" /usr/lib64/libbdplus.so.0
'
check_makemkv_key

# Launcher
LAUNCHER_DIR="${HOME}/.local/bin"
LAUNCHER_PATH="${LAUNCHER_DIR}/play-bluray"
mkdir -p "$LAUNCHER_DIR"

cat > "$LAUNCHER_PATH" <<'LAUNCHER_EOF'
#!/bin/bash
CONTAINER="__CONTAINER_NAME__"
DEFAULT_DEVICE="/dev/sr0"

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
[[ -n "$WAYLAND_DISPLAY" ]] && export WAYLAND_DISPLAY

# Default --bluray-device=DEV and a bd:// URL if the user omits; pass
# everything else straight through to mpv. The default device is prepended
# so it always precedes the URL, which bd:// requires.
have_device=false
have_url=false
passthrough=()
for arg in "$@"; do
  case "$arg" in
    --bluray-device=*|--bluray-device) have_device=true ;;
    bd://*) have_url=true ;;
  esac
  passthrough+=("$arg")
done

mpv_args=()
$have_device || mpv_args+=("--bluray-device=$DEFAULT_DEVICE")
mpv_args+=("${passthrough[@]}")
$have_url || mpv_args+=("bd://")

# Cache/buffer flags absorb optical-read slowdowns: bd:// is treated as local
# so the cache is off by default. Force it on with a large read-ahead buffer,
# and if it still underruns, pause and rebuild a cushion instead of stuttering.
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

# libmmbd's helper outlives an mpv that dies uncleanly and keeps the drive busy.
for pid in $(pgrep -u "$(id -u)" -f 'makemkvcon guiserver'); do
  parent=$(ps -o comm= -p $(ps -o ppid= -p "$pid"))
  [[ "$parent" == mpv || "$parent" == makemkv ]] || kill "$pid"
done
exit $status
LAUNCHER_EOF

sed -i "s|__CONTAINER_NAME__|$CONTAINER_NAME|g" "$LAUNCHER_PATH"
chmod +x "$LAUNCHER_PATH"

log "Setup complete!"
cat <<EOF
Container: ${CONTAINER_NAME} (image: $IMAGE)
Backend: MakeMKV (libmmbd)

Enter: distrobox enter $CONTAINER_NAME
Play:  play-bluray                              # defaults to --bluray-device=/dev/sr0 bd://
       play-bluray --bluray-device=/dev/sr1 bd://   # override device/URL; extra args pass to mpv

Re-run with flags to update. --force-recreate for clean slate.
EOF
log "Done."
