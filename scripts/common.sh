# shellcheck shell=bash
# Shared helpers for the my-pi host scripts.

log() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

http_up() {
  curl -fsS -o /dev/null --max-time 2 "$1" >/dev/null 2>&1
}

pi_web_has_pdf_proxy() {
  curl -s -D - -o /dev/null --max-time 2 "$1" 2>/dev/null | tr -d '\r' | grep -qi '^x-my-pi-pdf-proxy: *1$'
}

cdp_profile_matches() {
  local port="$1" expected="$2" lines cmdline required_port actual_dir actual_norm expected_norm
  [ -n "$port" ] && [ -n "$expected" ] || return 1
  expected_norm="$(cd "$expected" 2>/dev/null && pwd -P || printf '%s' "$expected")"
  expected_norm="${expected_norm%/}"
  lines="$(ps -axww -o command= 2>/dev/null || true)"
  [ -n "$lines" ] || return 1
  while IFS= read -r cmdline; do
    case "$cmdline" in
      *chrome*|*Chrome*|*chromium*) ;;
      *) continue ;;
    esac
    if ! printf '%s\n' "$cmdline" | grep -Eq -- "--remote-debugging-port(=|[[:space:]])${port}([[:space:]]|\$)"; then
      continue
    fi
    if [[ "$cmdline" =~ --user-data-dir=\"([^\"]+)\" ]]; then
      actual_dir="${BASH_REMATCH[1]}"
    elif [[ "$cmdline" =~ --user-data-dir=\'([^\']+)\' ]]; then
      actual_dir="${BASH_REMATCH[1]}"
    elif [[ "$cmdline" == *--user-data-dir=* ]]; then
      actual_dir="${cmdline#*--user-data-dir=}"
      actual_dir="${actual_dir%% --*}"
      actual_dir="${actual_dir% }"
      actual_dir="${actual_dir%\"}"
      actual_dir="${actual_dir#\"}"
      actual_dir="${actual_dir%\'}"
      actual_dir="${actual_dir#\'}"
    elif [[ "$cmdline" == *"--user-data-dir "* ]]; then
      actual_dir="${cmdline#*--user-data-dir }"
      actual_dir="${actual_dir%% --*}"
      actual_dir="${actual_dir% }"
      actual_dir="${actual_dir%\"}"
      actual_dir="${actual_dir#\"}"
      actual_dir="${actual_dir%\'}"
      actual_dir="${actual_dir#\'}"
    else
      continue
    fi
    actual_norm="$(cd "$actual_dir" 2>/dev/null && pwd -P || printf '%s' "$actual_dir")"
    actual_norm="${actual_norm%/}"
    if [ -n "$actual_norm" ] && { [ "$actual_norm" = "$expected_norm" ] || [ "$actual_norm" = "${expected%/}" ]; }; then
      return 0
    fi
  done <<< "$lines"
  return 1
}

cdp_up() {
  curl -fsS --max-time 1 "http://127.0.0.1:$1/json/version" >/dev/null 2>&1
}

urlencode() {
  local LC_ALL=C s="$1" i c
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) printf '%s' "$c" ;;
      *) printf '%%%02X' "'$c" ;;
    esac
  done
}

# Reads KEY=value from an env file without sourcing (no code execution).
# Strips optional "export ", surrounding quotes, and trailing CR.
read_env_value() {
  local key="$1" file="$2" line value
  case "$key" in
    ''|*[!A-Za-z0-9_]*) die "invalid environment variable name: $key" ;;
  esac
  [ -f "$file" ] || return 1
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" "$file" | tail -n 1 || true)"
  [ -n "$line" ] || return 1
  value="${line#*=}"
  value="${value%$'\r'}"
  case "$value" in
    \"*\") value="${value#\"}"; value="${value%\"}" ;;
    \'*\') value="${value#\'}"; value="${value%\'}" ;;
  esac
  printf '%s' "$value"
}
