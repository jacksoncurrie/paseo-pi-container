<img src="https://raw.githubusercontent.com/getpaseo/paseo/main/packages/website/public/logo.svg" width="56" alt="Paseo">

# paseo-pi-container

The [Paseo](https://paseo.sh) daemon with the [pi](https://pi.dev) coding
agent, in one disposable container. Point it at your GitLab (HTTPS + token) and
your LiteLLM relay, mount `~/code` at the same path inside, and drive it from
the browser at `http://127.0.0.1:6767`. Nothing is installed on the host, and
the container can be thrown away without losing your repos.

![Paseo UI](https://raw.githubusercontent.com/getpaseo/paseo/main/assets/readme-screenshots/desktop.png)

<p>
<img src="https://img.shields.io/badge/Docker-compose-2496ED?logo=docker&logoColor=white" alt="Docker">
<img src="https://img.shields.io/badge/GitLab-HTTPS%20%2B%20token-FC6D26?logo=gitlab&logoColor=white" alt="GitLab">
<img src="https://img.shields.io/badge/LiteLLM-relay-1E88E5" alt="LiteLLM">
</p>

## Setup

1. Clone and create the config dir:

   ```bash
   git clone https://github.com/jacksoncurrie/paseo-pi-container.git
   cd paseo-pi-container
   mkdir -p ~/.config/paseo-pi && chmod 700 ~/.config/paseo-pi
   mkdir -p ~/.local/state/paseo-pi/home/.pi/agent
   ```

2. Copy the example configs:

   ```bash
   cp pi.env.example   ~/.config/paseo-pi/pi.env && chmod 600 ~/.config/paseo-pi/pi.env
   cp gitconfig.example ~/.config/paseo-pi/gitconfig
   cp models.json.example   ~/.config/paseo-pi/models.json
   cp mcp.json.example      ~/.config/paseo-pi/mcp.json
   cp settings.json.example ~/.config/paseo-pi/settings.json
   ```

3. Edit them:

   - `pi.env`: `PASEO_PASSWORD` (generate: `openssl rand -hex 32`),
     `RELAY_BASE_URL` (ends in `/v1`),
     `LITELLM_API_KEY`, `GITLAB_HOST`, `PI_CODE` if your repos are not in
     `~/code` (absolute path, no `~`), and `CF_ACCESS_CLIENT_ID` /
     `CF_ACCESS_CLIENT_SECRET` if your relay is behind Cloudflare Access.
   - `models.json`: your relay URL and the model ids you want.
   - `settings.json`: the model pi starts on (`defaultProvider`, `defaultModel`).
   - `mcp.json`: relay MCP mounts (`/tavily/mcp`, ...), or `{"mcpServers": {}}`.
   - `gitconfig`: your name and email.

4. Start it (compose builds the image on first run):

   ```bash
   docker compose --env-file ~/.config/paseo-pi/pi.env up -d
   ```

5. Open <http://127.0.0.1:6767> and connect to the daemon: **Direct connection**
   → host `127.0.0.1`, port `6767`, password `PASEO_PASSWORD`, SSL off. Then
   register a repo under `PI_CODE` (same path as on the host) as a project, pick
   `pi`, done.

Authenticate GitLab once, interactively — the token stays in the container:

```bash
docker compose --env-file ~/.config/paseo-pi/pi.env exec paseo glab auth login --hostname gitlab.example.com
```

## Day to day

```bash
C="docker compose --env-file ~/.config/paseo-pi/pi.env"
$C logs -f paseo      # logs
$C up -d --build      # after editing the Dockerfile or configs
$C down               # stop (state in ~/.local/state/paseo-pi/home survives)
```

If anything misbehaves, the logs say so. One check worth knowing:

```bash
$C exec paseo env GIT_TERMINAL_PROMPT=0 git ls-remote https://gitlab.example.com/group/repo.git
```

Paseo calls git with no TTY; if this hangs or asks for a password, the daemon
will fail the same way.

## Notes

- **SELinux** hosts: add `:Z` to the two repo/home `volumes:` entries in
  `docker-compose.yml` (`getenforce` prints `Enforcing`).
- **Linux uid ≠ 1000:** the container starts as root and drops to `paseo`
  (uid 1000) itself, so files it writes are owned by uid 1000 on the host. Add
  `user: "$(id -u):$(id -g)"` to the service if that isn't you.
- **No SSH.** Auth is HTTPS + token via `glab auth git-credential`, wired up in
  `gitconfig`. `origin` must be the GitLab remote — Paseo infers the forge from it.
- **Internal CA:** drop the PEM in `ca/`, add `CA_CERT_FILE=your-ca.crt` to
  `pi.env`, and `up -d --build`. Add
  `NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/internal-ca.crt` if Node
  needs it.
- **`pi` trust prompt** is per-repo and is not a sandbox: a trusted repo can
  read everything the container mounts, including the relay key.
- **Don't `exec -u root`** — root-owned files in `/home/paseo` the daemon
  cannot replace. Plain `$C exec paseo …` already runs as you.
- **`--pr-number` is the MR number**; add `--forge gitlab` only if Paseo does
  not infer it.

## Files

| Path | What |
|---|---|
| `Dockerfile` | Paseo image + `glab` + `pi`, optionally an internal CA |
| `docker-compose.yml` | one service: mounts, port, env |
| `pi.env.example` | env keys (secrets live in `~/.config/paseo-pi/`, never here) |
| `models.json.example` | pi provider for the relay |
| `mcp.json.example` | pi MCP servers via the relay's per-server mounts |
| `settings.json.example` | pi startup model (`defaultProvider` / `defaultModel`) |
| `gitconfig.example` | git identity + glab credential helper |
| `ca/` | drop an internal CA PEM here |

## Podman

Rootless Podman maps user ids differently from Docker, so run compose with
`keep-id`:

```bash
PODMAN_USERNS=keep-id podman-compose --env-file ~/.config/paseo-pi/pi.env up -d
```

Podman machine on macOS needs the same `keep-id`; everything else (the
compose file, `pi.env`, the mounts) is the same.

## License

MIT
