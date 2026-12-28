#!/usr/bin/env bash
# Usage: ./run.sh [--build] [--help]
# Overrides: PI_RUNTIME PI_NAME PI_IMAGE PI_HOME PI_ENV PI_CODE PI_PORT
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

PI_NAME=${PI_NAME:-paseo}
PI_IMAGE=${PI_IMAGE:-paseo-pi}
PI_HOME=${PI_HOME:-$HOME/.local/state/paseo-pi/home}
PI_ENV=${PI_ENV:-$HOME/.config/paseo-pi/pi.env}
PI_CODE=${PI_CODE:-$HOME/code}
PI_PORT=${PI_PORT:-6767}

die() { printf 'run.sh: %s\n' "$*" >&2; exit 1; }

FORCE_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --build) FORCE_BUILD=1 ;;
    -h|--help) sed -n '2,3p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

# Any OCI CLI that takes docker run flags (docker, podman, nerdctl) works.
if [ -z "${PI_RUNTIME:-}" ]; then
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    PI_RUNTIME=docker
  elif command -v podman >/dev/null 2>&1; then
    PI_RUNTIME=podman
  else
    die "no container runtime found; install docker or podman, or set PI_RUNTIME"
  fi
fi
command -v "$PI_RUNTIME" >/dev/null 2>&1 || die "runtime '$PI_RUNTIME' not found in PATH"

[ -f "$PI_ENV" ] || die "missing $PI_ENV (copy pi.env.example there, chmod 600, fill it in)"
perm=$(stat -c '%a' "$PI_ENV" 2>/dev/null || stat -f '%Lp' "$PI_ENV" 2>/dev/null || echo unknown)
case "$perm" in
  600|400) ;;
  *) die "$PI_ENV is mode $perm; it holds every secret. Run: chmod 600 $PI_ENV" ;;
esac

# Parsed rather than sourced: values may contain spaces, and the same values
# must reach the container via --env KEY without a second copy on disk.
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

CF_BLOCK=""
if [ -n "${CF_ACCESS_CLIENT_ID:-}" ] || [ -n "${CF_ACCESS_CLIENT_SECRET:-}" ]; then
  if [ -z "${CF_ACCESS_CLIENT_ID:-}" ] || [ -z "${CF_ACCESS_CLIENT_SECRET:-}" ]; then
    die "set BOTH CF_ACCESS_CLIENT_ID and CF_ACCESS_CLIENT_SECRET, or neither"
  fi
  CF_BLOCK=$(printf '%s\n%s' \
    '        "CF-Access-Client-Id": "${CF_ACCESS_CLIENT_ID}",' \
    '        "CF-Access-Client-Secret": "${CF_ACCESS_CLIENT_SECRET}",')
fi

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
  # pi expands ${VAR} in apiKey and header values but not in baseUrl/url.
  render_file "$SCRIPT_DIR/templates/models.json.in" "$PI_HOME/.pi/agent/models.json"
  render_file "$SCRIPT_DIR/templates/mcp.json.in" "$PI_HOME/.pi/agent/mcp.json"
  validate_json "$PI_HOME/.pi/agent/models.json" || die "rendered models.json is not valid JSON (check RELAY_BASE_URL)"
  validate_json "$PI_HOME/.pi/agent/mcp.json" || die "rendered mcp.json is not valid JSON"
}

render_config
if [ "${PI_RENDER_ONLY:-0}" = "1" ]; then exit 0; fi

need_build=0
if ! "$PI_RUNTIME" image inspect "$PI_IMAGE" >/dev/null 2>&1; then
  need_build=1
elif [ "$FORCE_BUILD" = "1" ]; then
  need_build=1
else
  img_created=$("$PI_RUNTIME" image inspect --format '{{.Created}}' "$PI_IMAGE" 2>/dev/null || true)
  img_ts=0
  [ -n "$img_created" ] && img_ts=$(date -d "$img_created" +%s 2>/dev/null || echo 0)
  if [ "$img_ts" != "0" ] && [ "$(mtime_of "$SCRIPT_DIR/Dockerfile")" -gt "$img_ts" ]; then
    need_build=1
  fi
