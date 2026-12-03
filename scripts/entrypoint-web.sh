#!/bin/sh
# Docker entrypoint for the dsh-on-debian image.
#
# Process model (mirrors the wehermes image): supervisord is the container's
# PID 1 and dsh web is a program it supervises (docker/supervisord.conf). It
# pre-creates the dsh web profile on first boot, then exec's supervisord — so
# SIGTERM/SIGINT reach supervisord, which forwards them to dsh and reaps it; a
# crash of dsh web (non-planned exit) is restarted by supervisord instead of
# leaving an empty shell.
#
#   docker run <image>            → supervised dsh web (the default CMD)
#   docker run <image> <args...>  → one-shot: run dsh <args...> under supervisord,
#                                   then exit when it finishes
#
# The image runs entirely as the deployment's app user, uid 6001 / gid 6000
# (the Dockerfile's USER); nothing here needs elevation.
#
# First-boot profile contents: the offline-friendly optional bundles
# (DSH_OFFLINE_BUNDLES=skip keeps the plain web template). The profile is
# written once; later boots keep user edits.
#
# Persistent terminals (@deepseek-ai/dsh-experimental-terminal-bundle) give
# every Agent six terminal_* tools over PTY sessions the person can watch and
# take over in the sidebar: one-shot bash breaks sudo, interactive CLIs, and
# TTY detection, which operations workloads hit constantly. The bundle is
# workspace-resolved (no network at boot) and stays switchable off through
# Plugins → More.
#
# The cloud-only base rows (DeepSeek account, web search, plugin registry,
# etc.) stay disabled by the web-app's cordis.patch.yml — see
# packages/bundle/web-app/cordis.patch.yml.
#
# Deployment envs consumed by that composition: DSH_TRUSTED_HOSTS names the
# Host/Origin-fence authorities browsers actually use (host LAN IP, proxied
# domain; space-separated, or the image default `*` to accept any Host);
# DSH_WEB_PASSWORD sets a fixed sign-in token so the console-printed launch
# token is not the only way in.

set -eu

# ── first-boot profile creation ─────────────────────────────────────────────
PROFILE="web"
PROFILE_DIR="${DSH_HOME}/profiles/${PROFILE}"
mkdir -p "${PROFILE_DIR}"

if [ ! -f "${PROFILE_DIR}/package.json" ]; then
  # The optional bundle that declares dsh.bundle.patch: Auto review.
  # (Upstream 0.2.3 retired the Agent Teams profile bundle — it is in
  # RETIRED_BUNDLES in dsh-official-bundles, and app-boot prunes retired
  # names from the manifest on load — so listing it here would only make
  # the first boot rewrite the file.) ptc-runtime-python is a runtime
  # substitute for dsh-base's ptc-runtime row, not a bundle, so it is not
  # listed; it ships in /app/node_modules for anyone switching the active
  # PTC runtime.
  if [ "${DSH_OFFLINE_BUNDLES:-install}" = "install" ]; then
    BUNDLES='[
      "@deepseek-ai/dsh-base",
      "@deepseek-ai/dsh-web-app",
      "@deepseek-ai/dsh-experimental-auto-review",
      "@deepseek-ai/dsh-experimental-terminal-bundle"
    ]'
  else
    BUNDLES='[
      "@deepseek-ai/dsh-base",
      "@deepseek-ai/dsh-web-app"
    ]'
  fi

  cat > "${PROFILE_DIR}/package.json" <<EOF
{
  "name": "dsh-profile-${PROFILE}",
  "private": true,
  "dependencies": {},
  "dsh": {
    "profile": {
      "bundles": ${BUNDLES}
    }
  }
}
EOF

  # pnpm-workspace.yaml is required for the profile's pnpm operations
  # (install, plugin add) to resolve packages through the workspace's
  # hoisted node_modules.
  #
  # Two container defaults:
  #   trustLockfile — the image ships no pnpm-lock.yaml for this profile (its
  #     dependencies start empty and plugins are added at runtime), so pnpm's
  #     lockfile verification has nothing to trust. Trusting it keeps plugin
  #     installs from stalling on a verification pass that cannot succeed.
  #   storeDir — a store under $DSH_HOME, which is the writable persistent
  #     volume; the default lands in the app user's home and is lost on every
  #     container replacement, forcing a full re-download per boot.
  cat > "${PROFILE_DIR}/pnpm-workspace.yaml" <<EOF
packages:
  - .

nodeLinker: hoisted
autoInstallPeers: false
trustLockfile: true
storeDir: ${DSH_HOME}/.pnpm-store
EOF

  echo "dsh-entrypoint: initialized ${PROFILE} profile (offline bundles: ${DSH_OFFLINE_BUNDLES:-install})"
fi

# Profiles created by an earlier image predate the container pnpm defaults.
# Append only the missing keys: a profile that already sets them, or that the
# operator edited, keeps its own values.
WORKSPACE="${PROFILE_DIR}/pnpm-workspace.yaml"
if [ -f "${WORKSPACE}" ]; then
  if ! grep -q '^trustLockfile:' "${WORKSPACE}"; then
    printf 'trustLockfile: true\n' >> "${WORKSPACE}"
    echo "dsh-entrypoint: added trustLockfile to ${WORKSPACE}"
  fi
  if ! grep -q '^storeDir:' "${WORKSPACE}"; then
    printf 'storeDir: %s/.pnpm-store\n' "${DSH_HOME}" >> "${WORKSPACE}"
    echo "dsh-entrypoint: added storeDir to ${WORKSPACE}"
  fi
