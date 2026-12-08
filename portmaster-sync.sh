#!/usr/bin/env bash
# portmaster-sync.sh — store and fetch portmaster-export.sh bundles in an
# S3-compatible bucket (RustFS at storage.neillans.co.uk by default).
#
# Needs only curl (>= 7.75, for --aws-sigv4), jq and sha256sum: no aws cli,
# mc or rclone on the target machine.
#
# Usage:
#   ./portmaster-sync.sh push BUNDLE.json     upload; also becomes latest.json
#   ./portmaster-sync.sh pull [-o FILE] [KEY] download (default: latest.json)
#   ./portmaster-sync.sh list                 list stored bundles
#   ./portmaster-sync.sh mkbucket             create the bucket if missing
#
# Layout in the bucket:
#   <prefix>/latest.json                       most recent push
#   <prefix>/history/<UTC timestamp>-<host>.json  every push, kept
#
# Configuration, from the environment or from the config file
# (default ~/.config/portmaster-migrate/s3.env, override with PM_S3_CONFIG):
#   PM_S3_ENDPOINT    default https://storage.neillans.co.uk
#   PM_S3_REGION      default us-east-1
#   PM_S3_BUCKET      default portmaster
#   PM_S3_PREFIX      default bundles
#   PM_S3_ACCESS_KEY  required
#   PM_S3_SECRET_KEY  required
# Keep the config file mode 600; it holds the secret key. The scripts pass
# credentials to curl on stdin, so they never appear in the process list.
#
# portmaster-export.sh --push and portmaster-import.sh --from-s3 source this
# file and call pm_s3_push / pm_s3_pull.

pm_s3_load_config() {
  local cfg="${PM_S3_CONFIG:-$HOME/.config/portmaster-migrate/s3.env}"
  if [[ -f "$cfg" ]]; then
    # Environment wins over the file: remember what's already set.
    local v saved=()
    for v in PM_S3_ENDPOINT PM_S3_REGION PM_S3_BUCKET PM_S3_PREFIX PM_S3_ACCESS_KEY PM_S3_SECRET_KEY; do
      [[ -n "${!v:-}" ]] && saved+=("$v=${!v}")
    done
    # shellcheck disable=SC1090
    source "$cfg"
    for v in "${saved[@]}"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
  fi
  PM_S3_ENDPOINT="${PM_S3_ENDPOINT:-https://storage.neillans.co.uk}"
  PM_S3_ENDPOINT="${PM_S3_ENDPOINT%/}"
  PM_S3_REGION="${PM_S3_REGION:-us-east-1}"
  PM_S3_BUCKET="${PM_S3_BUCKET:-portmaster}"
  PM_S3_PREFIX="${PM_S3_PREFIX:-bundles}"
  PM_S3_PREFIX="${PM_S3_PREFIX%/}"
  if [[ -z "${PM_S3_ACCESS_KEY:-}" || -z "${PM_S3_SECRET_KEY:-}" ]]; then
    echo "ERROR: PM_S3_ACCESS_KEY / PM_S3_SECRET_KEY not set." >&2
    echo "Put them in $cfg (mode 600) or export them." >&2
    return 1
  fi
}

# pm_s3_curl METHOD PATH [curl args...]  -> prints body, then a final line with the HTTP code
pm_s3_curl() {
  local method="$1" s3path="$2"; shift 2
  printf 'user = "%s:%s"\n' "$PM_S3_ACCESS_KEY" "$PM_S3_SECRET_KEY" |
    curl -sS -K - -X "$method" \
      --aws-sigv4 "aws:amz:${PM_S3_REGION}:s3" \
      -w '\n%{http_code}' "$@" "${PM_S3_ENDPOINT}/${s3path}"
}

_pm_s3_check() {
  # _pm_s3_check WHAT RESPONSE  -> fails unless the response code is 2xx
  local what="$1" resp="$2" code
  code="$(tail -n1 <<<"$resp")"
  if [[ "$code" != 2?? ]]; then
    echo "ERROR: $what failed (HTTP $code): $(sed '$d' <<<"$resp" | tr -d '\n' | cut -c1-300)" >&2
    return 1
  fi
}

