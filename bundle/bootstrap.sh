#!/usr/bin/env bash
# fleet-join bootstrap
#
# Joins the running container to a tailnet with Tailscale SSH enabled, then
# runs the workload command (default: sleep infinity). Anyone allowed by the
# tailnet SSH policy can then `ssh <login-user>@<node-name>` straight into
# this container's filesystem and environment.
#
# Design constraints — assume almost nothing about the host:
#   - rootless container engines are fine: no NET_ADMIN, no /dev/net/tun,
#     no sudo on the host. tailscaled runs in userspace-networking mode.
#   - no inbound connectivity needed: with UDP blocked, DERP relays carry
#     everything over outbound 443.
#   - run as uid 0 *inside* the container (rootless user remapping outside is
#     fine). Non-root degrades gracefully: the node joins the tailnet but
#     Tailscale SSH cannot serve (it needs in-container root to switch users).
#   - the workload image is arbitrary; only bash + coreutils are assumed.
#     tailscale/tailscaled are static binaries bundled next to this script.
#
# Hard-won notes (see machine-bootstrap/LEARNINGS.md):
#   - --statedir is REQUIRED even with --state=mem:. Without it tailscaled
#     logs "no var root for ssh keys" once and then Tailscale SSH silently
#     never serves: TCP connects, no SSH banner, RunSSH:true looks healthy.
#   - Tailscale SSH sessions do not inherit container image ENV; we snapshot
#     the entrypoint environment into profile.d + a .bashrc line-1 hook.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PATH="${SCRIPT_DIR}/bin:${PATH}"

# ---------------------------------------------------------------- config ---
TS_SOCKET="${TS_SOCKET:-/tmp/tailscaled.sock}"
TS_STATE="${TS_STATE:-mem:}"
TS_STATE_DIR="${TS_STATE_DIR:-/tmp/tailscaled-state}"
TS_ACCEPT_DNS="${TS_ACCEPT_DNS:-false}"
TS_SOCKS_PORT="${TS_SOCKS_PORT:-1055}"
TS_EXTRA_ARGS="${TS_EXTRA_ARGS:-}"
TS_TAILSCALED_EXTRA_ARGS="${TS_TAILSCALED_EXTRA_ARGS:-}"
TS_HOSTNAME_PREFIX="${TS_HOSTNAME_PREFIX:-fleet}"
TS_AUTHKEY_FILE="${TS_AUTHKEY_FILE:-}"

LOGIN_USER="${LOGIN_USER:-sr}"
LOGIN_UID="${LOGIN_UID:-1000}"
LOGIN_GID="${LOGIN_GID:-1000}"
RUN_MAIN_AS_LOGIN_USER="${RUN_MAIN_AS_LOGIN_USER:-true}"

log() { printf '%s\n' "$*" >&2; }

# ------------------------------------------------------------- hostname ---
slugify() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//; s/-+/-/g'
}

random_suffix() {
  od -An -N4 -tx1 /dev/urandom | tr -d ' \n' | cut -c1-6
}

sanitize_tailscale_hostname() {
  local clean
  clean="$(slugify "$1")"
  clean="${clean:0:63}"
  clean="$(printf '%s' "$clean" | sed -E 's/^-+//; s/-+$//')"
  [[ -n "$clean" ]] || clean="${TS_HOSTNAME_PREFIX}-node-$(random_suffix)"
  printf '%s\n' "$clean"
}

# AMD GPU names: sysfs works even when no ROCm userland is installed in the
# image, so an arbitrary stock image still gets a correct hardware label.
read_amd_gpu_names() {
  local path name
  for path in /sys/class/drm/card[0-9]*/device/product_name; do
    [[ -r "$path" ]] || continue
    name="$(tr -d '\000' < "$path" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' || true)"
    [[ -n "$name" && "$name" != "N/A" ]] && printf '%s\n' "$name"
  done
  if command -v rocm-smi >/dev/null 2>&1; then
    rocm-smi --showproductname 2>/dev/null \
      | sed -nE 's/^GPU\[[0-9]+\].*(Card series|Product Name|Marketing Name)[[:space:]]*:[[:space:]]*//Ip' || true
  fi
}

read_nvidia_gpu_names() {
  command -v nvidia-smi >/dev/null 2>&1 || return 0
  nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null || true
}

