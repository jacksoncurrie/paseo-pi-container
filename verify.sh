#!/usr/bin/env bash
# Acceptance checks. Read-only. Exits non-zero if any check fails.
# Secrets are never printed. Sources $PI_ENV for the checks that need them.
# Usage: ./verify.sh
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

PI_NAME=${PI_NAME:-paseo}
PI_ENV=${PI_ENV:-$HOME/.config/paseo-pi/pi.env}
PI_PORT=${PI_PORT:-6767}

pass=0 fail=0 skip=0

ok()    { pass=$((pass+1)); printf '  ok    %s\n' "$1"; }
bad()   { fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; if [ -n "${2:-}" ]; then printf '        %s\n' "$2"; fi; }
skipc() { skip=$((skip+1)); printf '  skip  %s\n' "$1"; }
section() { printf '\n%s\n' "$1"; }

command -v podman >/dev/null 2>&1 || { printf 'podman not found\n' >&2; exit 2; }
[ -f "$PI_ENV" ] || { printf 'missing %s\n' "$PI_ENV" >&2; exit 2; }
set -a
# shellcheck disable=SC1090
. "$PI_ENV"
set +a

in_container() { podman exec -u paseo "$PI_NAME" "$@"; }

# --- container ------------------------------------------------------------
section "Container"
if [ "$(podman inspect --format '{{.State.Running}}' "$PI_NAME" 2>/dev/null || true)" = "true" ]; then
  ok "container $PI_NAME is running"
else
  bad "container $PI_NAME is not running" "run ./run.sh"
fi

# --- web UI / daemon ------------------------------------------------------
section "Daemon and web UI"
http_code() {
  local url=$1
  if command -v curl >/dev/null 2>&1; then
    curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true
  else
    in_container curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "${url/127.0.0.1:$PI_PORT/127.0.0.1:6767}" 2>/dev/null || true
  fi
}
code=$(http_code "http://127.0.0.1:${PI_PORT}/api/health")
[ "$code" = "200" ] && ok "daemon health 200 on 127.0.0.1:${PI_PORT}" || bad "daemon health" "got '$code'"
code=$(http_code "http://127.0.0.1:${PI_PORT}/")
[ "$code" = "200" ] && ok "bundled web UI served at /" || bad "web UI at /" "got '$code' (base image sets features.webUi.enabled)"

# --- pi -------------------------------------------------------------------
section "pi"
pi_ver=$(in_container pi --version 2>/dev/null | sed -n 1p || true)
if [ -n "$pi_ver" ]; then ok "pi $pi_ver installed for uid 1000"; else bad "pi --version as paseo" "podman exec -u paseo $PI_NAME pi --version"; fi
if in_container sh -c 'test -s /home/paseo/.pi/agent/models.json'; then
  if in_container sh -c 'grep -q "LITELLM_API_KEY" /home/paseo/.pi/agent/models.json'; then
    ok "models.json renders with an env placeholder for the key (no secret on disk)"
  else
    bad "models.json has no LITELLM_API_KEY placeholder" "check templates/models.json.in"
  fi
else
  bad "models.json missing in the container" "re-run ./run.sh"
fi

# --- git identity ---------------------------------------------------------
section "git identity"
gnm=$(in_container git config --global user.name 2>/dev/null || true)
gem=$(in_container git config --global user.email 2>/dev/null || true)
[ -n "$gnm" ] && ok "user.name set" || bad "user.name empty" "set PI_GIT_NAME in $PI_ENV and re-run ./run.sh"
[ -n "$gem" ] && ok "user.email set" || bad "user.email empty" "set PI_GIT_EMAIL in $PI_ENV and re-run ./run.sh"

# --- GitLab ---------------------------------------------------------------
section "GitLab over HTTPS, no TTY"
if [ -n "${GITLAB_HOST:-}" ]; then
  helper=$(in_container git config --global --get "credential.https://${GITLAB_HOST}.helper" 2>/dev/null || true)
  if [ -n "$helper" ]; then ok "credential helper configured for $GITLAB_HOST"; else bad "no credential helper for $GITLAB_HOST" "re-run ./run.sh"; fi
  if in_container glab auth status --hostname "$GITLAB_HOST" >/dev/null 2>&1; then
    ok "glab authenticated to $GITLAB_HOST"
  else
    bad "glab not authenticated to $GITLAB_HOST" "podman exec -it -u paseo $PI_NAME glab auth login --hostname $GITLAB_HOST"
  fi
  if [ -n "${PI_TEST_REPO:-}" ]; then
    # GIT_TERMINAL_PROMPT=0 is stricter than merely having no TTY: the helper
    # must answer without any prompt. This is exactly how the daemon calls git.
    if in_container env GIT_TERMINAL_PROMPT=0 git ls-remote "$PI_TEST_REPO" >/dev/null 2>&1; then
      ok "git ls-remote $PI_TEST_REPO with no TTY"
    else
      bad "git ls-remote $PI_TEST_REPO failed without a TTY" "check glab auth + credential helper; the daemon's git would fail the same way"
    fi
  else
    skipc "git ls-remote (set PI_TEST_REPO in $PI_ENV to enable)"
  fi
