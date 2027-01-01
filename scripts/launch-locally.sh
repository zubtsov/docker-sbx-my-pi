#!/usr/bin/env bash
# Launch the my-pi sandbox locally on macOS or Linux.
#
# Environment overrides:
#   WORKSPACE         Project directory to mount       (default: current directory)
#   SANDBOX           Sandbox name                     (default: my-pi)
#   KIT               Sandbox kit reference/image      (default: ghcr.io/zubtsov/my-pi:latest)
#   BUILD             1 = build and use the local repository kit instead of KIT (default: 0)
#   RECREATE          1 = stop/remove the existing sandbox and recreate it from the current image (default: 0)
#   BROWSER_PORT      Host Chrome CDP port             (default: 9222)
#   BROWSER_PROFILE   Chrome profile directory         (default: $WORKSPACE/.host-browser)
#   CHROME_BIN        Chrome executable                (default: auto-detect)
#   NO_CHROME         1 = do not launch Chrome when no CDP endpoint exists (default: 0)
#   ALLOW_FOREIGN_CDP 1 = allow attaching to an existing CDP endpoint from another profile (unsafe, default: 0)
#   ENV_FILE          File holding the API key         (default: $WORKSPACE/.env)
#   PROVIDER          Pi provider (meta, deepseek, ...)(default: meta)
#   MODEL             Pi default model                 (default: provider preset; required for unknown providers)
#   API_KEY_ENV       Key/env var name for the secret  (default: provider preset; META_KEY_ENV also supported)
#   SECRET_HOST       Secret target host               (default: provider preset)
#   MODEL_PROVIDER_HOST Host for provider egress       (default: $SECRET_HOST)
#   SECRET_HEADER     Secret header                    (default: provider-aware Authorization/x-api-key/x-goog-api-key)
#   SKIP_SECRET       1 = do not update the sbx secret (default: 0)
#   POLICY_PRESET     Global policy preset on first run (default: balanced)
#   POLICY_ALLOW      Extra hosts to allow (space-sep) (default: $MODEL_PROVIDER_HOST)
#   PI_WEB            1 = start and publish Pi Web     (default: 1)
#   PI_WEB_PORT       Pi Web port inside the sandbox   (default: 30141)
#   PI_WEB_LOG        Host log file for Pi Web         (default: $TMPDIR/my-pi-piweb-$SANDBOX.log)
#   VOICE             1 = run the Voice gateway stack   (default: 1, as run.ps1 does)
#   UI_PORT           Host port for the Voice gateway  (default: 7860)
#   SPEECH_PORT       Host port for local-speech-server (default: 7900)
#   STT_MODEL         Speech-to-text model             (default: tinyasr)
#   TTS_ENGINE        Text-to-speech engine            (default: piper)
#   SPEECH_IMAGE      local-speech-server image        (default: ghcr.io/zubtsov/local-speech-server:latest)
#   VOICE_IMAGE       pi-web-voice gateway image       (default: ghcr.io/zubtsov/pi-web-voice:latest)
#   SPEECH_VOLUME     Speech model volume              (default: my-pi-speech-data)
#   VOICE_VOLUME      Gateway state volume             (default: my-pi-voice-data)
#   NO_GPU            1 = run local-speech-server on CPU even on a GPU host (default: 0)
#   VOICE_PLATFORM    Docker --platform for the voice containers (default: the host arch; :whisper-cuda is linux/amd64)
#   OPEN_UI           1 = open Pi Web in a browser     (default: 1)
#   ATTACH            1 = attach to Pi TUI when done   (default: 0)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=common.sh disable=SC1091
. "$SCRIPT_DIR/common.sh"
# shellcheck source=voice-stack.sh disable=SC1091
. "$SCRIPT_DIR/voice-stack.sh"


WORKSPACE="${WORKSPACE:-$PWD}"
[ -d "$WORKSPACE" ] || die "workspace not found: $WORKSPACE"
WORKSPACE="$(cd "$WORKSPACE" && pwd)"

BUILD="${BUILD:-0}"
RECREATE="${RECREATE:-0}"
for arg in "$@"; do
  case "$arg" in
    --build) BUILD=1 ;;
    --recreate) RECREATE=1 ;;
    *) die "unknown option: $arg" ;;
  esac
done

SANDBOX="${SANDBOX:-my-pi}"
if [ "$BUILD" = "1" ]; then
  KIT="$REPO_ROOT"