gpu_model_token() {
  # Extract a short model token from a marketing name, e.g.
  # "AMD Instinct MI355X" -> mi355x, "NVIDIA H200 141GB" -> h200,
  # "NVIDIA GeForce RTX 4090" -> rtx4090. Falls back to a slug.
  local name="$1" token
  token="$(printf '%s' "$name" | grep -oiE \
    'MI[0-9]+[AX]*|GFX[0-9A-F]+|W[0-9]{4}|RX ?[0-9]{4} ?(XTX|XT)?|GB[0-9]{3}|B[0-9]{3}|H[0-9]{3}|A[0-9]{2,3}|L40S|L4|T4|V100|RTX ?[0-9]{4}( Ti)?|GAUDI ?[0-9]?' \
    | head -n1 | tr -d ' ' || true)"
  if [[ -n "$token" ]]; then
    if printf '%s' "$name" | grep -qiE 'rtx' && ! printf '%s' "$token" | grep -qiE '^rtx'; then
      token="rtx${token}"
    fi
    slugify "$token" | tr -d '-'
  else
    slugify "$name" | cut -c1-16
  fi
}

detect_gpu_label() {
  local -a gpus=()
  mapfile -t gpus < <({ read_amd_gpu_names; read_nvidia_gpu_names; } | sed '/^$/d' | head -64)

  local count="${#gpus[@]}"
  if [[ "$count" -eq 0 ]]; then
    echo "nogpu"
    return
  fi

  local first token
  first="$(gpu_model_token "${gpus[0]}")"
  local mixed=0 gpu
  for gpu in "${gpus[@]}"; do
    token="$(gpu_model_token "$gpu")"
    [[ "$token" == "$first" ]] || { mixed=1; break; }
  done

  if [[ "$mixed" -eq 1 ]]; then
    echo "mixed-x${count}"
  else
    echo "${first}x${count}"
  fi
}

generate_tailscale_hostname() {
  if [[ -n "${TS_HOSTNAME:-}" ]]; then
    sanitize_tailscale_hostname "$TS_HOSTNAME"
    return
  fi
  local label rand base
  label="$(detect_gpu_label)"
  rand="$(random_suffix)"
  base="$(sanitize_tailscale_hostname "${TS_HOSTNAME_PREFIX}-${label}")"
  base="${base:0:$((63 - 1 - ${#rand}))}"
  sanitize_tailscale_hostname "${base}-${rand}"
}

# ------------------------------------------------------------ login user ---
IS_ROOT=false
[[ "$(id -u)" == "0" ]] && IS_ROOT=true

ensure_login_user() {
  $IS_ROOT || return 0

  if ! id "$LOGIN_USER" >/dev/null 2>&1; then
    if getent passwd "$LOGIN_UID" >/dev/null 2>&1; then
      # Stock images often ship a uid-1000 user (e.g. "ubuntu"). Rename it so
      # the login user keeps uid LOGIN_UID — that uid is what rootless
      # keep-id maps the host user onto, so bind mounts stay writable.
      local old_user
      old_user="$(getent passwd "$LOGIN_UID" | cut -d: -f1)"
      usermod --login "$LOGIN_USER" --shell /bin/bash "$old_user"
      usermod --home "/home/$LOGIN_USER" --move-home "$LOGIN_USER" 2>/dev/null || true
    else
      getent group "$LOGIN_GID" >/dev/null 2>&1 || groupadd -g "$LOGIN_GID" "$LOGIN_USER"
      useradd -m -u "$LOGIN_UID" -g "$LOGIN_GID" -s /bin/bash "$LOGIN_USER"
    fi
  fi
  passwd -l "$LOGIN_USER" >/dev/null 2>&1 || true
  mkdir -p "/home/$LOGIN_USER"
  chown "$LOGIN_USER:$(id -gn "$LOGIN_USER")" "/home/$LOGIN_USER"
}

ensure_device_access() {
  # Add the login user to whatever groups own the GPU device nodes so
  # /dev/kfd and /dev/dri/* (AMD) or /dev/nvidia* work without fuss.
  $IS_ROOT || return 0
  local path gid group_name
  local -A seen=()
  for path in /dev/kfd /dev/dri/renderD* /dev/dri/card* /dev/nvidia*; do
    [[ -e "$path" ]] || continue
    gid="$(stat -c '%g' "$path" 2>/dev/null || true)"
    [[ -n "$gid" && -z "${seen[$gid]:-}" ]] || continue
    seen[$gid]=1
    getent group "$gid" >/dev/null 2>&1 || groupadd -g "$gid" "devgrp${gid}" 2>/dev/null || true
    group_name="$(getent group "$gid" | cut -d: -f1 || true)"
    [[ -n "$group_name" ]] && usermod -aG "$group_name" "$LOGIN_USER" 2>/dev/null || true
  done
}

