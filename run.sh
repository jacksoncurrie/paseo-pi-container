#!/usr/bin/env bash
# Launch (or recreate) the Paseo + pi container. Idempotent: run it as often as
# you like. Everything stateful lives in $PI_HOME; the container itself is
# disposable and is recreated on every run.
#
# Environment overrides: PI_NAME PI_IMAGE PI_HOME PI_ENV PI_CODE PI_PORT
# Usage: ./run.sh [--build] [--help]
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

PI_NAME=${PI_NAME:-paseo}
PI_IMAGE=${PI_IMAGE:-paseo-pi}
PI_HOME=${PI_HOME:-$HOME/.local/state/paseo-pi/home}
PI_ENV=${PI_ENV:-$HOME/.config/paseo-pi/pi.env}
PI_CODE=${PI_CODE:-$HOME/code}
PI_PORT=${PI_PORT:-6767}

usage() {
  sed -n '2,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

FORCE_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --build) FORCE_BUILD=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'run.sh: unknown argument: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

die() { printf 'run.sh: %s\n' "$*" >&2; exit 1; }

mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

command -v podman >/dev/null || die "podman is not installed"

# --- secrets file ---------------------------------------------------------
[ -f "$PI_ENV" ] || die "missing $PI_ENV (copy pi.env.example there, chmod 600, fill it in)"
perm=$(stat -c '%a' "$PI_ENV" 2>/dev/null || stat -f '%Lp' "$PI_ENV" 2>/dev/null || echo unknown)
case "$perm" in
  600|400) ;;
  *) die "$PI_ENV is mode $perm; it holds every secret. Run: chmod 600 $PI_ENV" ;;
esac

# Parse pi.env instead of sourcing it, so values may contain spaces and the
# file can never execute anything. Keys are collected and handed to the
# container with `--env KEY` (value from this process's env) rather than
# `--env-file`: that way quoted values are normalised in one place and there is
# no second copy of the secrets on disk.
ENV_KEYS=()
parse_env_file() {
  local file=$1 line key val
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    line=${line#export }
    case "$line" in *'='*) ;; *) die "bad line in $file (no =): $line" ;; esac
    key=${line%%=*}
    val=${line#*=}
    key=${key%%[[:space:]]*}
    case "$key" in
      ''|*[!A-Za-z0-9_]*) die "invalid key name in $file: '$key'" ;;
    esac
    case "$val" in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    # trim trailing whitespace
    val=${val%"${val##*[![:space:]]}"}
    export "$key=$val"
    ENV_KEYS+=("$key")
  done < "$file"
}
parse_env_file "$PI_ENV"

[ -n "${PASEO_PASSWORD:-}" ] || die "PASEO_PASSWORD is not set in $PI_ENV"
[ -n "${LITELLM_API_KEY:-}" ] || die "LITELLM_API_KEY is not set in $PI_ENV"
[ -n "${RELAY_BASE_URL:-}" ] || die "RELAY_BASE_URL is not set in $PI_ENV"
RELAY_BASE_URL=${RELAY_BASE_URL%/}
case "$RELAY_BASE_URL" in
  */v1) ;;
  *) die "RELAY_BASE_URL must end with /v1 (got: $RELAY_BASE_URL)" ;;
esac
MCP_BASE=${RELAY_BASE_URL%/v1}

if [ -n "${CF_ACCESS_CLIENT_ID:-}" ] || [ -n "${CF_ACCESS_CLIENT_SECRET:-}" ]; then
  if [ -z "${CF_ACCESS_CLIENT_ID:-}" ] || [ -z "${CF_ACCESS_CLIENT_SECRET:-}" ]; then
    die "set BOTH CF_ACCESS_CLIENT_ID and CF_ACCESS_CLIENT_SECRET, or neither"
  fi
  CF_BLOCK=$(printf '%s\n%s' \
    '        "CF-Access-Client-Id": "${CF_ACCESS_CLIENT_ID}",' \
    '        "CF-Access-Client-Secret": "${CF_ACCESS_CLIENT_SECRET}",')
else
  CF_BLOCK=""
fi

# --- render config templates into the home volume -------------------------
# pi interpolates ${VAR} in apiKey and header values, but NOT in baseUrl or
# url, and Cloudflare Access is optional -- so the non-secret shape is rendered
# here with awk while the ${VAR} placeholders are left for pi to resolve at
# request time. Secrets therefore never land in a file.
render_file() {
  local src=$1 dst=$2
  mkdir -p "$(dirname "$dst")"
  CF_BLOCK="$CF_BLOCK" RELAY_BASE_URL="$RELAY_BASE_URL" MCP_BASE="$MCP_BASE" awk '
    index($0, "@CF_HEADERS@") { if (ENVIRON["CF_BLOCK"] != "") print ENVIRON["CF_BLOCK"]; next }
    { gsub(/@RELAY_BASE_URL@/, ENVIRON["RELAY_BASE_URL"]); gsub(/@MCP_BASE@/, ENVIRON["MCP_BASE"]); print }
  ' "$src" > "$dst.tmp"
  mv "$dst.tmp" "$dst"
}

validate_json() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "$1" >/dev/null
  elif command -v node >/dev/null 2>&1; then
    node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$1"
  fi
}