else
  KIT="${KIT:-ghcr.io/zubtsov/my-pi:latest}"
fi
if [ -d "$KIT" ]; then
  KIT="$(cd "$KIT" && pwd)"
fi
KIT_ALLOWED_SOURCES="${KIT_ALLOWED_SOURCES:-[\"docker.io/\",\"dhi.io/\",\"ghcr.io/zubtsov/\"]}"

BROWSER_PORT="${BROWSER_PORT:-9222}"
BROWSER_PROFILE="${BROWSER_PROFILE:-$WORKSPACE/.host-browser}"
NO_CHROME="${NO_CHROME:-0}"

ENV_FILE="${ENV_FILE:-$WORKSPACE/.env}"
PROVIDER="${PROVIDER:-meta}"
SKIP_SECRET="${SKIP_SECRET:-0}"

provider_default_model() {
  case "$1" in
    meta) printf '%s' "muse-ember-1.1" ;;
    deepseek) printf '%s' "deepseek-flash" ;;
    *) printf '' ;;
  esac
}

provider_default_host() {
  case "$1" in
    meta) printf '%s' "api.meta.ai" ;;
    deepseek) printf '%s' "api.deepseek.com" ;;
    anthropic) printf '%s' "api.anthropic.com" ;;
    openai) printf '%s' "api.openai.com" ;;
    google) printf '%s' "generativelanguage.googleapis.com" ;;
    openrouter) printf '%s' "openrouter.ai" ;;
    groq) printf '%s' "api.groq.com" ;;
    xai) printf '%s' "api.x.ai" ;;
    *) printf '' ;;
  esac
}

provider_default_key_env() {
  case "$1" in
    meta) printf '%s' "MODEL_API_KEY" ;;
    deepseek) printf '%s' "DEEPSEEK_API_KEY" ;;
    anthropic) printf '%s' "ANTHROPIC_API_KEY" ;;
    openai) printf '%s' "OPENAI_API_KEY" ;;
    google) printf '%s' "GEMINI_API_KEY" ;;
    openrouter) printf '%s' "OPENROUTER_API_KEY" ;;
    groq) printf '%s' "GROQ_API_KEY" ;;
    xai) printf '%s' "XAI_API_KEY" ;;
    *) printf '%s_API_KEY' "$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')" ;;
  esac
}

provider_native_key_env() {
  case "$1" in
    meta) printf '%s' "META_API_KEY" ;;
    deepseek) printf '%s' "DEEPSEEK_API_KEY" ;;
    anthropic) printf '%s' "ANTHROPIC_API_KEY" ;;
    openai) printf '%s' "OPENAI_API_KEY" ;;
    google) printf '%s' "GEMINI_API_KEY" ;;
    openrouter) printf '%s' "OPENROUTER_API_KEY" ;;
    groq) printf '%s' "GROQ_API_KEY" ;;
    xai) printf '%s' "XAI_API_KEY" ;;
    *) printf '' ;;
  esac
}

provider_default_secret_header() {
  case "$1" in
    anthropic) printf '%s' "x-api-key" ;;
    google) printf '%s' "x-goog-api-key" ;;
    *) printf '%s' "Authorization" ;;
  esac
}

NATIVE_KEY_ENV="$(provider_native_key_env "$PROVIDER")"
MODEL="${MODEL:-$(provider_default_model "$PROVIDER")}"
[ -n "$MODEL" ] || die "MODEL is required for provider '$PROVIDER' (set MODEL=...)"
if [ -z "${API_KEY_ENV:-}" ]; then
  if [ -n "${META_KEY_ENV:-}" ]; then
    API_KEY_ENV="$META_KEY_ENV"
  elif [ "$PROVIDER" = "meta" ] && { [ -n "${META_API_KEY:-}" ] || read_env_value META_API_KEY "$ENV_FILE" >/dev/null 2>&1; }; then
    API_KEY_ENV="META_API_KEY"
  else
    API_KEY_ENV="$(provider_default_key_env "$PROVIDER")"
  fi
fi
SECRET_HOST="${SECRET_HOST:-$(provider_default_host "$PROVIDER")}"
[ -n "$SECRET_HOST" ] || die "SECRET_HOST is required for provider '$PROVIDER' (set SECRET_HOST=api.example.com)"
SECRET_HEADER="${SECRET_HEADER:-$(provider_default_secret_header "$PROVIDER")}"
MODEL_PROVIDER_HOST="${MODEL_PROVIDER_HOST:-$SECRET_HOST}"