# ------------------------------------------------- SSH session environment ---
snapshot_env_for_ssh() {
  # Tailscale SSH sessions start from a default PATH and do not inherit the
  # image ENV (conda/venv/CUDA/ROCm paths, etc). Snapshot this entrypoint's
  # entire environment (minus secrets and session-specific vars) so SSH
  # sessions see exactly what the workload sees.
  local out hook_rc
  if $IS_ROOT; then
    out="/etc/profile.d/00-fleet-container-env.sh"
    hook_rc="/home/$LOGIN_USER/.bashrc"
  else
    out="$HOME/.fleet-container-env.sh"
    hook_rc="$HOME/.bashrc"
  fi

  {
    echo "# Generated by fleet-join bootstrap: container ENV snapshot."
    local name value
    while IFS='=' read -r -d '' name value; do
      [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
      case "$name" in
        TS_AUTHKEY*|HOME|USER|LOGNAME|SHLVL|PWD|OLDPWD|_|HOSTNAME|TERM|SHELL|SSH_*) continue ;;
      esac
      printf 'export %s=%q\n' "$name" "$value"
    done < <(env -0)
  } > "$out"

  # bash sources ~/.bashrc for `ssh host cmd` (remote non-login shells on
  # Debian/Ubuntu) but returns early for non-interactive shells, so the hook
  # must be on line 1 — before the interactivity guard.
  touch "$hook_rc"
  if ! grep -q "$(basename "$out")" "$hook_rc"; then
    sed -i "1i [ -r $out ] && . $out" "$hook_rc"
  fi
  if $IS_ROOT; then
    chown "$LOGIN_USER:$(id -gn "$LOGIN_USER")" "$hook_rc" 2>/dev/null || true
  fi
}

# ------------------------------------------------------------------ main ---
# Resolve the auth key: TS_AUTHKEY env wins, else TS_AUTHKEY_FILE.
if [[ -z "${TS_AUTHKEY:-}" && -n "$TS_AUTHKEY_FILE" && -r "$TS_AUTHKEY_FILE" ]]; then
  TS_AUTHKEY="$(head -n1 "$TS_AUTHKEY_FILE" | tr -d '[:space:]')"
fi
: "${TS_AUTHKEY:?Set TS_AUTHKEY or TS_AUTHKEY_FILE to a tailscale auth key (ideally ephemeral+reusable+tagged)}"

AUTHKEY_FILE="$(mktemp /tmp/fleet-authkey.XXXXXX)"
printf '%s\n' "$TS_AUTHKEY" > "$AUTHKEY_FILE"
chmod 600 "$AUTHKEY_FILE"
unset TS_AUTHKEY

ensure_login_user
ensure_device_access
snapshot_env_for_ssh

TS_HOSTNAME="$(generate_tailscale_hostname)"
export TS_HOSTNAME
log "fleet-join: tailnet hostname: $TS_HOSTNAME"

if ! $IS_ROOT; then
  log "WARNING: not running as in-container root (uid $(id -u))."
  log "WARNING: the node will join the tailnet, but Tailscale SSH cannot serve without root."
fi

cleanup() {
  set +e
  [[ -n "${MAIN_PID:-}" ]] && { kill "$MAIN_PID" 2>/dev/null; wait "$MAIN_PID" 2>/dev/null; }
  [[ -S "$TS_SOCKET" ]] && tailscale --socket="$TS_SOCKET" logout >/dev/null 2>&1
  [[ -n "${TS_PID:-}" ]] && { kill "$TS_PID" 2>/dev/null; wait "$TS_PID" 2>/dev/null; }
  rm -f "$AUTHKEY_FILE"
}
trap cleanup EXIT INT TERM

mkdir -p "$TS_STATE_DIR"
chmod 700 "$TS_STATE_DIR"

# shellcheck disable=SC2206
TS_DAEMON_ARGS=($TS_TAILSCALED_EXTRA_ARGS)
tailscaled \
  --tun=userspace-networking \
  --state="$TS_STATE" \
  --statedir="$TS_STATE_DIR" \
  --socket="$TS_SOCKET" \
  --socks5-server="127.0.0.1:${TS_SOCKS_PORT}" \
  --outbound-http-proxy-listen="127.0.0.1:${TS_SOCKS_PORT}" \
  ${TS_DAEMON_ARGS[@]+"${TS_DAEMON_ARGS[@]}"} \
  > /tmp/tailscaled.log 2>&1 &
