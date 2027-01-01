# docker-sbx-my-pi

Personal Docker Sandbox Kit (v3 `kind: set`) for the **Pi coding agent**, published as `ghcr.io/zubtsov/my-pi`.

## Host requirements

Only **Docker** and **Google Chrome** need to be installed on the host.

### Required

| Requirement | Notes |
|---|---|
| **Docker** | Docker Desktop running with the `docker` CLI on `PATH`. Also needs the Docker Sandboxes CLI (`sbx`) — [`run.ps1`](run.ps1) installs `Docker.sbx` automatically via `winget` on Windows; on macOS `brew trust docker/tap && brew install docker/tap/sbx`. |
| **Google Chrome** | Standard desktop installation (`chrome.exe` on Windows, `/Applications/Google Chrome.app` on macOS). Launched directly with `--remote-debugging-port=9222` and a persistent profile folder (`<workspace>\.host-browser`). |
| **PowerShell** (for [`run.ps1`](run.ps1), Windows only) | Built-in Windows PowerShell 5.1+ (used by the Option 2 one-liner). Option 1 (`sbx` directly) and [macOS setup](#macos-setup-homebrew) have no PowerShell requirement. |

### Optional

- **NVIDIA GPU + host driver** — optional; accelerates `faster-whisper` models when using `ghcr.io/zubtsov/local-speech-server:whisper-cuda` (automatically selected by `run.ps1` if you pass a non-`tinyasr` `-SttModel` such as `-SttModel large-v3-turbo`). Default `tinyasr` + `piper` / `kartoffel-nano` runs fast on CPU in the thin `:latest` image.
- **Microphone & speakers** — only needed if you use the Voice UI in Chrome.

### Not required on the host

- Python, `uv`, or `uvx`
- Node.js or `npm`
- `git` (when using the [`run.ps1`](run.ps1) one-liner)
- Selenium, WebDriver, or browser extensions
- Pre-downloaded voice models (downloaded lazily on first use into a shared Docker named volume `my-pi-speech-data` reused across container instances; gateway settings live in `my-pi-voice-data`)
- CUDA Toolkit (only needed in the optional `:whisper-cuda` image tag)

## Included components

| Ref / Capability | Role | Source |
|---|---|---|
| `docker.io/sbx/pi:latest` | Official Pi workload (Debian 13 / trixie, Node 24, `pi`, `git`, `curl`, `jq`, `rg`, `fd`, `docker` CLI, clipboard bridge) | Docker Hub `sbx/pi` |
| `ghcr.io/zubtsov/sbx-pi-web:latest` | Pre-installs `@agegr/pi-web` (`/usr/local/bin/pi-web`) so Pi Web launches immediately on boot | [`zubtsov/docker-sbx-pi-web`](https://github.com/zubtsov/docker-sbx-pi-web) |
| Built-in `host-browser` capabilities (`set.yaml`) | Installs [`host-browser-cdp-mcp.mjs`](host-browser-cdp-mcp.mjs) inside the sandbox, registers stdio `host-browser` MCP (`chrome-devtools-mcp` + per-origin click pacing + automatic JS settle wait + CDP shim), allows `host.docker.internal:<port>`, and adds CAPTCHA/cookie rules | [`set.yaml`](set.yaml) + [`host-browser-cdp-mcp.mjs`](host-browser-cdp-mcp.mjs) |
| Built-in Pi prompts & extensions (`set.yaml`, `pi-extensions/`, `pi-web-pdf-proxy.mjs`) | Single-source replacement prompts in [`set.yaml`](set.yaml) (`~/.pi/agent/SYSTEM.md` replaces Pi's stock system prompt; `agent-context@2` replaces Docker Sandbox's `sbx:guidance` block in `~/.pi/agent/AGENTS.md`), guarded at runtime by [`sandbox-prompt.js`](pi-extensions/sandbox-prompt.js) (interpolates `SANDBOX_NAME` and forwards third-party extension rules into `<extension_rules>`; disable with `MY_PI_SANDBOX_PROMPT=0`), plus [`native-pdf.js`](pi-extensions/native-pdf.js) and [`pi-web-pdf-proxy.mjs`](pi-web-pdf-proxy.mjs) (stages chat-attached PDFs in sandbox-local `/tmp/pi-native-pdf/` outside `cwd` so they never leak into git repos, serves preview/download fallbacks, and attaches `@*.pdf` / `read` PDFs natively for multimodal models via `<native_pdf>`; disable with `PI_NATIVE_PDF=0` / `PI_WEB_PDF_PROXY=0`) — all visible directly in Pi Web's **System** panel and session transcripts | [`set.yaml`](set.yaml) + [`pi-extensions/`](pi-extensions/) + [`pi-web-pdf-proxy.mjs`](pi-web-pdf-proxy.mjs) |

### Host side (Docker & Chrome ONLY — no Python, `uv`, or Node.js required!)

- **Host Browser:** Plain vanilla Windows Chrome launched with `--user-data-dir=<custom_dir> --remote-debugging-address=127.0.0.1 --remote-debugging-port=9222` (no Selenium, no WebDriver BiDi, no `--enable-automation`, and **no Python/`uv`/Node.js process on the host**). All MCP logic (`chrome-devtools-mcp`, CDP Host-header shim, and per-origin random click/navigation delays) runs inside the sandbox on Node 24. Because CDP grants the sandboxed agent full control over this browser profile, keep it separate from your daily browser and avoid signing into sensitive personal accounts (such as banking or primary email) in it.
- **Containerized voice services** (regular Docker containers started by [`run.ps1`](run.ps1); voice models are **not** baked into images and download once on first run into a shared Docker named volume `my-pi-speech-data` reused across instances):
  - **Local EN/DE/RU Speech Server:** `ghcr.io/zubtsov/local-speech-server:latest` ([`zubtsov/local-speech-server`](https://github.com/zubtsov/local-speech-server), `127.0.0.1:7900`, thin CPU image `<500 MB` with native `libtinyasr.so`, Piper EN/DE/RU incl. `en_GB-jarvis-high`, and Kartoffel Nano; optional `:whisper-cuda` tag for GPU `faster-whisper`)
  - **Pi Web Voice Gateway & Extension:** `ghcr.io/zubtsov/pi-web-voice:latest` ([`zubtsov/pi-web-voice`](https://github.com/zubtsov/pi-web-voice), `127.0.0.1:7860`, thin Alpine reverse-proxy gateway)

## Related repositories

Modular repositories involved in this stack:

| Component | Repository | License | Artifact / Purpose |
|---|---|---|---|
| **Pi Sandbox Kit (`set`) & Browser CDP MCP** | [`zubtsov/docker-sbx-my-pi`](https://github.com/zubtsov/docker-sbx-my-pi) | MIT | `ghcr.io/zubtsov/my-pi:latest`, one-liner [`run.ps1`](run.ps1), and in-sandbox [`host-browser-cdp-mcp.mjs`](host-browser-cdp-mcp.mjs) |
| **Pi Web Mixin** | [`zubtsov/docker-sbx-pi-web`](https://github.com/zubtsov/docker-sbx-pi-web) | MIT | `ghcr.io/zubtsov/sbx-pi-web:latest` (pre-baked `@agegr/pi-web`) |
| **Local Speech Server** | [`zubtsov/local-speech-server`](https://github.com/zubtsov/local-speech-server) | MIT | `ghcr.io/zubtsov/local-speech-server:latest` GPU-capable EN/DE/RU STT (`tinyasr`, `faster-whisper`) & TTS (`piper` incl. `en_GB-jarvis-high`, `kartoffel-nano`) (`:7900`) |
| **Pi Web Voice Gateway** | [`zubtsov/pi-web-voice`](https://github.com/zubtsov/pi-web-voice) | MIT | `ghcr.io/zubtsov/pi-web-voice:latest` Voice Dock reverse-proxy gateway (`:7860`) |
| **TinyASR Fork (Windows x64 binaries + source)** | [`zubtsov/tinyasr`](https://github.com/zubtsov/tinyasr) | Apache-2.0 | Fork of [`dkaraush/tinyasr`](https://github.com/dkaraush/tinyasr): source used to build the speech container's `libtinyasr.so`, plus MSVC x64 `tinyasr.dll` GitHub Releases for native Windows runs |

## Architecture (C4)

The diagrams below follow the C4 model at levels 1–3:

- **Level 1 — System Context:** the `my-pi Stack` software system, its user and the external systems it interacts with.
- **Level 2 — Containers:** the system boundary with its main deployable units (the sandbox container and host services) and how they communicate.
- **Level 3 — Components:** the internals of the `Pi Sandbox Container`, with each component's responsibilities and relationships.

Blue elements are in scope; grey elements are external systems, containers or data stores. To keep the arrows readable, some secondary details (registries, Chrome, the LLM API endpoint and the cleanup watchdog) are folded into node descriptions.

### Level 1 — System Context

```mermaid
C4Context
    title Level 1 — System Context: my-pi Personal Docker Sandbox Kit

    Person(developer, "Developer", "Builds and runs Pi on Windows")

    System_Ext(github, "GitHub", "Public MIT repos and run.ps1")
    System_Ext(sbx, "Docker & Sandboxes (sbx)", "Voice containers (GPU), sandbox lifecycle, secrets, policy and ports")

    System_Ext(chrome, "Windows Chrome", "Visible vanilla host Chrome with --remote-debugging-port=9222")

    System(myPi, "my-pi Stack", "Composed kit set, launcher and containerized voice services")

    System_Ext(registries, "OCI Registries", "Docker Hub and GHCR kit & voice images")

    SystemDb_Ext(workspace, "Project Workspace", "Host directory mounted into sandbox")

    System_Ext(llm, "LLM Provider APIs", "Anthropic, Meta api.meta.ai, DeepSeek api.deepseek.com, etc.")

    Rel(developer, myPi, "Runs launcher; uses Pi Web", "PowerShell / :7860")
    Rel(myPi, sbx, "Creates / configures sandbox")
    Rel(sbx, registries, "Pulls images", "HTTPS")
    Rel(myPi, github, "Fetches launcher and services", "HTTPS")
    Rel(myPi, chrome, "Direct CDP", "TCP/WS :9222")
    Rel(myPi, workspace, "Mounts workspace", "Bind mount")
    Rel(myPi, llm, "Model requests", "HTTPS")

    UpdateRelStyle(myPi, github, $offsetY="-60")
    UpdateRelStyle(sbx, registries, $offsetY="-60")
    UpdateRelStyle(myPi, sbx, $offsetY="30")
    UpdateRelStyle(myPi, chrome, $offsetX="-38", $offsetY="-15")
    UpdateRelStyle(developer, myPi, $offsetX="-15", $offsetY="-8")

    UpdateLayoutConfig($c4ShapeInRow="3", $c4BoundaryInRow="1")
```

### Level 2 — Containers

```mermaid
C4Container
    title Level 2 — Containers: my-pi Stack

    System_Boundary(stack, "my-pi Stack") {
        Container(chrome, "Vanilla Windows Chrome", "chrome.exe", "Visible host Chrome with custom --user-data-dir and --remote-debugging-port=9222")
        Container(sandbox, "Pi Sandbox Container", "Docker Sandbox / OCI kit set", "Debian 13, Node 24, Pi agent, Pi Web and in-sandbox host-browser-cdp-mcp.mjs + chrome-devtools-mcp")
        Container(gateway, "pi-web-voice Container", "Docker container (GHCR)", "Voice Dock reverse proxy on host port 7860; browser opens Pi Web UI through it")
        Container(launcher, "run.ps1 Launcher", "PowerShell (Docker + Chrome only)", "Starts vanilla Chrome, sandbox pi-web, GPU speech container, voice gateway container and cleanup watchdog")
        Container(speech, "local-speech-server Container", "Docker container (--gpus all)", "GPU-capable local EN/DE/RU STT and TTS on port 7900; downloads models lazily into /data volume")
    }

    ContainerDb_Ext(workspace, "Project Workspace", "Host bind mount", "Project files edited by Pi")
    System_Ext(llm, "LLM Provider API", "External HTTPS API", "Anthropic, Meta api.meta.ai, DeepSeek api.deepseek.com, etc.")
    System_Ext(sbx, "Docker Sandboxes (sbx)", "CLI and runtime", "Pulls kit images, creates / runs sandbox, secrets, policy and port publishing")
    Person(developer, "Developer", "Windows user of Pi")

    Rel(developer, launcher, "Runs one-liner", "PowerShell")
    Rel(launcher, chrome, "Starts Chrome", "--remote-debugging-port=9222")
    Rel(launcher, gateway, "Starts voice UI")
    Rel(launcher, sbx, "Creates / runs")
    Rel(sbx, sandbox, "Runs sandbox")
    Rel(gateway, sandbox, "Proxies UI", "port 30141")
    Rel(gateway, speech, "STT / TTS", "HTTP :7900")
    Rel(sandbox, chrome, "Direct CDP", "host.docker.internal:9222")
    Rel(sandbox, workspace, "Reads/writes files", "Bind mount")
    Rel(sandbox, llm, "LLM calls", "HTTPS")

    UpdateRelStyle(developer, launcher, $offsetX="8", $offsetY="-35")
    UpdateRelStyle(sandbox, chrome, $offsetX="-38", $offsetY="-8")
    UpdateRelStyle(gateway, sandbox, $offsetX="-36", $offsetY="-8")
    UpdateRelStyle(launcher, gateway, $offsetX="-43", $offsetY="-8")
    UpdateRelStyle(launcher, sbx, $offsetX="8", $offsetY="-15")
    UpdateRelStyle(sbx, sandbox, $offsetX="8", $offsetY="-10")
    UpdateRelStyle(sandbox, workspace, $offsetX="-25", $offsetY="-15")
    UpdateRelStyle(sandbox, llm, $offsetX="-20", $offsetY="-15")
    UpdateRelStyle(gateway, speech, $offsetX="-45", $offsetY="-15")

    UpdateLayoutConfig($c4ShapeInRow="4", $c4BoundaryInRow="1")
```

### Level 3 — Components (Pi Sandbox Container)

```mermaid
C4Component
    title Level 3 — Components: Pi Sandbox Container (ghcr.io/zubtsov/my-pi:latest)

    Container_Ext(gateway, "pi-web-voice Container", "Docker container :7860", "Reverse proxy and Voice Dock")
    Container_Ext(hostChrome, "Vanilla Windows Chrome", "Host chrome.exe :9222", "Visible host browser with custom --user-data-dir")

    Container_Boundary(piSandbox, "Pi Sandbox Container") {
        Component(piWeb, "Pi Web", "@agegr/pi-web by sbx-pi-web mixin", "Serves browser UI/API on sandbox port 30141 and starts sessions")
        Component(piAgent, "Pi Coding Agent", "Node.js / Pi CLI", "Runs model calls (Anthropic, Meta, DeepSeek, etc.), shell tools and workspace edits; reads provider config")
        Component(hostBrowserMcp, "host-browser-cdp-mcp.mjs + chrome-devtools-mcp", "Node 24 stdio MCP server", "Local CDP Host-header shim, per-origin random click/navigation delays (1-2s), and official Chrome DevTools MCP")
        Component(clipboardBridge, "Clipboard Bridge", "sbx/pi workload utility", "Bridges clipboard between host and sandbox")
    }

    Rel(gateway, piWeb, "Reverse proxies UI and API", "published port 30141")
    Rel(piWeb, piAgent, "Starts sessions")
    Rel(piAgent, hostBrowserMcp, "MCP calls", "stdio")
    Rel(hostBrowserMcp, hostChrome, "Direct CDP HTTP + WebSocket", "host.docker.internal:9222")
    Rel(piAgent, clipboardBridge, "Shares clipboard")

    UpdateRelStyle(gateway, piWeb, $offsetY="-40")
    UpdateRelStyle(hostBrowserMcp, hostChrome, $offsetX="-60", $offsetY="-40")
    UpdateRelStyle(piWeb, piAgent, $offsetX="-42", $offsetY="-16")
    UpdateRelStyle(piAgent, hostBrowserMcp, $offsetX="-43", $offsetY="-16")

    UpdateLayoutConfig($c4ShapeInRow="3", $c4BoundaryInRow="1")
```

## Quick start

### Option 1: Browser-only (Chrome on host + `sbx` — ZERO Python / `uv` / Node.js on host!)

1. Start vanilla Chrome on your host with a custom state folder and CDP port:
   ```powershell
   & "C:\Program Files\Google\Chrome\Application\chrome.exe" `
     --user-data-dir="$PWD\.host-browser" `
     --remote-debugging-address=127.0.0.1 `
     --remote-debugging-port=9222 `
     --no-first-run --no-default-browser-check
   ```
2. Allow `ghcr.io/zubtsov/` kits once and run the sandbox:
   ```bash
   sbx settings set kit.allowedSources '["docker.io/","dhi.io/","ghcr.io/zubtsov/"]'
   sbx run ghcr.io/zubtsov/my-pi:latest .
   ```

### macOS / Linux setup (Homebrew)

[`run.ps1`](run.ps1) is Windows PowerShell only. On macOS/Linux run [`scripts/launch-locally.sh`](scripts/launch-locally.sh), which installs `sbx` if missing, signs in, starts host Chrome with a persistent CDP profile, reads the provider API key from `.env` (parsed, never sourced) into the `sbx` secret store, creates the sandbox from `ghcr.io/zubtsov/my-pi:latest`, allows the provider host, configures Pi for the selected provider (default `meta/muse-ember-1.1`; `PROVIDER=deepseek` selects `deepseek/deepseek-flash`), starts Pi Web and opens it.

```bash
scripts/launch-locally.sh
```

To switch a running sandbox to the latest published image, recreate it:

```bash
scripts/launch-locally.sh --recreate
# or without the flag:
RECREATE=1 scripts/launch-locally.sh
```

`--recreate` stops and removes the existing sandbox (`sbx rm --force`), then `sbx create` pulls the current image and recreates it. Manual equivalents: `sbx stop my-pi` (stop only), `sbx rm --force my-pi` (remove), then rerun the launcher. Remove deletes sandbox-local `~/.pi` state; host workspace files are untouched. On Windows, pass `-Recreate` to `run.ps1` for the same behavior.

Pass `--build` to build and use the local repository kit (`set.yaml`) instead of the published `KIT` image:

```bash
scripts/launch-locally.sh --build --recreate
```

Both `scripts/launch-locally.sh` and `run.ps1` re-sync `~/.pi/agent/SYSTEM.md` and the `agent-context@2` guidance in `~/.pi/agent/AGENTS.md` from `set.yaml` into an existing sandbox on each run, so prompt updates appear on the next launch without recreating the sandbox.

Everything is defaulted and overridable via environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `WORKSPACE` | `$PWD` | Project directory mounted into the sandbox |
| `SANDBOX` | `my-pi` | Sandbox name |
| `KIT` | `ghcr.io/zubtsov/my-pi:latest` | Kit image reference (or local kit directory, e.g. `./`) |
| `BUILD` | `0` | `1` (or `--build`) builds and uses the local repository kit instead of `KIT` |
| `RECREATE` | `0` | `1` (or `--recreate`) stops/removes the sandbox first, then recreates it from the current image |
| `BROWSER_PORT` | `9222` | Host Chrome CDP port |
| `BROWSER_PROFILE` | `$WORKSPACE/.host-browser` | Chrome profile directory |
| `CHROME_BIN` | auto-detect | Chrome executable |
| `NO_CHROME` | `0` | `1` skips starting Chrome when no CDP endpoint exists |
| `ALLOW_FOREIGN_CDP` | `0` | Bash launcher: `1` allows attaching to an existing CDP endpoint from another profile (unsafe) |
| `ENV_FILE` | `$WORKSPACE/.env` | File to read the API key from |
| `PROVIDER` | `meta` | Pi provider (`meta`, `deepseek`, `openai`, `anthropic`, `google`, `openrouter`, `groq`, `xai`) |
| `MODEL` | preset (`muse-ember-1.1`, `deepseek-flash`) | Pi model; required for providers without a preset |
| `API_KEY_ENV` / `META_KEY_ENV` | per provider (`META_API_KEY` preferred, else `MODEL_API_KEY`; `DEEPSEEK_API_KEY`, …) | Env var read from `.env` and used as the sbx secret placeholder; `META_KEY_ENV` is also supported |
| `SECRET_HOST` / `SECRET_HEADER` | per provider (`api.meta.ai`, `api.deepseek.com`, …) / provider-aware (`Authorization`, `x-api-key`, `x-goog-api-key`) | Custom secret target |
| `MODEL_PROVIDER_HOST` | `$SECRET_HOST` | Host allowed in the sandbox network policy (kit arg and sbx policy) |
| `SKIP_SECRET` | `0` | `1` reuses the existing sbx secret |
| `POLICY_PRESET` | `balanced` | Global sbx policy on first run |
| `POLICY_ALLOW` | `$MODEL_PROVIDER_HOST` | Extra egress hosts (space-separated, no wildcard) |
| `PI_WEB` / `PI_WEB_PORT` / `UI_PORT` | `1` / `30141` / `30141` | Pi Web toggle and ports |
| `PI_WEB_PDF_PROXY` | `1` | Set `0` to launch Pi Web directly without the PDF staging proxy |
| `PI_WEB_ALLOWED_HOSTS` | `127.0.0.1,localhost` | Extra hostnames accepted by Pi Web |
| `PI_WEB_LOG` | `$TMPDIR/my-pi-piweb-$SANDBOX.log` | Pi Web log file |
| `OPEN_UI` | `1` | Open Pi Web after launch |
| `ATTACH` | `0` | `1` attaches to the Pi TUI (`sbx run --name $SANDBOX`) |

Notes:

- The `anthropic` credential warning during `sbx create` is harmless when using a custom provider secret such as Meta or DeepSeek.
- In non-interactive `sbx exec`, close stdin for `pi -p` runs: `sbx exec my-pi bash -lc 'pi -p "..."' < /dev/null`.
- The bash launcher does not start the voice containers (`run.ps1`): `ghcr.io/zubtsov/local-speech-server` and `ghcr.io/zubtsov/pi-web-voice` are currently `linux/amd64` only.

### Option 2: Full stack with Voice UI one-liner (`run.ps1`) — Docker & Chrome only on host!

Run the full public MIT stack (`ghcr.io/zubtsov/my-pi:latest` + vanilla host Chrome + GPU-capable `ghcr.io/zubtsov/local-speech-server:latest` + `ghcr.io/zubtsov/pi-web-voice:latest`) on Windows PowerShell with **no git clone, Python, `uv`, or Node.js required on the host**:

```powershell
irm https://raw.githubusercontent.com/zubtsov/docker-sbx-my-pi/main/run.ps1 | iex
```

Voice models are not baked into the container images — they download lazily on first run into persistent Docker volumes (`my-pi-speech-data` and `my-pi-voice-data`). Defaults are `tinyasr` for STT, English (`en`) for recognition and spoken replies, and `en_GB-jarvis-high` as the default English Piper voice. Pass `-NoGpu` to force CPU mode. Pass `-Recreate` to stop and remove the existing sandbox and recreate it from the latest published image. Pressing `Ctrl+C` or closing the PowerShell window automatically stops all voice containers, stops the sandbox (`sbx stop`), unpublishes its `pi-web` port mappings, and closes the profile's Chrome window via a detached cleanup watchdog. If any container, sandbox `pi-web`, or host Chrome window was left hanging from an earlier run, the next launch automatically attaches to it cleanly. Sandbox, Docker volumes, and Chrome profile state (`<workspace>\.host-browser`) are preserved and restart automatically on the next launch.

### Restarting host Chrome if you accidentally close it

Run this from your workspace folder in PowerShell to relaunch vanilla Chrome with the same persistent profile and CDP port (no need to restart the sandbox or `run.ps1`):

```powershell
$d = "$PWD\.host-browser"
Remove-Item "$d\DevToolsActivePort","$d\SingletonLock","$d\SingletonCookie","$d\SingletonSocket","$d\lockfile" -Force -ErrorAction SilentlyContinue
Start-Process "C:\Program Files\Google\Chrome\Application\chrome.exe" -ArgumentList @(
  "--user-data-dir=`"$d`"",
  "--remote-debugging-address=127.0.0.1",
  "--remote-debugging-port=9222",
  "--no-first-run",
  "--no-default-browser-check",
  "--disable-search-engine-choice-screen",
  "--disable-background-mode",
  "--start-maximized",
  "about:blank"
)
```

Replace `9222` if you overrode `host_browser_port` / `-BrowserPort`, or replace `$PWD\.host-browser` with the path to your workspace's `.host-browser` folder if running from another directory. Your cookies and logins are preserved, and `host-browser` MCP reconnects on the next tool call (or run `/mcp` in Pi if needed).

### Kit arguments (`set.yaml`)

| Kit arg | Default | Description |
|---|---|---|
| `host_browser_port` | `9222` | Host TCP port where vanilla Chrome listens (`--remote-debugging-port`) |
| `click_delay_min` | `1.0` | Minimum random pause (seconds) between consecutive clicks/navigations on the same website origin |
| `click_delay_max` | `2.0` | Maximum random pause (seconds) between consecutive clicks/navigations on the same website origin |
| `js_wait_timeout` | `5.0` | Maximum seconds to wait after navigations/clicks/Enter for dynamic JS content (e.g. Google AI Overview, SPAs) to settle (`0` disables) |
| `js_wait_quiet` | `0.8` | Quiet DOM/resource window (seconds) after `document.readyState === "complete"` before returning early |
| `model_provider_host` | `api.meta.ai` | LLM provider API host allowed in the sandbox network policy (e.g. `api.meta.ai`, `api.deepseek.com`, `api.openai.com`) |

Override when running multiple isolated instances:

```bash
sbx create --name my-pi-2 --kit-arg host_browser_port=9223 ghcr.io/zubtsov/my-pi:latest /path/to/workspace
```

### Configurable model providers (Meta, DeepSeek, …)

Pi ships built-in providers such as `meta`, `deepseek`, `anthropic`, `openai`, `google`, `openrouter`, `groq` and `xai`. The launchers store your key as a custom `sbx` secret, allow the provider host through the sandbox network policy, and point Pi at the chosen provider and model.

**Meta (`muse-ember-1.1`, default):** (prompts securely so the token is not saved to PowerShell history)

```powershell
$t = Read-Host "Meta API token" -AsSecureString; [Net.NetworkCredential]::new('', $t).Password | sbx secret set-custom --host api.meta.ai --env META_API_KEY --header Authorization --value-stdin; Remove-Variable t
```

```bash
# .env contains MODEL_API_KEY=... or META_API_KEY=...
scripts/launch-locally.sh
```

**DeepSeek (`deepseek-flash` / `deepseek-v4-pro`):**

```powershell
$t = Read-Host "DeepSeek API token" -AsSecureString; [Net.NetworkCredential]::new('', $t).Password | sbx secret set-custom --host api.deepseek.com --env DEEPSEEK_API_KEY --header Authorization --value-stdin; Remove-Variable t
.\run.ps1 -Provider deepseek -Model deepseek-flash
```

```bash
# .env contains DEEPSEEK_API_KEY=...
PROVIDER=deepseek scripts/launch-locally.sh
# or another model:
PROVIDER=deepseek MODEL=deepseek-v4-pro scripts/launch-locally.sh
```

**Other built-in providers** (e.g. OpenAI — set `MODEL` when the provider has no preset):

```bash
PROVIDER=openai MODEL=<model-id> scripts/launch-locally.sh
```

`scripts/launch-locally.sh` presets `MODEL`, `API_KEY_ENV` and `SECRET_HOST`/`MODEL_PROVIDER_HOST` per provider; override any of them (see the table above). The key is read from `$ENV_FILE` or the environment (never sourced) and stored with `--value-stdin`. The provider host is allowed through the kit's `model_provider_host` argument (when the kit declares it) and an explicit `sbx policy allow network` rule.

`run.ps1` accepts `-Provider`, `-Model`, `-ApiKeyEnv` (`-MetaApiKeyEnv` is a legacy alias) and `-ProviderHost` for providers outside the built-in presets. Without flags it auto-detects a matching custom secret (`meta`, `deepseek`, and other common provider hosts) when no `anthropic` service secret exists, skips the interactive `sbx create` Anthropic prompt (`--no-input`), and configures Pi's `~/.pi/agent/settings.json` and `~/.pi/agent/models.json`. It also passes the provider host as the kit's `model_provider_host` argument (when the kit declares it) and adds it to the sandbox network policy.

Compatibility with existing setups: the env var names stay as before where they existed — `META_KEY_ENV` (alias of `API_KEY_ENV`), `MODEL_API_KEY`/`META_API_KEY` for Meta, and `run.ps1 -MetaApiKeyEnv`. Meta presets prefer `META_API_KEY` when present and fall back to `MODEL_API_KEY`. Native provider env vars (`META_API_KEY`, `DEEPSEEK_API_KEY`, `OPENAI_API_KEY`, …) work without a `models.json` entry; custom env names are wired through `~/.pi/agent/models.json`.

## Local development

Build and push the kit set (defaults to `ghcr.io/zubtsov/my-pi:latest`, `linux/amd64,linux/arm64`):

```bash
scripts/build-image.sh
```

Overrides: `REGISTRY` (default `ghcr.io/zubtsov`), `IMAGE` (`my-pi`), `TAG` (`latest`), `PLATFORMS` (`linux/amd64,linux/arm64`), `PUSH` (`1`; `0` loads a single platform locally with `--load`), `BUILDER` (auto-creates `sbx-kit` with the `docker-container` driver and OCI export support), `DESCRIPTOR` (`set.yaml`), `CONTEXT` (repo root), `EXTRA_ARGS`.

The [publish workflow](.github/workflows/publish.yml) builds and pushes only from `main`: it publishes the multi-arch kit set to `ghcr.io/zubtsov/my-pi:latest` (and `sha-<sha>`). The `ghcr.io/zubtsov/sbx-pi-web:latest` mixin is published from [`zubtsov/docker-sbx-pi-web`](https://github.com/zubtsov/docker-sbx-pi-web).

## Adding more mixins

Append additional v3 `kind: mixin` OCI references under `kits:` in [`set.yaml`](set.yaml) and bump `version`. Pushes to `main` automatically publish updated multi-arch artifacts to `ghcr.io/zubtsov/my-pi` via [`.github/workflows/publish.yml`](.github/workflows/publish.yml).

## License

MIT — see [LICENSE](LICENSE).