_pm_s3_put() {
  # _pm_s3_put FILE KEY
  local file="$1" key="$2" sha resp
  sha="$(sha256sum "$file" | cut -d' ' -f1)"
  resp="$(pm_s3_curl PUT "$PM_S3_BUCKET/$key" -T "$file" \
    -H "x-amz-content-sha256: $sha" -H 'Content-Type: application/json')"
  _pm_s3_check "upload of $key" "$resp"
}

pm_s3_push() {
  local file="$1" host ts key
  jq -e '.bundle_type == "portmaster-settings-bundle"' "$file" >/dev/null 2>&1 || {
    echo "ERROR: $file doesn't look like a portmaster-export.sh bundle." >&2; return 1; }
  host="$(jq -r '.source_host // empty' "$file")"
  host="${host:-$(hostname -s)}"
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  key="$PM_S3_PREFIX/history/$ts-$host.json"
  echo "==> Uploading $file to $PM_S3_ENDPOINT/$PM_S3_BUCKET/" >&2
  _pm_s3_put "$file" "$key" || return 1
  echo "  - $key" >&2
  _pm_s3_put "$file" "$PM_S3_PREFIX/latest.json" || return 1
  echo "  - $PM_S3_PREFIX/latest.json" >&2
}

pm_s3_pull() {
  # pm_s3_pull OUTFILE [KEY]   KEY is relative to the prefix unless it starts with it
  local out="$1" key="${2:-latest.json}" resp tmp
  [[ "$key" == "$PM_S3_PREFIX/"* ]] || key="$PM_S3_PREFIX/$key"
  tmp="$(mktemp)"
  echo "==> Downloading $PM_S3_ENDPOINT/$PM_S3_BUCKET/$key" >&2
  resp="$(pm_s3_curl GET "$PM_S3_BUCKET/$key" -o "$tmp")"
  if ! _pm_s3_check "download of $key" "$resp"; then
    sed 's/^/    /' "$tmp" | head -5 >&2; rm -f "$tmp"; return 1
  fi
  if ! jq -e '.bundle_type == "portmaster-settings-bundle"' "$tmp" >/dev/null 2>&1; then
    echo "ERROR: $key isn't a portmaster-export.sh bundle." >&2; rm -f "$tmp"; return 1
  fi
  mv "$tmp" "$out"
  echo "  - saved to $out (exported $(jq -r '.exported_at // "?"' "$out") on $(jq -r '.source_host // "?"' "$out"))" >&2
}

pm_s3_list() {
  local resp
  resp="$(pm_s3_curl GET "$PM_S3_BUCKET?list-type=2&prefix=$PM_S3_PREFIX/")"
  _pm_s3_check "listing" "$resp" || return 1
  sed '$d' <<<"$resp" | sed 's#<Contents>#\n&#g' |
    sed -n 's#.*<Key>\([^<]*\)</Key>.*<LastModified>\([^<]*\)</LastModified>.*<Size>\([^<]*\)</Size>.*#\2  \3\t\1#p'
}

pm_s3_mkbucket() {
  local resp code
  resp="$(pm_s3_curl HEAD "$PM_S3_BUCKET" -I -o /dev/null)"
  code="$(tail -n1 <<<"$resp")"
  if [[ "$code" == "200" ]]; then echo "Bucket $PM_S3_BUCKET already exists." >&2; return 0; fi
  resp="$(pm_s3_curl PUT "$PM_S3_BUCKET" -H 'x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855')"
  _pm_s3_check "creating bucket $PM_S3_BUCKET" "$resp" && echo "Created bucket $PM_S3_BUCKET." >&2
}

# Run as a command only when executed, not when sourced.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  cmd="${1:-}"; shift || true
  case "$cmd" in
    push)
      [[ $# -eq 1 && -f "$1" ]] || { echo "Usage: $0 push BUNDLE.json" >&2; exit 1; }
      pm_s3_load_config; pm_s3_push "$1" ;;
    pull)
      out="portmaster-settings.json"; key=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          -o|--output) out="$2"; shift 2 ;;
          *) key="$1"; shift ;;
        esac
      done
      pm_s3_load_config; pm_s3_pull "$out" "$key" ;;
    list) pm_s3_load_config; pm_s3_list ;;
    mkbucket) pm_s3_load_config; pm_s3_mkbucket ;;
    -h|--help|"") sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "$0"; [[ -n "$cmd" ]] ;;
    *) echo "Unknown command: $cmd (try --help)" >&2; exit 1 ;;
  esac
fi
