#!/bin/sh
# The dsh CLI as the container exposes it.
#
# The image boots the web profile (scripts/entrypoint-web.sh), so `dsh` with no
# arguments means "the same app the container runs". Arguments pass through
# verbatim; commands that carry their own `--profile` (or a leading profile
# word, which the launcher maps itself) are left alone.
#
#   dsh                              → dsh --profile web
#   dsh plugin add <pkg>             → dsh plugin --profile web add <pkg>
#   dsh --profile other ...          → unchanged
#   dsh web ...                      → unchanged (launcher maps it)
#
# The app user's home is the container workspace, matching the supervised web
# program's cwd.
set -eu

DSH_DEFAULT_PROFILE="${DSH_PROFILE:-web}"
BIN=/app/apps/cli/src/bin.ts

cd /home/app
export HOME=/home/app
export TSX_TSCONFIG_PATH=/app/tsconfig.json

run() { exec node --import /app/node_modules/tsx/dist/esm/index.mjs "$BIN" "$@"; }

case "${1:-}" in
  '')
    run --profile "$DSH_DEFAULT_PROFILE"
    ;;
  --profile|--profile=*|-h|--help|-v|--version)
    run "$@"
    ;;
  plugin)
    shift
    # `plugin` takes --profile before its pass-through pnpm arguments; a
    # caller-supplied --profile wins.
    case " $* " in
      *" --profile "*) run plugin "$@" ;;
      *) run plugin --profile "$DSH_DEFAULT_PROFILE" "$@" ;;
    esac
    ;;
  *)
    run "$@"
    ;;
esac