render_config() {
  mkdir -p "$PI_HOME/.pi/agent" "$PI_CODE"
  render_file "$SCRIPT_DIR/templates/models.json.in" "$PI_HOME/.pi/agent/models.json"
  render_file "$SCRIPT_DIR/templates/mcp.json.in" "$PI_HOME/.pi/agent/mcp.json"
  validate_json "$PI_HOME/.pi/agent/models.json" || die "rendered models.json is not valid JSON (check RELAY_BASE_URL)"
  validate_json "$PI_HOME/.pi/agent/mcp.json" || die "rendered mcp.json is not valid JSON"
}

render_config
if [ "${PI_RENDER_ONLY:-0}" = "1" ]; then exit 0; fi

# --- build image when missing or stale ------------------------------------
need_build=0
if ! podman image exists "$PI_IMAGE" >/dev/null 2>&1; then
  need_build=1
elif [ "$FORCE_BUILD" = "1" ]; then
  need_build=1
else
  img_created=$(podman image inspect --format '{{.Created}}' "$PI_IMAGE" 2>/dev/null || true)
  img_ts=0
  [ -n "$img_created" ] && img_ts=$(date -d "$img_created" +%s 2>/dev/null || echo 0)
  if [ "$img_ts" != "0" ] && [ "$(mtime_of "$SCRIPT_DIR/Containerfile")" -gt "$img_ts" ]; then
    need_build=1
  fi
fi

if [ "$need_build" = "1" ]; then
  printf 'Building %s (first run, or Containerfile changed)...\n' "$PI_IMAGE"
  podman build \
    --tag "$PI_IMAGE" \
    --build-arg "CA_CERT_FILE=${CA_CERT_FILE:-}" \
    --build-arg "PI_VERSION=${PI_VERSION:-1.12.0}" \
    --build-arg "PASEO_VERSION=${PASEO_VERSION:-v0.22.4}" \
    --file "$SCRIPT_DIR/Containerfile" \
    "$SCRIPT_DIR"
fi

# --- run ------------------------------------------------------------------
# --userns=keep-id:uid=1000,gid=1000 maps your host uid to the container's
# `paseo` (uid 1000), so files written inside land owned by you on the host
# and no root-owned config can appear. The image ends as root so the base
# entrypoint can do its volume setup and drop to paseo itself.
# :Z is SELinux-only; it relabels the tree once on first run.
env_args=()
for key in "${ENV_KEYS[@]}"; do
  env_args+=(--env "$key")
done

podman run --detach \
  --name "$PI_NAME" \
  --replace \
  --userns=keep-id:uid=1000,gid=1000 \
  "${env_args[@]}" \
  --publish "127.0.0.1:${PI_PORT}:6767" \
  --volume "${PI_HOME}:/home/paseo:Z" \
  --volume "${PI_CODE}:${PI_CODE}:Z" \
  "$PI_IMAGE" >/dev/null

exec_as_paseo() { podman exec -u paseo "$PI_NAME" "$@"; }

for _ in $(seq 1 40); do
  exec_as_paseo true >/dev/null 2>&1 && break
  sleep 0.25
done
exec_as_paseo true >/dev/null 2>&1 || die "container $PI_NAME did not stay up; inspect: podman logs $PI_NAME"

# --- idempotent git bootstrap --------------------------------------------
if [ -n "${PI_GIT_NAME:-}" ]; then
  exec_as_paseo git config --global user.name "$PI_GIT_NAME"
fi
if [ -n "${PI_GIT_EMAIL:-}" ]; then
  exec_as_paseo git config --global user.email "$PI_GIT_EMAIL"
fi
if [ -n "${GITLAB_HOST:-}" ]; then
  # HTTPS + token only: no SSH keys, no SSH config. glab holds the token; git
  # asks glab for it. `glab auth git-credential` works with no TTY, which is
  # how the daemon invokes git.
  exec_as_paseo git config --global "credential.https://${GITLAB_HOST}.helper" '!glab auth git-credential'
fi

# --- wait for HTTP ready --------------------------------------------------
health() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 2 "http://127.0.0.1:${PI_PORT}/api/health" >/dev/null 2>&1
  else
    exec_as_paseo curl -fsS --max-time 2 "http://127.0.0.1:6767/api/health" >/dev/null 2>&1
  fi
}
ready=0
for _ in $(seq 1 60); do
  if health; then ready=1; break; fi
  sleep 0.5
done
[ "$ready" = "1" ] || die "daemon did not answer on 127.0.0.1:${PI_PORT}; inspect: podman logs $PI_NAME"

# --- report ---------------------------------------------------------------
printf '\nPaseo + pi is up.\n\n'
printf '  Web UI    http://127.0.0.1:%s   (password: PASEO_PASSWORD in %s)\n' "$PI_PORT" "$PI_ENV"
printf '  Projects  %s  ->  %s\n' "$PI_CODE" "$PI_CODE"
printf '  Verify    ./verify.sh\n'
if [ -n "${GITLAB_HOST:-}" ]; then
  if ! exec_as_paseo glab auth status --hostname "$GITLAB_HOST" >/dev/null 2>&1; then
    printf '\nGitLab %s is not authenticated yet. One-time, interactive:\n' "$GITLAB_HOST"
    printf '  podman exec -it -u paseo %s glab auth login --hostname %s\n' "$PI_NAME" "$GITLAB_HOST"
  fi
fi
printf '\n'