case "$API_KEY_ENV" in
  ''|*[!A-Za-z0-9_]*) die "invalid API_KEY_ENV: $API_KEY_ENV" ;;
esac

POLICY_PRESET="${POLICY_PRESET:-balanced}"
POLICY_ALLOW="${POLICY_ALLOW:-$MODEL_PROVIDER_HOST}"

PI_WEB="${PI_WEB:-1}"
PI_WEB_PDF_PROXY="${PI_WEB_PDF_PROXY:-1}"
PI_WEB_PORT="${PI_WEB_PORT:-30141}"
VOICE="${VOICE:-1}"
UI_PORT="${UI_PORT:-7860}"
PI_WEB_LOG="${PI_WEB_LOG:-${TMPDIR:-/tmp}/my-pi-piweb-$SANDBOX.log}"
PI_WEB_ALLOWED_HOSTS="${PI_WEB_ALLOWED_HOSTS:-127.0.0.1,localhost,host.docker.internal}"
PI_WEB_HOST_PORT=0
OPEN_UI="${OPEN_UI:-1}"
ATTACH="${ATTACH:-0}"

ensure_sbx() {
  if command -v sbx >/dev/null 2>&1; then
    return
  fi
  require_cmd brew
  log "Installing Docker Sandboxes CLI via Homebrew"
  brew trust docker/tap
  brew install docker/tap/sbx
}

ensure_login() {
  if sbx ls >/dev/null 2>&1; then
    return
  fi
  log "Signing in to Docker Sandboxes"
  sbx login
}

ensure_kit_sources() {
  local current prefix missing=0
  current="$(sbx settings get kit.allowedSources 2>/dev/null || true)"
  for prefix in docker.io/ ghcr.io/zubtsov/; do
    case "$current" in
      *"\"$prefix\""*) ;;
      *) missing=1 ;;
    esac
  done
  if [ "$missing" = "0" ]; then
    return
  fi
  log "Allowing kit sources: $KIT_ALLOWED_SOURCES"
  sbx settings set kit.allowedSources "$KIT_ALLOWED_SOURCES" >/dev/null
}

find_chrome() {
  local candidate
  if [ -n "${CHROME_BIN:-}" ]; then
    printf '%s' "$CHROME_BIN"
    return 0
  fi
  for candidate in \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
    google-chrome google-chrome-stable chromium chromium-browser; do
    if command -v "$candidate" >/dev/null 2>&1; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

ensure_chrome() {
  if cdp_up "$BROWSER_PORT"; then
    if cdp_profile_matches "$BROWSER_PORT" "$BROWSER_PROFILE"; then
      log "Using existing host Chrome CDP on 127.0.0.1:$BROWSER_PORT"
      return
    fi
    if [ "${ALLOW_FOREIGN_CDP:-0}" = "1" ]; then
      warn "Using existing CDP endpoint on port $BROWSER_PORT even though it does not match profile '$BROWSER_PROFILE' (ALLOW_FOREIGN_CDP=1)"
      return
    fi
    die "Port $BROWSER_PORT already serves a CDP endpoint that does not belong to '$BROWSER_PROFILE' (refusing to attach to another Chrome profile). Close it, set BROWSER_PORT to another port, or explicitly set ALLOW_FOREIGN_CDP=1."
  fi
  if [ "$NO_CHROME" = "1" ]; then
    warn "NO_CHROME=1 and no Chrome CDP on port $BROWSER_PORT"
    return
  fi
  local chrome
  chrome="$(find_chrome)" || die "Google Chrome not found; install it or set CHROME_BIN"
  mkdir -p "$BROWSER_PROFILE"
  log "Starting host Chrome (profile $BROWSER_PROFILE, CDP 127.0.0.1:$BROWSER_PORT)"
  nohup "$chrome" \
    --user-data-dir="$BROWSER_PROFILE" \
    --remote-debugging-port="$BROWSER_PORT" \
    --remote-debugging-address=127.0.0.1 \
    --no-first-run --no-default-browser-check \
    --disable-search-engine-choice-screen --disable-background-mode \
    "about:blank" </dev/null >/dev/null 2>&1 &
  local _
  for _ in $(seq 1 20); do
    if cdp_up "$BROWSER_PORT"; then
      log "Chrome CDP ready on 127.0.0.1:$BROWSER_PORT"
      return
    fi
    sleep 0.5
  done
  die "Chrome CDP did not become ready on port $BROWSER_PORT"
}

ensure_secret() {
  if [ "$SKIP_SECRET" = "1" ]; then
    log "Skipping sbx secret update (SKIP_SECRET=1)"
    return
  fi
  local key=""
  if [ -n "${!API_KEY_ENV:-}" ]; then
    key="${!API_KEY_ENV}"
  elif key="$(read_env_value "$API_KEY_ENV" "$ENV_FILE" 2>/dev/null)"; then
    :
  else
    key=""
  fi

  if [ -n "$key" ]; then
    if [ -f "$ENV_FILE" ]; then
      local mode
      mode="$(stat -f '%Lp' "$ENV_FILE" 2>/dev/null || stat -c '%a' "$ENV_FILE" 2>/dev/null || true)"
      case "$mode" in
        ''|*00) ;;
        *) warn "$ENV_FILE has mode $mode; consider: chmod 600 \"$ENV_FILE\"" ;;
      esac
    fi
    printf '%s' "$key" | sbx secret set-custom \
      --host "$SECRET_HOST" --env "$API_KEY_ENV" --header "$SECRET_HEADER" --value-stdin >/dev/null
    unset key
    log "Stored $API_KEY_ENV as an sbx custom secret for $SECRET_HOST"
    return
  fi

  local secrets
  secrets="$(sbx secret ls 2>/dev/null || true)"
  if [[ "$secrets" == *"$API_KEY_ENV"* && "$secrets" == *"$SECRET_HOST"* ]]; then
    log "Using existing sbx secret $API_KEY_ENV for $SECRET_HOST"
    return
  fi
  die "no $API_KEY_ENV found in $ENV_FILE or the environment; set it or pass SKIP_SECRET=1"
}