fi

if [ "$need_build" = "1" ]; then
  printf 'Building %s...\n' "$PI_IMAGE"
  "$PI_RUNTIME" build \
    --tag "$PI_IMAGE" \
    --build-arg "CA_CERT_FILE=${CA_CERT_FILE:-}" \
    --build-arg "PI_VERSION=${PI_VERSION:-1.12.0}" \
    --build-arg "PASEO_VERSION=${PASEO_VERSION:-v0.22.4}" \
    --file "$SCRIPT_DIR/Dockerfile" \
    "$SCRIPT_DIR"
fi

# Rootless podman has no other uid to run as, so keep-id is its equivalent of
# docker's --user.
user_args=(--user "$(id -u):$(id -g)")
if [ "$PI_RUNTIME" = "podman" ] && [ "$(id -u)" != "0" ]; then
  user_args=(--userns=keep-id)
fi

# Without this the mounts are unwritable on SELinux hosts.
mount_flag=""
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null || true)" = "Enforcing" ]; then
  mount_flag=":Z"
fi

env_args=()
for key in "${ENV_KEYS[@]}"; do
  env_args+=(--env "$key")
done

"$PI_RUNTIME" rm -f "$PI_NAME" >/dev/null 2>&1 || true

"$PI_RUNTIME" run --detach \
  --name "$PI_NAME" \
  "${user_args[@]}" \
  "${env_args[@]}" \
  --publish "127.0.0.1:${PI_PORT}:6767" \
  --volume "${PI_HOME}:/home/paseo${mount_flag}" \
  --volume "${PI_CODE}:${PI_CODE}${mount_flag}" \
  "$PI_IMAGE" >/dev/null

in_container() { "$PI_RUNTIME" exec "$PI_NAME" "$@"; }

for _ in $(seq 1 40); do
  in_container true >/dev/null 2>&1 && break
  sleep 0.25
done
in_container true >/dev/null 2>&1 || die "container $PI_NAME did not stay up; inspect: $PI_RUNTIME logs $PI_NAME"

if [ -n "${PI_GIT_NAME:-}" ]; then in_container git config --global user.name "$PI_GIT_NAME"; fi
if [ -n "${PI_GIT_EMAIL:-}" ]; then in_container git config --global user.email "$PI_GIT_EMAIL"; fi
if [ -n "${GITLAB_HOST:-}" ]; then
  in_container git config --global "credential.https://${GITLAB_HOST}.helper" '!glab auth git-credential'
fi

health() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 2 "http://127.0.0.1:${PI_PORT}/api/health" >/dev/null 2>&1
  else
    in_container curl -fsS --max-time 2 "http://127.0.0.1:6767/api/health" >/dev/null 2>&1
  fi
}
ready=0
for _ in $(seq 1 60); do
  if health; then ready=1; break; fi
  sleep 0.5
done
[ "$ready" = "1" ] || die "daemon did not answer on 127.0.0.1:${PI_PORT}; inspect: $PI_RUNTIME logs $PI_NAME"

printf '\nPaseo + pi is up (%s).\n\n' "$PI_RUNTIME"
printf '  Web UI    http://127.0.0.1:%s   (password: PASEO_PASSWORD in %s)\n' "$PI_PORT" "$PI_ENV"
printf '  Projects  %s  ->  %s\n' "$PI_CODE" "$PI_CODE"
printf '  Verify    ./verify.sh\n'
if [ -n "${GITLAB_HOST:-}" ]; then
  if ! in_container glab auth status --hostname "$GITLAB_HOST" >/dev/null 2>&1; then
    printf '\nGitLab %s is not authenticated yet. One-time, interactive:\n' "$GITLAB_HOST"
    printf '  %s exec -it %s glab auth login --hostname %s\n' "$PI_RUNTIME" "$PI_NAME" "$GITLAB_HOST"
  fi
fi
printf '\n'