TS_PID=$!

for _ in $(seq 1 120); do
  [[ -S "$TS_SOCKET" ]] && break
  sleep 0.25
done
if [[ ! -S "$TS_SOCKET" ]]; then
  log "ERROR: tailscaled socket did not appear."
  cat /tmp/tailscaled.log >&2 || true
  exit 1
fi

# shellcheck disable=SC2206
TS_UP_ARGS=($TS_EXTRA_ARGS)
tailscale --socket="$TS_SOCKET" up \
  --auth-key="file:$AUTHKEY_FILE" \
  --hostname="$TS_HOSTNAME" \
  --accept-dns="$TS_ACCEPT_DNS" \
  --ssh \
  --reset \
  ${TS_UP_ARGS[@]+"${TS_UP_ARGS[@]}"}

if $IS_ROOT; then
  if grep -qi 'no var root for ssh keys' /tmp/tailscaled.log; then
    log "ERROR: tailscaled has no var root for SSH host keys; Tailscale SSH will not serve."
    log "Ensure tailscaled is started with --statedir."
    exit 1
  fi
  SSH_KEYS_OK=false
  for _ in $(seq 1 20); do
    if compgen -G "$TS_STATE_DIR/ssh/ssh_host_*_key" >/dev/null || \
       compgen -G "$TS_STATE_DIR/ssh_host_*_key" >/dev/null || \
       tailscale --socket="$TS_SOCKET" debug hostinfo 2>/dev/null | grep -qi 'sshHostKeys'; then
      SSH_KEYS_OK=true
      break
    fi
    sleep 1
  done
  if [[ "$SSH_KEYS_OK" != "true" ]]; then
    log "WARNING: could not positively confirm SSH host keys; inbound SSH may not work."
    grep -i ssh /tmp/tailscaled.log >&2 || true
  fi
fi

TS_IP=""
for _ in $(seq 1 60); do
  TS_IP="$(tailscale --socket="$TS_SOCKET" ip -4 2>/dev/null | head -n1 || true)"
  [[ -n "$TS_IP" ]] && break
  sleep 0.5
done
if [[ -z "$TS_IP" ]]; then
  log "ERROR: tailscale did not report an IPv4 address."
  tailscale --socket="$TS_SOCKET" status >&2 || true
  cat /tmp/tailscaled.log >&2 || true
  exit 1
fi

SSH_TARGET_USER="$LOGIN_USER"
$IS_ROOT || SSH_TARGET_USER="$(id -un)"

cat <<EOF_READY

fleet-join: node is ready.

  ssh ${SSH_TARGET_USER}@${TS_HOSTNAME}     (or ssh ${SSH_TARGET_USER}@${TS_IP})

  Tailscale IP:   $TS_IP
  Tailscale name: $TS_HOSTNAME
  GPU label:      $(detect_gpu_label)
  Scratch:        $([[ -d /scratch ]] && echo "/scratch" || echo "<none>")
  In-container root: $IS_ROOT (Tailscale SSH requires it)
  tailscaled log: /tmp/tailscaled.log

EOF_READY

# ------------------------------------------------------------- workload ---
if [[ "$#" -eq 0 ]]; then
  set -- sleep infinity
fi

if $IS_ROOT && [[ "$RUN_MAIN_AS_LOGIN_USER" == "true" ]]; then
  if command -v runuser >/dev/null 2>&1; then
    runuser --preserve-environment -u "$LOGIN_USER" -- \
      env HOME="/home/$LOGIN_USER" USER="$LOGIN_USER" LOGNAME="$LOGIN_USER" "$@" &
  elif command -v setpriv >/dev/null 2>&1; then
    setpriv --reuid="$LOGIN_USER" --regid="$LOGIN_GID" --init-groups \
      env HOME="/home/$LOGIN_USER" USER="$LOGIN_USER" LOGNAME="$LOGIN_USER" "$@" &
  else
    log "WARNING: neither runuser nor setpriv found; running workload as root."
    "$@" &
  fi
else
  "$@" &
fi
MAIN_PID=$!

while true; do
  if ! kill -0 "$TS_PID" 2>/dev/null; then
    log "ERROR: tailscaled exited."
    cat /tmp/tailscaled.log >&2 || true
    exit 1
  fi
  if ! kill -0 "$MAIN_PID" 2>/dev/null; then
    wait "$MAIN_PID"
    exit $?
  fi
  sleep 2
done