sandbox_exists() {
  sbx inspect "$SANDBOX" >/dev/null 2>&1
}

sandbox_running() {
  local info
  info="$(sbx inspect "$SANDBOX" 2>/dev/null || true)"
  [[ "$info" =~ State:[[:space:]]+running ]]
}

# Published port mappings as "host_ip:host_port->sandbox_port/protocol".
sandbox_published_ports() {
  sbx inspect --format json "$SANDBOX" 2>/dev/null |
    grep -o '"[0-9.]*:[0-9][0-9]*->[0-9][0-9]*/tcp[46]*"' | tr -d '"' || true
}

# Host loopback port currently published for sandbox port $PI_WEB_PORT, if any.
pi_web_published_host_port() {
  local spec
  while IFS= read -r spec; do
    case "$spec" in
      *"->${PI_WEB_PORT}/"*)
        spec="${spec#*:}"
        printf '%s' "${spec%%->*}"
        return 0
        ;;
    esac
  done <<< "$(sandbox_published_ports)"
  return 0
}

unpublish_pi_web_ports() {
  local spec
  while IFS= read -r spec; do
    case "$spec" in
      *"->${PI_WEB_PORT}/"*)
        log "Unpublishing stale port mapping $spec"
        spec="${spec#*:}"
        sbx port unpublish "$SANDBOX" "${spec%%->*}:${spec#*->}" >/dev/null 2>&1 || true
        ;;
    esac
  done <<< "$(sandbox_published_ports)"
}

tcp_port_in_use() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") >/dev/null 2>&1
}

# The first loopback port from $1 that nothing is listening on.
find_free_loopback_port() {
  local port="$1" tries=0
  while [ "$tries" -lt 50 ]; do
    if ! tcp_port_in_use "$port"; then
      printf '%s' "$port"
      return 0
    fi
    port=$((port + 1))
    tries=$((tries + 1))
  done
  die "no free loopback port found in $1..$((port - 1))"
}

kit_declares_arg() {
  local name="$1" info
  info="$(sbx kit inspect "$KIT" --format json 2>/dev/null || true)"
  [[ "$info" == *"\"$name\""* ]]
}

