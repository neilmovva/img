#!/usr/bin/env bash
# Run an arbitrary image as a tailnet fleet node on a bare host.
# Works with rootless podman or docker; no sudo, no inbound ports needed.
#
# Usage:
#   ./podman-run.sh IMAGE [command...]
#
# Examples:
#   ./podman-run.sh docker.io/rocm/pytorch:latest
#   TS_HOSTNAME=trainbox ./podman-run.sh docker.io/library/ubuntu:24.04
#
# Knobs (env):
#   ENGINE            podman|docker         (auto-detected)
#   BUNDLE_IMAGE      fleet-join bundle image (default ghcr.io/neilmovva/img:latest)
#   BUNDLE_DIR        where to materialize the bundle (default ~/.cache/fleet-join/bundle)
#   TS_AUTHKEY        tailscale auth key, or:
#   TS_AUTHKEY_FILE   file containing it (default ~/.config/fleet-join/authkey, chmod 600)
#   TS_HOSTNAME       stable node name (default: auto <prefix>-<gpulabel>-<random>)
#   TS_HOSTNAME_PREFIX  name prefix (default fleet)
#   SCRATCH_HOST_DIR  host dir to mount at /scratch (default: skipped if unset)
#   WORKSPACE_DIR     host dir to mount at /workspace (default $PWD)
#   NAME              container name (default fleet-<random>)
#   FOREGROUND=true   run attached instead of detached
set -euo pipefail

IMAGE="${1:?usage: podman-run.sh IMAGE [command...]}"
shift || true

if [[ -n "${ENGINE:-}" ]]; then
  :
elif command -v podman >/dev/null 2>&1; then
  ENGINE=podman
elif command -v docker >/dev/null 2>&1; then
  ENGINE=docker
else
  echo "ERROR: neither podman nor docker found." >&2
  exit 1
fi

BUNDLE_IMAGE="${BUNDLE_IMAGE:-ghcr.io/neilmovva/img:latest}"
BUNDLE_DIR="${BUNDLE_DIR:-$HOME/.cache/fleet-join/bundle}"

# --- materialize the bundle (static tailscale binaries + bootstrap.sh) ---
if [[ ! -x "$BUNDLE_DIR/bootstrap.sh" || ! -x "$BUNDLE_DIR/bin/tailscaled" ]]; then
  echo "Materializing fleet-join bundle into $BUNDLE_DIR ..."
  mkdir -p "$BUNDLE_DIR"
  "$ENGINE" run --rm -v "$BUNDLE_DIR:/out" -e FLEET_OUT=/out "$BUNDLE_IMAGE"
fi
# The bind-mount source must be traversable by the container's mapped uids
# (rootless userns), and the bundle holds no secrets — make it world-readable.
chmod -R a+rX "$BUNDLE_DIR" 2>/dev/null || true

# --- auth key ---
# Read the key here (as the real user) and hand it over via env: a 600
# keyfile bind-mount is unreadable by the container's userns-mapped root
# under rootless podman, and the bootstrap unsets/scrubs the env immediately.
if [[ -z "${TS_AUTHKEY:-}" ]]; then
  KEYFILE="${TS_AUTHKEY_FILE:-$HOME/.config/fleet-join/authkey}"
  if [[ ! -r "$KEYFILE" ]]; then
    echo "ERROR: no TS_AUTHKEY set and no key file at $KEYFILE" >&2
    echo "Create one (ephemeral+reusable+tagged key recommended):" >&2
    echo "  mkdir -p ~/.config/fleet-join && (umask 077; echo tskey-auth-... > ~/.config/fleet-join/authkey)" >&2
    exit 1
  fi
  TS_AUTHKEY="$(head -n1 "$KEYFILE" | tr -d '[:space:]')"
fi
KEY_MOUNT_ARGS=(-e "TS_AUTHKEY=$TS_AUTHKEY")

# --- GPU passthrough (auto-detect) ---
GPU_ARGS=()
HAVE_GPU=false
if [[ -e /dev/kfd ]]; then
  GPU_ARGS+=(--device=/dev/kfd)
  HAVE_GPU=true
fi
if [[ -e /dev/dri ]]; then
  GPU_ARGS+=(--device=/dev/dri)
fi
if command -v nvidia-smi >/dev/null 2>&1 && [[ -e /dev/nvidiactl ]]; then
  HAVE_GPU=true
  if [[ "$ENGINE" == *podman* ]]; then
    GPU_ARGS+=(--device nvidia.com/gpu=all)   # requires nvidia CDI spec
  else
    GPU_ARGS+=(--gpus all)
  fi
fi

# --- rootless-friendly user/group mapping ---
USERNS_ARGS=(--user 0:0)
if [[ "$ENGINE" == *podman* ]]; then
  # Map the host user to uid 1000 (the in-container login user) so bind-mounted
  # files stay mutually writable, and keep supplementary groups for /dev access.
  USERNS_ARGS=(--userns "keep-id:uid=1000,gid=1000" --user 0:0 --group-add keep-groups)
fi

PERF_ARGS=(--shm-size=16g)
$HAVE_GPU && PERF_ARGS=(--ipc=host --cap-add=SYS_PTRACE --security-opt seccomp=unconfined --security-opt label=disable)

MOUNT_ARGS=(-v "$BUNDLE_DIR:/fleet:ro" -v "${WORKSPACE_DIR:-$PWD}:/workspace")
if [[ -n "${SCRATCH_HOST_DIR:-}" ]]; then
  mkdir -p "$SCRATCH_HOST_DIR"
  MOUNT_ARGS+=(-v "$SCRATCH_HOST_DIR:/scratch")
fi

ENV_ARGS=()
for var in TS_HOSTNAME TS_HOSTNAME_PREFIX TS_EXTRA_ARGS LOGIN_USER RUN_MAIN_AS_LOGIN_USER; do
  [[ -n "${!var:-}" ]] && ENV_ARGS+=(-e "$var=${!var}")
done

NAME="${NAME:-fleet-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')}"
MODE_ARGS=(-d)
[[ "${FOREGROUND:-false}" == "true" ]] && MODE_ARGS=(--rm -it)

set -x
exec "$ENGINE" run \
  "${MODE_ARGS[@]}" \
  --name "$NAME" \
  --entrypoint /fleet/bootstrap.sh \
  "${USERNS_ARGS[@]}" \
  "${GPU_ARGS[@]}" \
  "${PERF_ARGS[@]}" \
  "${MOUNT_ARGS[@]}" \
  "${KEY_MOUNT_ARGS[@]}" \
  "${ENV_ARGS[@]}" \
  "$IMAGE" \
  "$@"
