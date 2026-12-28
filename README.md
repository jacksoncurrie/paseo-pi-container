# paseo-pi-container

A disposable Docker container that runs the [Paseo](https://paseo.sh) daemon
with the [pi](https://pi.dev) coding agent, wired to a self-hosted GitLab over
HTTPS + token and to a LiteLLM relay (optionally behind Cloudflare Access).
Your repositories are bind-mounted at their real host paths, so edits land on
the host while the agent, its credentials and the daemon live in a throwaway
container.

A `Dockerfile`, a `run.sh`, two config templates and a `verify.sh`.
Everything secret or machine-specific lives outside the repo.

```
host                                           container (as you, uid mapped)
~/.local/state/paseo-pi/home  ──/home/paseo──▶  ~/.paseo          daemon state
                                                ~/.pi/agent      pi models + mcp config
                                                ~/.config/glab-cli  glab token (yours)
~/code                        ──same path────▶  ~/code            your repos
127.0.0.1:6767                ──published───▶  0.0.0.0:6767      web UI + API + ws
```

## Requirements

- A container runtime: Docker (default when it is installed and its daemon is
  reachable) or Podman, rootless or not. Any other OCI CLI that understands
  `docker run` flags works with `PI_RUNTIME=nerdctl` and friends.
- A GitLab account and a personal access token (`api`, `write_repository`).
  HTTPS + token only — this setup installs no SSH keys and no SSH config.
- A LiteLLM (or any OpenAI-compatible) relay and an API key. Optionally
  Cloudflare Access in front of it, in which case you also need a service-token
  pair.
- Nothing else on the host: Node, pi and glab all live in the image.

## Quick start

```bash
git clone https://github.com/jacksoncurrie/paseo-pi-container.git
cd paseo-pi-container

mkdir -p ~/.config/paseo-pi
cp pi.env.example ~/.config/paseo-pi/pi.env
chmod 600 ~/.config/paseo-pi/pi.env
$EDITOR ~/.config/paseo-pi/pi.env          # at minimum: PASEO_PASSWORD, RELAY_BASE_URL, LITELLM_API_KEY

./run.sh                                   # builds the image on first run, then starts the container
```

Open <http://127.0.0.1:6767> and sign in with `PASEO_PASSWORD`.

Authenticate GitLab once, interactively (the token stays in the container's
home volume):

```bash
docker exec -it paseo glab auth login --hostname gitlab.example.com
```

Then run the acceptance checks:

```bash
./verify.sh
```

`run.sh` is idempotent: it renders config, replaces the container and sets git
identity every time. Run it as often as you like, with no cleanup in between.
The container is **replaced** on each run, so any running agent is stopped;
state in `$PI_HOME` survives.

## Runtime

`run.sh` uses Docker when its daemon answers, otherwise Podman, and does the
runtime-specific bits for you: `--user "$(id -u):$(id -g)"` on Docker, rootless
podman gets `--userns=keep-id`, and `:Z` is added to the mounts only when
SELinux is enforcing. Set `PI_RUNTIME` to force one, or to try another CLI
that takes docker flags (`nerdctl`, `podman-remote`, ...).

## Layout

| Path | What |
|---|---|
| `Dockerfile` | `FROM ghcr.io/getpaseo/paseo:<tag>`, adds `glab` (apt) and pi (npm), optional CA, ends as root |
| `run.sh` | renders templates into `$PI_HOME`, builds if stale, runs the container, bootstraps git |
| `verify.sh` | the acceptance checks, unattended, secrets never printed |
| `pi.env.example` | every key, no values |
| `templates/models.json.in` | pi provider for the relay |
| `templates/mcp.json.in` | pi MCP servers via the relay's per-server mounts |
| `ca/.gitkeep` | drop an internal CA PEM here for `--build-arg CA_CERT_FILE=...` |
| `.containerignore` | keeps `.git` out of the build context |
| `.gitignore` | keeps `*.env`, keys, `secrets/`, `hosts.yml`, `config.yml`, `ca/*.crt` out of git |

## Configuration

### `~/.config/paseo-pi/pi.env` (secret, mode 600, outside the repo)

Plain `KEY=value` lines, `#` comments allowed, values may be quoted. `run.sh`
parses the file (it does not source it) and passes each key to the container
with `--env KEY`, so values with spaces are safe and no copy of the file is
written elsewhere. pi resolves `${LITELLM_API_KEY}` and the Cloudflare headers
from that environment at request time.

| Key | Required | Used by |
|---|---|---|
| `PASEO_PASSWORD` | yes | daemon web UI / API auth |
| `RELAY_BASE_URL` | yes | pi → relay; must end in `/v1` |
| `LITELLM_API_KEY` | yes | pi → relay, relay MCP mounts |
| `CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET` | no, both or neither | Cloudflare Access headers |
| `GITLAB_HOST` | for GitLab | hostname only; sets the git credential helper, Paseo infers the forge from `origin` |
| `PI_GIT_NAME`, `PI_GIT_EMAIL` | recommended | git identity inside the container |
| `NODE_EXTRA_CA_CERTS` | if internal CA | path inside the container to the installed CA |
| `PI_TEST_REPO`, `PI_TEST_MCP_SERVERS` | no | enable the git / MCP checks in `verify.sh` |
| `PI_PORT` | no | host port (default 6767) |

### `run.sh` environment overrides

`PI_RUNTIME` (auto: `docker`, else `podman`), `PI_NAME` (`paseo`),
`PI_IMAGE` (`paseo-pi`), `PI_HOME`
(`~/.local/state/paseo-pi/home`), `PI_ENV` (`~/.config/paseo-pi/pi.env`),
`PI_CODE` (`~/code`), `PI_PORT` (`6767`). Build args can be overridden with
`PASEO_VERSION`, `PI_VERSION`, `CA_CERT_FILE`. `./run.sh --build` forces a
rebuild.

### Templates

`templates/*.in` are rendered into `$PI_HOME/.pi/agent/` on every `run.sh`, so
edit the templates, not the rendered copies. `@RELAY_BASE_URL@`,
`@MCP_BASE@` and `@CF_HEADERS@` are substituted; `${LITELLM_API_KEY}` and
friends are **left in place** for pi to resolve from the environment at request
time, so no secret is ever written to disk.

Cloudflare Access is optional: leave both `CF_ACCESS_*` keys empty and the
`CF-Access-Client-Id` / `CF-Access-Client-Secret` header lines disappear from
the rendered files.

### Your model list

pi does not discover models, and the relay's `/v1/models` carries ids but not
context windows or thinking support, so list what you want by hand:

```bash
curl -sS \
  ${CF_ACCESS_CLIENT_ID:+-H "CF-Access-Client-Id: $CF_ACCESS_CLIENT_ID"} \
  ${CF_ACCESS_CLIENT_SECRET:+-H "CF-Access-Client-Secret: $CF_ACCESS_CLIENT_SECRET"} \
  -H "Authorization: Bearer $LITELLM_API_KEY" \
  "${RELAY_BASE_URL}/models" | jq -r '.data[].id'
```

Then edit `templates/models.json.in`: one entry per id, with `reasoning`,
`contextWindow`, `maxTokens` and `input` set to match. `run.sh` re-renders.

### MCP via the relay

`templates/mcp.json.in` points pi at the relay's **per-server** mounts
(`/tavily/mcp`, `/linear/mcp`), not the aggregate `/mcp`: the aggregate
`tools/list` merges every registered server and can take a minute cold, which
pi's client timeout will not tolerate. Edit or delete entries to match what
your relay exposes; the auth header is `x-litellm-api-key: Bearer …`. If your
relay has no MCP mounts, empty the `mcpServers` object.

### Internal CA

Put the PEM in `ca/` and build with `CA_CERT_FILE=your-ca.crt` (either as a
`run.sh` env var or `docker build --build-arg`). The certificate goes into the
OS trust store, which git, glab (Go) and Node read. If your Node version is
older than the one that reads the OS store, also set
`NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/internal-ca.crt` in
`pi.env` — one file, both mechanisms.

## Deviations

Design choices that differ from the obvious approach, why, and what would
reverse them.

- **`CF_ACCESS_CLIENT_ID` in `pi.env`, mapped to `CF-Access-Client-Id` in the
  templates.** Cloudflare's header names contain dashes, which are not legal
  environment variable names, so they cannot be `pi.env` keys. Revert if pi
  ever supports header-name keys directly.
- **Templates rendered by `run.sh` instead of relying on pi interpolation for
  everything.** pi interpolates `$VAR` in `apiKey` and header values but not in
  `baseUrl` (provider-composer reads it literally), and options have to be
  omissible, which template rendering does and pi cannot. Revert if pi starts
  interpolating `baseUrl` and supports conditional blocks.
- **`glab` from Debian trixie apt instead of a pinned release tarball per
  arch.** Debian ships glab for amd64 and arm64. Revert if the base image moves
  to a suite without a `glab` package.
- **`PASEO_VERSION` pinned (`v0.22.4`) instead of `latest`.** A predictable
  base; bump it deliberately. Set `PASEO_VERSION=latest` in the environment to
  revert.
- **Run as yourself inside: `--user "$(id -u):$(id -g)"` on Docker,
  `--userns=keep-id` on rootless Podman.** Files in the mounts and the home
  volume belong to you on any host uid, so `docker exec` needs no `-u` flag.
  The image still ends as root because the base entrypoint does its first-run
  volume setup as root and then execs `gosu paseo`; with `--user` it skips
  that setup and execs Node directly. Revert to the image's `paseo` (uid 1000)
  user if you only ever run on a host where your uid is 1000.
- **`run.sh` removes and recreates the container unconditionally** (`rm -f`
  then `run --detach`). The simplest way to make "run it twice, no
  cleanup" true; state is in the volume. Revert to a start/exec check if you
  want agents to survive re-runs.
- **No `daemon.hostnames` setting.** Paseo allows `localhost`, `*.localhost`
  and all IPs by default, which covers `127.0.0.1:6767`. Only needed if you put
  a hostname or tunnel in front.
- **No aggregate `/mcp` in pi's config.** Per-server mounts only, for the
  catalog timeout reason above.
- **One CA file, two mechanisms.** `update-ca-certificates` for git/glab,
  `NODE_EXTRA_CA_CERTS` when needed for Node. Revert when Node reads the OS
  trust store.
- **MCP config rendered from the repo.** Keeps pi config as code and in one
  place, at the cost of `run.sh` overwriting hand edits inside the container.

## Gotchas

- **Don't use `docker exec -u root`.** Files written as root in `/home/paseo`
  are owned by root and the daemon (running as you) may not be able to read or
  replace them. Plain `docker exec` already runs as you.
- **SELinux hosts:** `run.sh` adds `:Z` to both mounts when `getenforce`
  reports Enforcing. That relabels the mounted tree once on first run.
- **TTY-less git must work.** The daemon invokes git with no TTY, so a
  credential setup that only works interactively fails in use (and looks like a
  Paseo bug). `verify.sh` runs `git ls-remote` with `GIT_TERMINAL_PROMPT=0`
  for exactly this reason.
- **`origin` must be the GitLab remote.** Paseo infers the forge from it, and
  only trusts a self-hosted host once `glab auth status` knows it.
- **`--pr-number` is the MR number**; pass `--forge gitlab` only when
  inference fails.
- **The pi trust prompt is per-repo and is not a sandbox.** Trusting a project
  lets its extensions and settings run with access to what the container is
  mounted with — which includes your code directory and the relay key. Nothing
  here pre-trusts anything.
- **The base image already contains `openssh-client`.** No SSH keys or config
  are mounted; remove it in the `Dockerfile` if your policy requires.
- **`run.sh` stops running agents** because it replaces the container.

## Troubleshooting

- **`403 Host not allowed`** — you are reaching the daemon by a hostname
  outside its allowlist (not localhost, `*.localhost` or an IP). Add it:
  `docker exec paseo paseo daemon config set daemon.hostnames '["example.com"]'`
  then re-run `./run.sh`.
- **Blank page or 404 at `/`** — the bundled web UI is disabled. The official
  image sets `PASEO_WEB_UI_ENABLED=true`; check
  `docker exec paseo env | grep PASEO_WEB_UI`.
- **Relay 403 with a valid key** — the request reached Cloudflare Access
  without a service token. Set both `CF_ACCESS_*` keys and re-run `./run.sh`.
- **Relay 401** — wrong or expired virtual key.
- **`models.json` invalid after render** — `run.sh` rejects it before starting;
  check `RELAY_BASE_URL` (it must end in `/v1`).
- **container not running** — `docker logs paseo` (or `<runtime> logs paseo`).
- **pi reports MCP server errors** — check the mount exists on your relay
  (`/<name>/mcp`), then remove the entries you do not use from
  `templates/mcp.json.in` and re-run `./run.sh`.
- **`date: illegal option` on macOS** — the staleness check silently treats
  the image as current; use `./run.sh --build` after editing the `Dockerfile`.

## Platform notes

Linux-first. Docker Desktop / Podman machine on macOS runs containers in a VM: the "same
absolute path" property breaks (host `~/code` is not the container's `~/code`),
so git worktree paths and `PASEO_SOURCE_CHECKOUT_PATH` will not line up and the
setup/teardown hooks that rely on them are unreliable. Windows/WSL is untested.

## Security

Secrets live only in `pi.env` (mode 600, outside the repo) and never in
rendered files: the templates keep `${VAR}` placeholders that pi resolves from
the environment at request time. `verify.sh` scans tracked content for live
secret values. Do not commit `pi.env`; `.gitignore` covers the usual shapes but
the rule is simply "no secrets in git".

## License

MIT