ensure_sandbox() {
  if [ "$RECREATE" = "1" ] && sandbox_exists; then
    log "Stopping and removing existing sandbox '$SANDBOX' for a fresh image (RECREATE=1)"
    sbx rm --force "$SANDBOX" >/dev/null
  fi
  if sandbox_exists; then
    log "Using existing sandbox '$SANDBOX'"
    if ! sandbox_running; then
      log "Starting sandbox '$SANDBOX'"
      sbx run --name "$SANDBOX" --detach >/dev/null
    fi
    return
  fi
  local kit_args=(--kit-arg "host_browser_port=$BROWSER_PORT")
  if kit_declares_arg model_provider_host; then
    kit_args+=(--kit-arg "model_provider_host=$MODEL_PROVIDER_HOST")
  fi
  log "Creating sandbox '$SANDBOX' from $KIT (workspace $WORKSPACE)"
  sbx create --name "$SANDBOX" --no-input --no-progress \
    "${kit_args[@]}" \
    "$KIT" "$WORKSPACE"
}

ensure_policy() {
  local policies
  policies="$(sbx policy ls 2>/dev/null || true)"
  if ! grep -q '^local-policy' <<< "$policies"; then
    log "Initializing global network policy ($POLICY_PRESET)"
    sbx policy init "$POLICY_PRESET"
  fi
  local target check
  for target in $POLICY_ALLOW; do
    check="$(sbx policy check network --sandbox "$SANDBOX" "$target" 2>&1 || true)"
    if [[ "$check" == *"Allowed:"* ]]; then
      continue
    fi
    log "Allowing network egress: $target"
    sbx policy allow network --sandbox "$SANDBOX" "$target"
  done
}

extract_set_yaml_heredoc() {
  local marker="$1" file="$REPO_ROOT/set.yaml"
  [ -f "$file" ] || return 1
  awk -v marker="$marker" '
    { sub(/\r$/, "") }
    index($0, "cat <<") > 0 && index($0, marker) > 0 && index($0, ">") > 0 { capture=1; n=0; next }
    capture {
      if ($0 ~ ("^[ \\t]*" marker "[ \\t]*$")) {
        match($0, /^[ \\t]*/);
        indent = RLENGTH;
        prefix = substr($0, 1, indent);
        for (i = 1; i <= n; i++) {
          line = buf[i];
          if (indent > 0 && substr(line, 1, indent) == prefix) line = substr(line, indent + 1);
          print line;
        }
        found = 1;
        exit 0;
      }
      buf[++n] = $0;
    }
    END { if (!found) exit 1 }
  ' "$file"
}

extract_set_yaml_guidance() {
  local file="$REPO_ROOT/set.yaml"
  [ -f "$file" ] || return 1
  awk '
    { sub(/\r$/, "") }
    /^[ \t]*-[ \t]+type:[ \t]+com\.docker\.sandbox\/agent-context@2[ \t]*$/ { in_ctx=1; next }
    in_ctx && /^[ \t]*content:[ \t]*\|[ \t]*$/ {
      match($0, /^[ \t]*/)
      content_indent = RLENGTH
      capture = 1
      next
    }
    capture {
      if ($0 ~ /^[ \t]*$/) { buf[++n]=$0; next }
      match($0, /^[ \t]*/)
      if (RLENGTH <= content_indent) exit
      buf[++n]=$0; next
    }
    END {
      if (n == 0) exit 1
      indent = -1
      for (i = 1; i <= n; i++) {
        if (buf[i] ~ /^[ \t]*$/) continue
        match(buf[i], /^[ \t]*/)
        if (indent < 0 || RLENGTH < indent) indent = RLENGTH
      }
      if (indent < 0) indent = 0
      for (i = 1; i <= n; i++) {
        line = buf[i]
        if (line ~ /^[ \t]*$/) { print ""; continue }
        line = substr(line, indent + 1)
        if (line ~ /^[ \t]*<!--[ \t]*my-pi:guidance (start|end)[ \t]*-->[ \t]*$/) continue
        print line
      }
    }
  ' "$file"
}