fi

# ── run under supervisord (PID 1) ───────────────────────────────────────────
# dsh's default cwd is the app user's home so file tools, the shell, and any
# language toolchain share one workspace; the tsx loader and CLI paths are
# absolute because bare-specifier resolution would start from the new cwd
# (/home/app has no node_modules), and the tsconfig pin keeps source-launch
# module resolution tied to the repo root regardless of cwd.
DSH_SUPERVISOR_DIR="${DSH_SUPERVISOR_DIR:-/dsh-home/.dsh-supervisor}"
DSH_SUPERVISOR_CONF="${DSH_SUPERVISOR_CONF:-/opt/dsh/supervisord.conf}"
DSH_SUPERVISOR_BIN="${DSH_SUPERVISOR_BIN:-/usr/bin/supervisord}"

# supervisord executes `command` with execv after shlex splitting — no shell.
# The launch therefore runs through /bin/sh -c; the path and arguments carry
# no shell metacharacters, so double-quoting the whole command is enough.
# `cd` and the env vars are folded in because the program has no login shell.
_dsh_cmd='/bin/sh -c "cd /home/app && HOME=/home/app TSX_TSCONFIG_PATH=/app/tsconfig.json node --import /app/node_modules/tsx/dist/esm/index.mjs /app/apps/cli/src/bin.ts'

# supervisord eagerly expands every %(ENV_*)s even for an autostart=false
# program, so both commands must be set on every boot.
export DSH_SUPERVISOR_DIR DSH_SUPERVISOR_CONF DSH_SUPERVISOR_BIN
export DSH_HOME
if [ "$#" -gt 0 ]; then
  # Explicit command: run it as a one-shot program; the container exits when
  # it finishes. The exit code is supervisord's (always 0 on clean stop), not
  # dsh's — the operator reads $DSH_SUPERVISOR_DIR/last_rc or the logs.
  # Arguments are single-quoted (POSIX escaping) so shlex hands them to the
  # inner shell verbatim; the closing " ends the /bin/sh -c string.
  _oneshot=''
  for _arg in "$@"; do
    _oneshot="${_oneshot} '$(printf '%s' "$_arg" | sed "s/'/'\\\\''/g")'"
  done
  export DSH_WEB_COMMAND="${_dsh_cmd} web --host 0.0.0.0 --port 8080 --no-open\""
  export DSH_ONESHOT_COMMAND="${_dsh_cmd}${_oneshot}\""
  export DSH_ONESHOT_AUTOSTART=true
  echo "dsh-entrypoint: running one-shot under supervisord: $*"
else
  export DSH_WEB_COMMAND="${_dsh_cmd} web --host 0.0.0.0 --port 8080 --no-open\""
  export DSH_ONESHOT_COMMAND="/bin/true"
  export DSH_ONESHOT_AUTOSTART=false
  echo "dsh-entrypoint: starting supervised dsh web"
fi

mkdir -p "${DSH_SUPERVISOR_DIR}"

# Fail loud and immediately: a missing binary previously produced a silent
# 120-second wait that looked like a slow start.
if [ ! -x "${DSH_SUPERVISOR_BIN}" ]; then
  echo "dsh-entrypoint: supervisord not found at ${DSH_SUPERVISOR_BIN}" >&2
  exit 1
fi
if [ ! -r "${DSH_SUPERVISOR_CONF}" ]; then
  echo "dsh-entrypoint: supervisord config not found at ${DSH_SUPERVISOR_CONF}" >&2
  exit 1
fi

# A crash/kill leaves a stale AF_UNIX socket on the persistent volume; bind
# would fail with EADDRINUSE and supervisord would exit, so the container
# never starts. Remove it only when no live supervisord owns it.
if [ -S "${DSH_SUPERVISOR_DIR}/supervisor.sock" ]; then
  _sv_alive=''
  if [ -f "${DSH_SUPERVISOR_DIR}/supervisord.pid" ]; then
    _sv_pid="$(cat "${DSH_SUPERVISOR_DIR}/supervisord.pid" 2>/dev/null || true)"
    if [ -n "${_sv_pid}" ] && kill -0 "${_sv_pid}" 2>/dev/null \
        && tr '\0' ' ' < "/proc/${_sv_pid}/cmdline" 2>/dev/null | grep -q supervisord; then
      _sv_alive=1
    fi
  fi
  if [ -z "${_sv_alive}" ]; then
    echo "dsh-entrypoint: removing stale supervisord socket: ${DSH_SUPERVISOR_DIR}/supervisor.sock"
    rm -f "${DSH_SUPERVISOR_DIR}/supervisor.sock"
  fi
fi

exec "${DSH_SUPERVISOR_BIN}" -c "${DSH_SUPERVISOR_CONF}"