else
  skipc "GitLab checks (set GITLAB_HOST in $PI_ENV to enable)"
fi

# --- relay ----------------------------------------------------------------
section "Relay"
if [ -z "${RELAY_BASE_URL:-}" ]; then
  skipc "relay checks (RELAY_BASE_URL not set)"
else
  models_code=$(in_container sh -c '
    set -- -sS -o /dev/null -w "%{http_code}" --max-time 25
    if [ -n "${CF_ACCESS_CLIENT_ID:-}" ]; then
      set -- "$@" -H "CF-Access-Client-Id: $CF_ACCESS_CLIENT_ID" -H "CF-Access-Client-Secret: $CF_ACCESS_CLIENT_SECRET"
    fi
    set -- "$@" -H "Authorization: Bearer $LITELLM_API_KEY"
    curl "$@" "${RELAY_BASE_URL}/models"
  ' 2>/dev/null || true)
  if [ "$models_code" = "200" ]; then
    ok "GET ${RELAY_BASE_URL}/models -> 200"
  else
    bad "GET ${RELAY_BASE_URL}/models" "got '$models_code' (403 => CF Access headers; 401 => key)"
  fi

  section "Relay MCP"
  if [ -z "${PI_TEST_MCP_SERVERS:-}" ]; then
    skipc "MCP checks (set PI_TEST_MCP_SERVERS='tavily linear' in $PI_ENV to enable)"
  else
    mcp_base=${RELAY_BASE_URL%/v1}
    body='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify.sh","version":"0"}}}'
    for server in $PI_TEST_MCP_SERVERS; do
      code=$(in_container sh -c '
        set -- -sS -o /dev/null -w "%{http_code}" --max-time 30 -X POST
        set -- "$@" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream"
        if [ -n "${CF_ACCESS_CLIENT_ID:-}" ]; then
          set -- "$@" -H "CF-Access-Client-Id: $CF_ACCESS_CLIENT_ID" -H "CF-Access-Client-Secret: $CF_ACCESS_CLIENT_SECRET"
        fi
        set -- "$@" -H "x-litellm-api-key: Bearer $LITELLM_API_KEY"
        curl "$@" -d "$3" "$1/$2/mcp"
      ' sh "$mcp_base" "$server" "$body" 2>/dev/null || true)
      case "$code" in
        2*) ok "MCP initialize $server -> $code" ;;
        *)  bad "MCP initialize $server" "got '$code' (is /$server/mcp a registered relay mount?)" ;;
      esac
    done
  fi
fi

# --- repo hygiene ---------------------------------------------------------
section "Repo hygiene"
if git -C "$SCRIPT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  if [ -z "$(git -C "$SCRIPT_DIR" status --porcelain)" ]; then
    ok "working tree clean"
  else
    bad "working tree has uncommitted changes" "git -C $SCRIPT_DIR status"
  fi
  tracked_bad=$(git -C "$SCRIPT_DIR" ls-files | grep -E '(^|/)pi\.env$|\.env$|\.key$|^secrets/|(^|/)id_[^/]*$' || true)
  if [ -z "$tracked_bad" ]; then ok "no secret-shaped files tracked"; else bad "secret-shaped file tracked" "$tracked_bad"; fi

  # Scan tracked content for live secret VALUES without putting them on the
  # command line: write a 0600 pattern file and let git grep read it.
  patterns=$(mktemp)
  trap 'rm -f "$patterns"' EXIT
  umask 077
  for var in LITELLM_API_KEY CF_ACCESS_CLIENT_SECRET PASEO_PASSWORD; do
    val=${!var:-}
    if [ "${#val}" -ge 8 ]; then printf '%s\n' "$val" >> "$patterns"; fi
  done
  if [ -s "$patterns" ] && git -C "$SCRIPT_DIR" grep -qI -F -f "$patterns" 2>/dev/null; then
    bad "a live secret value appears in tracked content" "search the repo for the values in $PI_ENV"
  else
    ok "no live secret value in tracked content"
  fi
else
  skipc "repo hygiene (not a git checkout)"
fi

# --- summary --------------------------------------------------------------
section "Result"
printf '  %d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
cat <<'EOF'

Manual checks no script can do for you:
  1. Open http://127.0.0.1:$PI_PORT and sign in with PASEO_PASSWORD.
  2. Settings -> Host -> Providers lists "pi".
  3. Register a project under your code dir, start a pi session, send a prompt,
     and confirm the relay spend row is tagged x-litellm-tags: paseo-pi.
  4. In a repo whose origin is GitLab:
     paseo run --worktree-mode checkout-pr --pr-number <mr> --forge gitlab
EOF

[ "$fail" = "0" ]