sync_sandbox_prompt() {
  local system_md="" guidance="" ext_b64="" payload node_body synced
  system_md="$(extract_set_yaml_heredoc SYSTEM_MD_EOF 2>/dev/null || true)"
  guidance="$(extract_set_yaml_guidance 2>/dev/null || true)"
  if [ -z "$system_md" ] && [ -z "$guidance" ]; then
    warn "Could not find Pi prompt templates in $REPO_ROOT/set.yaml; skipping prompt sync"
    return
  fi
  if [ -f "$REPO_ROOT/pi-extensions/sandbox-prompt.js" ]; then
    ext_b64="$(base64 < "$REPO_ROOT/pi-extensions/sandbox-prompt.js" | tr -d '\r\n')"
  fi
  payload="$(printf '{"systemMd":"%s","guidance":"%s","sandbox":"%s","sandboxPromptExt":"%s"}' \
    "$(printf '%s' "$system_md" | base64 | tr -d '\r\n')" \
    "$(printf '%s' "$guidance" | base64 | tr -d '\r\n')" \
    "$(printf '%s' "$SANDBOX" | base64 | tr -d '\r\n')" \
    "$ext_b64")"
  node_body="$(cat <<'NODE'
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const decodeText = (value) => Buffer.from(String(value || ""), "base64").toString("utf8");
const systemMd = decodeText(cfg.systemMd).trim();
const guidance = decodeText(cfg.guidance).trim();
const sandboxName = decodeText(cfg.sandbox).trim() || "my-pi";
const sandboxPromptExt = decodeText(cfg.sandboxPromptExt).replace(/\r\n/g, "\n");
const agentDir = path.join(os.homedir(), ".pi", "agent");
fs.mkdirSync(agentDir, { recursive: true });
const changes = [];

if (systemMd) {
  const target = path.join(agentDir, "SYSTEM.md");
  const desired = systemMd.endsWith("\n") ? systemMd : systemMd + "\n";
  let cur = null;
  try { cur = fs.readFileSync(target, "utf8"); } catch {}
  if (cur !== desired) {
    fs.writeFileSync(target, desired, "utf8");
    changes.push("SYSTEM.md");
  }
}

const extDir = path.join(agentDir, "extensions");
const extPath = path.join(extDir, "sandbox-prompt.js");
if (sandboxPromptExt) {
  let curExt = null;
  try { curExt = fs.readFileSync(extPath, "utf8"); } catch {}
  if (curExt !== sandboxPromptExt) {
    fs.mkdirSync(extDir, { recursive: true });
    fs.writeFileSync(extPath, sandboxPromptExt, "utf8");
    changes.push("extensions/sandbox-prompt.js");
  }
}

if (guidance && fs.existsSync(extPath)) {
  const { syncAgentsFile } = await import(pathToFileURL(extPath).href);
  if (syncAgentsFile({
    agentsPath: path.join(agentDir, "AGENTS.md"),
    sandboxName,
    guidance,
  })) {
    changes.push("AGENTS.md");
  }
}

process.stdout.write(changes.join(",") + "\n");
NODE
)"
  if synced="$({ printf 'const cfg = %s;\n' "$payload"; printf '%s\n' "$node_body"; } | sbx exec -i --no-progress "$SANDBOX" bash -lc 'node --input-type=module' 2>/dev/null)"; then
    synced="$(printf '%s' "$synced" | tr -d '\r\n')"
    if [ -n "$synced" ]; then
      log "Synced Pi prompt files in sandbox '$SANDBOX': $synced"
    fi
  else
    warn "Could not sync Pi prompt files into sandbox '$SANDBOX'"
  fi
}

configure_pi() {
  log "Configuring Pi default provider $PROVIDER/$MODEL in sandbox '$SANDBOX'"
  sbx exec --no-progress \
    -e "PI_CONFIG_PROVIDER=$PROVIDER" \
    -e "PI_CONFIG_MODEL=$MODEL" \
    -e "PI_CONFIG_NATIVE_KEY_ENV=$NATIVE_KEY_ENV" \
    -e "PI_CONFIG_KEY_ENV=$API_KEY_ENV" \
    "$SANDBOX" bash -lc 'node' <<'JS'
const fs = require("fs");
const os = require("os");
const path = require("path");

const dir = path.join(os.homedir(), ".pi", "agent");
fs.mkdirSync(dir, { recursive: true });
const readJson = (file) => {
  try {
    const value = JSON.parse(fs.readFileSync(file, "utf8"));
    return value && typeof value === "object" ? value : {};
  } catch {
    return {};
  }
};

const provider = process.env.PI_CONFIG_PROVIDER || "";
const model = process.env.PI_CONFIG_MODEL || "";
const keyEnv = process.env.PI_CONFIG_KEY_ENV || "";
const nativeKeyEnv = process.env.PI_CONFIG_NATIVE_KEY_ENV || "";

if (provider && model) {
  const settingsPath = path.join(dir, "settings.json");
  const settings = readJson(settingsPath);
  if (!settings["$schema"]) settings["$schema"] = "https://pi.dev/schemas/settings.schema.json";
  settings.defaultProvider = provider;
  settings.defaultModel = model;
  fs.writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n", "utf8");
}

if (provider && keyEnv && keyEnv !== nativeKeyEnv) {
  const modelsPath = path.join(dir, "models.json");
  const models = readJson(modelsPath);
  if (!models["$schema"]) models["$schema"] = "https://pi.dev/schemas/models.schema.json";
  const providers = models.providers && typeof models.providers === "object" ? models.providers : {};
  const current = providers[provider] && typeof providers[provider] === "object" ? providers[provider] : {};
  current.apiKey = "$" + keyEnv;
  providers[provider] = current;
  models.providers = providers;
  fs.writeFileSync(modelsPath, JSON.stringify(models, null, 2) + "\n", "utf8");
} else if (provider && keyEnv && keyEnv === nativeKeyEnv) {
  const modelsPath = path.join(dir, "models.json");
  const models = readJson(modelsPath);
  const providers = models.providers && typeof models.providers === "object" ? models.providers : null;
  const current = providers && providers[provider] && typeof providers[provider] === "object" ? providers[provider] : null;
  if (
    current &&
    typeof current.apiKey === "string" &&
    current.apiKey.startsWith("$") &&
    current.apiKey !== "$" + nativeKeyEnv
  ) {
    if (!models["$schema"]) models["$schema"] = "https://pi.dev/schemas/models.schema.json";
    delete current.apiKey;
    if (Object.keys(current).length === 0) delete providers[provider];
    else providers[provider] = current;
    models.providers = providers;
    fs.writeFileSync(modelsPath, JSON.stringify(models, null, 2) + "\n", "utf8");
  }
}

console.log("configured");
JS
}

