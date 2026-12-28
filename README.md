# paseo-pi-container

A disposable container that runs the [Paseo](https://paseo.sh) daemon with the
[pi](https://pi.dev) coding agent, wired to a self-hosted GitLab over HTTPS +
token and to a LiteLLM relay (optionally behind Cloudflare Access). Nothing is
installed on the host and your repositories are bind-mounted at their real host
paths, so edits land on the host while the agent, its credentials and the
daemon live in a throwaway container.

```
host                                             container (as you, uid mapped)
~/.local/state/paseo-pi/home  ──/home/paseo────▶  ~/.paseo          daemon state
                                                  ~/.pi/agent      models.json + mcp.json
                                                  ~/.gitconfig     git identity + glab helper
~/.config/paseo-pi            ──files mounted──▶  (models.json, mcp.json, gitconfig, read-only)
~/code                        ──same path──────▶  ~/code            your repos
127.0.0.1:6767                ──published──────▶  0.0.0.0:6767     web UI + API + ws
```

## Requirements

- Docker with Compose v2 (`docker compose version`), or Podman (`podman
  compose` works the same way — substitute it for `docker compose` in the
  commands below).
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

mkdir -p ~/.config/paseo-pi && chmod 700 ~/.config/paseo-pi
cp pi.env.example ~/.config/paseo-pi/pi.env && chmod 600 ~/.config/paseo-pi/pi.env
cp gitconfig.example ~/.config/paseo-pi/gitconfig
cp models.json.example mcp.json.example ~/.config/paseo-pi/

$EDITOR ~/.config/paseo-pi/pi.env          # PASEO_PASSWORD, RELAY_BASE_URL, LITELLM_API_KEY, PI_UID/GID
$EDITOR ~/.config/paseo-pi/models.json     # put your relay URL + model ids in
$EDITOR ~/.config/paseo-pi/gitconfig       # your name and email

docker compose --env-file ~/.config/paseo-pi/pi.env up -d
```

First run builds the image (compose does it, no separate build step). After
editing the `Dockerfile`, add `--build` to force a rebuild.

Open <http://127.0.0.1:6767> and sign in with `PASEO_PASSWORD`.

Authenticate GitLab once, interactively (the token stays in the home volume):

```bash
docker compose --env-file ~/.config/paseo-pi/pi.env exec paseo glab auth login --hostname gitlab.example.com
```

## Checking it works

```bash
curl -sS http://127.0.0.1:6767/api/health
docker compose --env-file ~/.config/paseo-pi/pi.env exec paseo pi --version
docker compose --env-file ~/.config/paseo-pi/pi.env exec paseo env GIT_TERMINAL_PROMPT=0 git ls-remote https://gitlab.example.com/group/repo.git
```

The last one matters: Paseo runs git with no TTY, so if that succeeds your
GitLab auth is right; if it hangs or asks for a password the daemon will fail
the same way. Anything else: `docker compose --env-file ~/.config/paseo-pi/pi.env logs -f paseo`.

To stop it: `docker compose --env-file ~/.config/paseo-pi/pi.env down`. State
in `$PI_HOME` survives.

## Layout

| Path | What |
|---|---|
| `Dockerfile` | `FROM ghcr.io/getpaseo/paseo:<tag>`, adds `glab` (apt) and pi (npm), optional CA, ends as root |
| `docker-compose.yml` | one service: mounts, port, env file, `user`, `env_file` |
| `pi.env.example` | every env key, no values |
| `models.json.example` | pi provider for the relay (copy, edit URL + models) |
| `mcp.json.example` | pi MCP servers via the relay's per-server mounts |
| `gitconfig.example` | git identity + `glab auth git-credential` helper |
| `ca/.gitkeep` | drop an internal CA PEM here and rebuild with `CA_CERT_FILE=` in the env |
| `.dockerignore` | keeps `.git` out of the build context |
| `.gitignore` | keeps `*.env`, keys, `secrets/`, `hosts.yml`, `config.yml`, `ca/*.crt` out of git |

## Configuration

### `~/.config/paseo-pi/pi.env` (secret, mode 600, outside the repo)

Passed to compose with `--env-file` (for the `${...}` substitutions in
`docker-compose.yml`) and to the container with `env_file:` (everything else).
Values may be quoted.

| Key | Required | Used by |
|---|---|---|
| `PASEO_PASSWORD` | yes | daemon web UI / API auth |
| `RELAY_BASE_URL` | yes | pi → relay; must end in `/v1` |
| `LITELLM_API_KEY` | yes | pi → relay, relay MCP mounts |
| `CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET` | no, both or neither | Cloudflare Access headers |
| `GITLAB_HOST` | for GitLab | hostname only; Paseo infers the forge from `origin` |
| `PI_UID`, `PI_GID` | yes (`id -u`, `id -g`) | compose `user:` so mounted files belong to you |
| `PI_PORT` | no | host port (default 6767) |
| `NODE_EXTRA_CA_CERTS` | if internal CA | path inside the container to the installed CA |

Other overrides read from the environment or `pi.env`: `PI_NAME` (`paseo`),
`PI_IMAGE` (`paseo-pi`), `PI_HOME` (`~/.local/state/paseo-pi/home`), `PI_CODE`
(`~/code`), `PI_CONFIG` (`~/.config/paseo-pi`), `PI_ENV`
(`~/.config/paseo-pi/pi.env`). Build args come from the environment: `PASEO_VERSION`, `PI_VERSION`,
`CA_CERT_FILE` (then `docker compose ... up -d --build`).

### `models.json`

pi does not discover models, and a relay's `/v1/models` carries ids but not
context windows or thinking support, so list what you want by hand. Start from
`models.json.example`: set `baseUrl` to `https://<relay>/v1` and one entry per
model id with `reasoning`, `contextWindow`, `maxTokens` and `input` matching.
The key stays as `${LITELLM_API_KEY}` and is resolved from the environment at
request time.

### `mcp.json`

`mcp.json.example` points pi at the relay's **per-server** mounts
(`/tavily/mcp`, `/linear/mcp`), not the aggregate `/mcp`: the aggregate
`tools/list` merges every registered server and can take a minute cold, which
pi's client timeout will not tolerate. Edit or delete entries to match what
your relay exposes; the auth header is `x-litellm-api-key: Bearer …`. If your
relay has no MCP mounts, use `{"mcpServers": {}}`.

### Cloudflare Access

If your relay is behind Cloudflare Access, set both `CF_ACCESS_*` keys — the
`${CF_ACCESS_*}` placeholders in `models.json` and `mcp.json` are resolved by
pi from the container env. If it is not, **delete the two `CF-Access-*` lines**
from both files.

### Internal CA

Put the PEM in `ca/` and rebuild with `CA_CERT_FILE=your-ca.crt` in the
environment (compose passes it as a build arg). The certificate goes into the OS trust
store, which git, glab (Go) and Node read. If your Node version is older than
the one that reads the OS store, also set
`NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/internal-ca.crt` in
`pi.env` — one file, both mechanisms.

## Deviations

Design choices that differ from the obvious approach, why, and what would
reverse them.

- **Compose file, no wrapper script.** `docker compose up -d` is the run
  command; building, idempotency and logging are compose's job.
  Revert if a real pre-start step appears that compose cannot express.
- **Config files are edited in place, not rendered from templates.** `baseUrl`
  and MCP URLs are plain values you set once; `${VAR}` placeholders resolve
  from the container env for secrets only. Revert to templates if config has to
  be generated per-machine from one source.
- **`user: "${PI_UID}:${PI_GID}"`, without `--userns`.** You run as yourself
  inside, so files in the mounts and the home volume belong to you on any host
  uid. The image still ends as root because the base entrypoint does its
  first-run volume setup as root and then execs `gosu paseo`; as a non-root
  user it skips that setup and execs Node directly. On rootless Podman this
  becomes the mapped root uid, which is fine. Revert to the image's `paseo`
  (uid 1000) user only if you always run on a host where your uid is 1000.
- **git identity and credential helper come from a mounted `.gitconfig`**
  instead of `git config` calls after start — compose has no post-start hook
  and this is one readable file.
- **`glab` from Debian trixie apt instead of a pinned release tarball per
  arch.** Debian ships glab for amd64 and arm64. Revert if the base image moves
  to a suite without a `glab` package.
- **`PASEO_VERSION` pinned (`v0.22.4`) instead of `latest`.** A predictable
  base; bump it deliberately. Set `PASEO_VERSION=latest` in the environment to
  revert.
- **No `daemon.hostnames` setting.** Paseo allows `localhost`, `*.localhost`
  and all IPs by default, which covers `127.0.0.1:6767`. Only needed if you put
  a hostname or tunnel in front.
- **No aggregate `/mcp` in pi's config.** Per-server mounts only, for the
  catalog timeout reason above.
- **One CA file, two mechanisms.** `update-ca-certificates` for git/glab,
  `NODE_EXTRA_CA_CERTS` when needed for Node. Revert when Node reads the OS
  trust store.
- **`CF_ACCESS_CLIENT_ID` in `pi.env`, mapped to `CF-Access-Client-Id` in the
  files.** Cloudflare's header names contain dashes, which are not legal
  environment variable names. Revert if pi ever accepts dashes in env names.

## Gotchas

- **Don't `exec -u root`.** Files written as root in `/home/paseo` are owned by
  root and the daemon (running as you) may not be able to read or replace them.
  Plain `docker compose exec paseo …` already runs as you.
- **SELinux hosts need `:Z`** on the `volumes:` entries in
  `docker-compose.yml`. `:Z` relabels the mounted tree once on first run; add
  it only where `getenforce` reports `Enforcing`.
- **TTY-less git must work.** The daemon invokes git with no TTY, so a
  credential setup that only works interactively fails in use (and looks like a
  Paseo bug). Test it with `GIT_TERMINAL_PROMPT=0` on the exec (see Checking it works).
- **`origin` must be the GitLab remote.** Paseo infers the forge from it, and
  only trusts a self-hosted host once `glab auth status` knows it.
- **`--pr-number` is the MR number**; pass `--forge gitlab` only when
  inference fails.
- **The mounted `.gitconfig` is read-only by design** — the container cannot
  change your identity. Git will not fail if it cannot write it.
- **The pi trust prompt is per-repo and is not a sandbox.** Trusting a project
  lets its extensions and settings run with access to what the container is
  mounted with — which includes your code directory and the relay key. Nothing
  here pre-trusts anything.
- **The base image already contains `openssh-client`.** No SSH keys or config
  are mounted; remove it in the `Dockerfile` if your policy requires.

## Troubleshooting

- **`403 Host not allowed`** — you are reaching the daemon by a hostname
  outside its allowlist (not localhost, `*.localhost` or an IP). Add it:
  `docker compose exec paseo paseo daemon config set daemon.hostnames '["example.com"]'`
  then `docker compose up -d`.
- **Blank page or 404 at `/`** — the bundled web UI is disabled. The official
  image sets `PASEO_WEB_UI_ENABLED=true`; check
  `docker compose exec paseo env | grep PASEO_WEB_UI`.
- **Relay 403 with a valid key** — the request reached Cloudflare Access
  without a service token. Set both `CF_ACCESS_*` keys in `pi.env` and
  `docker compose up -d`.
- **Relay 401** — wrong or expired virtual key.
- **`docker compose` cannot find the env file** — pass
  `--env-file ~/.config/paseo-pi/pi.env` on every compose command. Alternatively
  put the same values in `.env` next to `docker-compose.yml` (gitignored) and
  drop the flag.
- **pi reports MCP server errors** — check the mount exists on your relay
  (`/<name>/mcp`), then remove the entries you do not use from `mcp.json` and
  restart (`docker compose up -d`).
- **`permission denied` writing a repo** — `PI_UID`/`PI_GID` in `pi.env` do not
  match your `id -u` / `id -g`.

## Platform notes

Linux-first. Docker Desktop / Podman machine on macOS runs containers in a VM:
the "same absolute path" property breaks (host `~/code` is not the container's
`~/code`), so git worktree paths and `PASEO_SOURCE_CHECKOUT_PATH` will not line
up and the setup/teardown hooks that rely on them are unreliable. Windows/WSL
is untested.

## Security

Secrets live only in `pi.env` (mode 600, outside the repo) and in the mounted
config files as `${VAR}` placeholders that pi resolves from the environment at
request time, so no secret value is written to disk. Do not commit `pi.env`; `.gitignore` covers the
usual shapes but the rule is simply "no secrets in git".

## License

MIT
