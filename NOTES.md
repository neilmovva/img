# NOTES — hard-won debugging knowledge

Read this before changing anything about how Tailscale SSH is brought up. Each
item below cost real time to diagnose.

## 1. Tailscale SSH silently doesn't serve without `--statedir` (the big one)

With `--state=mem:` and no `--statedir`, `tailscaled` logs exactly one warning:

    warning: unable to get SSH host keys, SSH will appear as disabled for this node: no var root for ssh keys

…and then *everything else looks healthy*: `tailscale up --ssh` succeeds,
`RunSSH: true` in prefs, the node gets an IP, `tailscale ping` pongs. But
inbound SSH hangs: TCP connects (netstack accepts), **no SSH banner ever
arrives**, client times out "during banner exchange".

Fix: pass `--statedir=<dir>` (the bundle uses `/tmp/tailscaled-state`). Host
keys are generated eagerly at `up` time under `<statedir>/ssh/ssh_host_*_key`.

Diagnosis tells:
- A node actually serving Tailscale SSH advertises `sshHostKeys` in **peers'**
  `tailscale status --json` — it does **not** appear in the node's *own* self
  status (that produced a false-negative health check; check
  `tailscale debug hostinfo` or the statedir key files locally instead).
- `tailscale ping` only proves the disco layer. `tailscale ping --tsmp` /
  `--icmp` prove the WireGuard data path. Only a real TCP connect proves
  netstack is forwarding. Walk down that ladder when SSH hangs.
- SSH to a known-good node as a control test isolates tailnet-ACL problems
  from node-local ones (e.g. "tailscale: failed to look up local user" means
  ACL + server are fine, the login user is just missing).

## 2. Tailscale SSH sessions do not inherit the container image ENV

A workload image sets `PATH`/`LD_LIBRARY_PATH`/venv vars via image `ENV`, but
`tailscaled` spawns SSH session shells with a default `PATH` — so `python`
resolved to system python and `import torch` failed. Fix: snapshot the
entrypoint's full environment into a `profile.d` file and source it from
**line 1** of the login user's `.bashrc` — *before* the interactive
early-return, so `ssh host cmd` (non-interactive) shells get it too.

## 3. Rootless-podman bind-mount gotchas

- A bind-mount **source path must be traversable by the container's
  userns-mapped uids**, not just by you. Mounting anything under `~/.cache`
  (700) or `~/.config` (700) fails with `crun: error stat'ing file ...
  Permission denied`. Bundle dirs need `chmod -R a+rX`; they hold no secrets.
- Corollary: you **cannot bind-mount a `chmod 600` secret file** into a
  rootless container — the mapped root can't read it. Hand secrets over via env
  from the launcher (which runs as the real user) and have the entrypoint
  unset/scrub them immediately.
- Stock images often ship a uid-1000 user (e.g. `ubuntu:24.04` → `ubuntu`).
  Since `keep-id` maps the host user onto uid 1000, the bootstrap must
  *rename* that user to the login user rather than `useradd -u 1000` (which
  fails with "uid already in use").

## 4. Other runtime gotchas

- `--ipc=host` and `--shm-size` are mutually exclusive in podman ("cannot set
  shmsize when running in the host IPC Namespace"). With `--ipc=host` you get
  the host's `/dev/shm` anyway, so just drop `--shm-size` in that mode.
- GPU device access: `/dev/kfd` and `/dev/dri/renderD*` are typically world-rw,
  but `card*` are `root:video`. The bootstrap adds the login user to whatever
  groups own the device nodes (`video`, `render`, NVIDIA equivalents) so GPU
  access works without privileges.
- AMD GPU model detection works from `/sys/class/drm/card*/device/product_name`
  even when the image has no ROCm userland at all — so a stock base image still
  gets a correct hardware label in its node name.

## 5. Lifecycle / security

- Use **ephemeral + reusable + pre-approved + tagged** auth keys. Ephemeral
  means a killed/preempted container auto-removes from the tailnet; without it,
  every dead container leaves a stale offline machine (the entrypoint's
  `tailscale logout` cleanup only runs on *graceful* exit, and SIGKILL isn't
  graceful).
- For long-lived / preemptible workloads, set a **stable** `TS_HOSTNAME` so the
  `ssh` target survives a restart. For batch jobs, let it default to a random
  suffix to avoid name collisions.
- `keep-id` uid mapping means files written as the login user (uid 1000) inside
  the container are owned by the submitting user on the host — bind-mounted
  scratch/workspace stay writable from both sides with no `chown` dance.