# The browser entry point: the Voice gateway when it runs, else the published pi-web.
ui_url() {
  local port="$UI_PORT"
  if [ "$VOICE" = "0" ]; then
    port="$PI_WEB_HOST_PORT"
  fi
  printf 'http://127.0.0.1:%s/?cwd=%s' "$port" "$(urlencode "$WORKSPACE")"
}

# The pi-web executable inside the sandbox, installing @agegr/pi-web on first
# use (run.ps1 Resolve-SandboxPiWebBin).
resolve_sandbox_pi_web_bin() {
  local found
  found="$(sbx exec --no-progress "$SANDBOX" bash -lc 'if command -v pi-web >/dev/null 2>&1; then command -v pi-web; elif [ -x "$HOME/.pi-web-voice-pi-web/node_modules/.bin/pi-web" ]; then echo "$HOME/.pi-web-voice-pi-web/node_modules/.bin/pi-web"; fi' 2>/dev/null | tr -d '\r' | grep . | head -1 || true)"
  if [ -n "$found" ]; then
    printf '%s' "$found"
    return 0
  fi
  log "Installing @agegr/pi-web inside sandbox '$SANDBOX' (first run only)"
  found="$(sbx exec --no-progress "$SANDBOX" bash -lc 'mkdir -p "$HOME/.pi-web-voice-pi-web" && npm install --no-audit --no-fund --prefix "$HOME/.pi-web-voice-pi-web" @agegr/pi-web >/dev/null && echo "$HOME/.pi-web-voice-pi-web/node_modules/.bin/pi-web"' 2>/dev/null | tr -d '\r' | grep -E '/pi-web$' | tail -1 || true)"
  [ -n "$found" ] || die "Could not install @agegr/pi-web inside sandbox '$SANDBOX'"
  printf '%s' "$found"
}

