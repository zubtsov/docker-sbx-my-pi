# shellcheck shell=bash
# Shared helpers for the my-pi host scripts.

log() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

http_up() {
  curl -s -o /dev/null --max-time 2 "$1" >/dev/null 2>&1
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