ensure_pi_web() {
  if [ "$PI_WEB" != "1" ]; then
    log "Skipping Pi Web (PI_WEB=0)"
    return
  fi
  PI_WEB_HOST_PORT="$(pi_web_published_host_port)"
  if [ -n "$PI_WEB_HOST_PORT" ] && http_up "http://127.0.0.1:$PI_WEB_HOST_PORT/"; then
    if [ "$PI_WEB_PDF_PROXY" = "0" ] || pi_web_has_pdf_proxy "http://127.0.0.1:$PI_WEB_HOST_PORT/"; then
      log "Attaching to running Pi Web in sandbox '$SANDBOX' (127.0.0.1:$PI_WEB_HOST_PORT -> sandbox:$PI_WEB_PORT)"
      return
    fi
    log "Pi Web on 127.0.0.1:$PI_WEB_HOST_PORT is not running the PDF staging proxy; restarting it"
  fi
  unpublish_pi_web_ports
  local pi_web_bin pdf_proxy="/home/agent/.local/bin/pi-web-pdf-proxy.mjs" use_pdf_proxy=0
  pi_web_bin="$(resolve_sandbox_pi_web_bin)"
  PI_WEB_HOST_PORT="$(find_free_loopback_port "$PI_WEB_PORT")"
  if [ "$PI_WEB_PDF_PROXY" != "0" ] && sbx exec --no-progress "$SANDBOX" test -f "$pdf_proxy" >/dev/null 2>&1; then
    use_pdf_proxy=1
    sbx exec --no-progress "$SANDBOX" node "$pdf_proxy" stop --pi-web-bin "$pi_web_bin" --port "$PI_WEB_PORT" >/dev/null 2>&1 || true
  fi
  sbx exec --no-progress "$SANDBOX" "$pi_web_bin" stop --port "$PI_WEB_PORT" >/dev/null 2>&1 || true
  log "Starting Pi Web in sandbox '$SANDBOX' (127.0.0.1:$PI_WEB_HOST_PORT -> sandbox:$PI_WEB_PORT)"
  mkdir -p "$(dirname "$PI_WEB_LOG")"
  local pi_web_env=(
    env
    PI_WEB_HOSTNAME=0.0.0.0 "PORT=$PI_WEB_PORT"
    PI_WEB_NO_OPEN=1 PI_WEB_SKIP_VERSION_CHECK=1
    "PI_WEB_ALLOWED_HOSTS=$PI_WEB_ALLOWED_HOSTS"
    PI_WEB_APP_NAME="Pi Web Voice"
  )
  local forward_var
  for forward_var in PI_NATIVE_PDF PI_NATIVE_PDF_MAX_MB PI_NATIVE_PDF_MAX_COUNT PI_NATIVE_PDF_MAX_TOTAL_MB; do
    if [ -n "${!forward_var:-}" ]; then
      pi_web_env+=("$forward_var=${!forward_var}")
    fi
  done
  if [ "$use_pdf_proxy" = "1" ]; then
    nohup sbx exec --no-progress "$SANDBOX" "${pi_web_env[@]}" \
      node "$pdf_proxy" --pi-web-bin "$pi_web_bin" --port "$PI_WEB_PORT" --hostname 0.0.0.0 --no-open \
      </dev/null >"$PI_WEB_LOG" 2>&1 &
  else
    nohup sbx exec --no-progress "$SANDBOX" "${pi_web_env[@]}" \
      "$pi_web_bin" --port "$PI_WEB_PORT" --hostname 0.0.0.0 --no-open \
      </dev/null >"$PI_WEB_LOG" 2>&1 &
  fi
  sbx port publish "$SANDBOX" "${PI_WEB_HOST_PORT}:${PI_WEB_PORT}/tcp4" >/dev/null
  local url="http://127.0.0.1:$PI_WEB_HOST_PORT/" _
  for _ in $(seq 1 60); do
    if http_up "$url"; then
      log "Pi Web ready at 127.0.0.1:$PI_WEB_HOST_PORT (sandbox port $PI_WEB_PORT)"
      return
    fi
    sleep 0.5
  done
  die "Pi Web did not become reachable at $url (see $PI_WEB_LOG)"
}

open_ui() {
  local url
  url="$(ui_url)"
  log "Pi Web UI: $url"
  if [ "$OPEN_UI" != "1" ]; then
    return
  fi
  case "$(uname -s)" in
    Darwin) open "$url" ;;
    Linux) xdg-open "$url" >/dev/null 2>&1 || true ;;
  esac
}

main() {
  ensure_sbx
  ensure_login
  ensure_kit_sources
  ensure_chrome
  ensure_secret
  ensure_sandbox
  sync_sandbox_prompt
  ensure_policy
  configure_pi
  ensure_pi_web
  if [ "$PI_WEB" = "1" ] && [ "$VOICE" != "0" ]; then
    start_voice_stack
  fi
  if [ "$PI_WEB" = "1" ]; then
    open_ui
  fi
  if [ "$ATTACH" = "1" ]; then
    log "Attaching to sandbox '$SANDBOX'"
    sbx run --name "$SANDBOX"
  else
    log "Sandbox '$SANDBOX' is running. Attach with: sbx run --name $SANDBOX"
    if [ "$PI_WEB" = "1" ] && [ "$VOICE" != "0" ]; then
      log "Stop the voice containers with: docker rm -f $VOICE_CONTAINER_NAME $SPEECH_CONTAINER_NAME"
    fi
  fi
}

main "$@"
