#!/usr/bin/env bash
# portmaster-import.sh — re-apply a settings bundle produced by
# portmaster-export.sh onto a (different) machine's Portmaster install,
# via Portmaster's official local "sync" API.
#
# Requirements on the TARGET machine while running the import:
#   - Portmaster core service running and reachable at --api-url
#   - Portmaster's API must trust this process (same requirement as export):
#       temporarily enable "Development Mode" in Portmaster Settings, or
#       pass --api-key with a key created under Portmaster Settings > API.
#
# Usage:
#   ./portmaster-import.sh BUNDLE.json [options]
#   ./portmaster-import.sh --from-s3 [KEY] [options]
#
# Options:
#   --from-s3 [KEY]      Fetch the bundle from the S3 store (RustFS) instead of
#                          a local file. KEY defaults to latest.json; see
#                          `portmaster-sync.sh list` for older ones. Configured
#                          as described in portmaster-sync.sh.
#   --save FILE          With --from-s3, keep the downloaded bundle at FILE.
#   --api-url URL        Portmaster API base (default http://127.0.0.1:817)
#   --api-key KEY        API key, if not using Development Mode
#   --dry-run            Validate only; makes no changes (recommended first run)
#   --reset               Wipe an existing app profile's settings before applying
#                          the bundle's, instead of merging into them. (Global
#                          settings are always replaced in full by Portmaster.)
#   --allow-replace       Replace an existing app profile outright (name, icon,
#                          fingerprints, settings) instead of merging settings.
#   --allow-unknown        Accept settings keys this Portmaster version doesn't
#                           recognize (useful across differing Portmaster versions)
#                           instead of failing on them.
#   --skip-profiles        Only import global settings, skip per-app profiles.
#   --only PROFILE_ID      Import only this one profile id (repeatable).
#                          Omit to import every profile in the bundle.

set -euo pipefail

API_URL="http://127.0.0.1:817"
API_KEY=""
DRY_RUN=0
RESET=0
ALLOW_REPLACE=0
ALLOW_UNKNOWN=0
SKIP_PROFILES=0
ONLY_IDS=()
BUNDLE=""
FROM_S3=0
S3_KEY=""
SAVE_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --api-url) API_URL="$2"; shift 2 ;;
    --api-key) API_KEY="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --reset) RESET=1; shift ;;
    --allow-replace) ALLOW_REPLACE=1; shift ;;
    --allow-unknown) ALLOW_UNKNOWN=1; shift ;;
    --skip-profiles) SKIP_PROFILES=1; shift ;;
    --only) ONLY_IDS+=("$2"); shift 2 ;;
    --from-s3)
      FROM_S3=1; shift
      if [[ $# -gt 0 && "$1" != -* ]]; then S3_KEY="$1"; shift; fi ;;
    --save) SAVE_FILE="$2"; shift 2 ;;
    -h|--help) grep '^#' "$0" | sed 's/^#//'; exit 0 ;;
    *)
      if [[ -z "$BUNDLE" ]]; then BUNDLE="$1"; shift; else echo "Unknown argument: $1" >&2; exit 1; fi
      ;;
  esac
done

if [[ "$FROM_S3" == "1" ]]; then
  [[ -z "$BUNDLE" ]] || { echo "ERROR: give either a bundle file or --from-s3, not both." >&2; exit 1; }
  # shellcheck source=portmaster-sync.sh
  source "$(dirname "$(readlink -f "$0")")/portmaster-sync.sh"
  pm_s3_load_config
  if [[ -n "$SAVE_FILE" ]]; then
    BUNDLE="$SAVE_FILE"
  else
    BUNDLE="$(mktemp --suffix=.json)"
    trap 'rm -f "$BUNDLE"' EXIT
  fi
  pm_s3_pull "$BUNDLE" "$S3_KEY"
fi

if [[ -z "$BUNDLE" || ! -f "$BUNDLE" ]]; then
  echo "Usage: $0 BUNDLE.json [options]  (run with --help for details)" >&2
  exit 1
fi
if ! jq -e '.bundle_type == "portmaster-settings-bundle"' "$BUNDLE" >/dev/null 2>&1; then
  echo "ERROR: $BUNDLE doesn't look like a portmaster-export.sh bundle." >&2
  exit 1
fi

AUTH_HEADER=()
[[ -n "$API_KEY" ]] && AUTH_HEADER=(-H "Authorization: Bearer $API_KEY")

# Portmaster's sync API tests these flags for presence (q.Has), not value:
# "validate=false" still means validate-only. Send only the flags that are on.
qs_flags() {
  # qs_flags NAME=0|1 ...  -> "&name&other" for each flag set to 1
  local kv out=""
  for kv in "$@"; do [[ "${kv#*=}" == "1" ]] && out+="&${kv%%=*}"; done
  printf '%s' "$out"
}

echo "==> Checking Portmaster API at $API_URL" >&2
probe_code="$(curl -sS -o /dev/null -w '%{http_code}' "${AUTH_HEADER[@]}" "$API_URL/api/v1/endpoints" || true)"
if [[ "$probe_code" != "200" ]]; then
  echo "ERROR: could not reach Portmaster API (HTTP $probe_code). Is portmaster.service running?" >&2
  exit 1
fi

[[ "$DRY_RUN" == "1" ]] && echo "==> DRY RUN: validating only, no changes will be made" >&2

fail_with_auth_help() {
  echo "ERROR: Portmaster API rejected this request (unauthorized)." >&2
  echo "Enable 'Development Mode' in Portmaster Settings, or pass --api-key" >&2
  echo "with a key created under Portmaster Settings > API, then re-run." >&2
  exit 1
}

echo "==> Importing global settings" >&2
global_body="$(jq -c '.global' "$BUNDLE")"
url="$API_URL/api/v1/sync/settings/import?to=global$(qs_flags validate="$DRY_RUN" reset="$RESET" allowUnknown="$ALLOW_UNKNOWN")"
resp="$(curl -sS -X POST "${AUTH_HEADER[@]}" -H 'Content-Type: application/json' --data-raw "$global_body" -w '\n%{http_code}' "$url")"
code="$(tail -n1 <<<"$resp")"; body="$(sed '$d' <<<"$resp")"
if [[ "$code" == "403" ]]; then fail_with_auth_help; fi
if [[ "$code" != "200" ]]; then
  echo "ERROR: global settings import failed (HTTP $code): $body" >&2
  exit 1
fi
echo "  -> $body" >&2

if [[ "$SKIP_PROFILES" == "1" ]]; then
  echo "==> Skipping profiles (--skip-profiles)" >&2
else
  icount="$(jq '.internal_settings // [] | length' "$BUNDLE")"
  if [[ "$icount" -gt 0 ]]; then
    echo "==> Importing $icount built-in profile override(s)" >&2
    for i in $(seq 0 $((icount - 1))); do
      entry="$(jq -c ".internal_settings[$i]" "$BUNDLE")"
      pid="$(jq -r '.id' <<<"$entry")"
      pname="$(jq -r '.name // .id' <<<"$entry")"
      settings="$(jq -c '.settings' <<<"$entry")"

      if [[ ${#ONLY_IDS[@]} -gt 0 ]]; then
        match=0
        for want in "${ONLY_IDS[@]}"; do [[ "$want" == "$pid" ]] && match=1; done
        [[ "$match" == "0" ]] && { echo "  - skip $pid ($pname) — not in --only list" >&2; continue; }
      fi

      url="$API_URL/api/v1/sync/settings/import?to=$pid$(qs_flags validate="$DRY_RUN" reset="$RESET" allowUnknown="$ALLOW_UNKNOWN")"
      resp="$(curl -sS -X POST "${AUTH_HEADER[@]}" -H 'Content-Type: application/json' --data-raw "$settings" -w '\n%{http_code}' "$url")"
      code="$(tail -n1 <<<"$resp")"; body="$(sed '$d' <<<"$resp")"
      if [[ "$code" == "403" ]]; then fail_with_auth_help; fi
      if [[ "$code" != "200" ]]; then
        echo "  - FAILED $pid ($pname): HTTP $code: $body" >&2
        continue
      fi
      echo "  - OK $pid ($pname): $body" >&2
    done
  fi

  count="$(jq '.profiles | length' "$BUNDLE")"
  echo "==> Importing $count app profile(s)" >&2
  for i in $(seq 0 $((count - 1))); do
    prof="$(jq -c ".profiles[$i]" "$BUNDLE")"
    pid="$(jq -r '.source + "/" + .id' <<<"$prof")"
    pname="$(jq -r '.name // .id' <<<"$prof")"

    if [[ ${#ONLY_IDS[@]} -gt 0 ]]; then
      match=0
      for want in "${ONLY_IDS[@]}"; do [[ "$want" == "$pid" ]] && match=1; done
      [[ "$match" == "0" ]] && { echo "  - skip $pid ($pname) — not in --only list" >&2; continue; }
    fi

    # The profile endpoint only reads flags from the query string when there is
    # one; with an empty query it expects a JSON request wrapper instead. Always
    # send the wrapper. Profile import never merges: on an existing profile it
    # either refuses or replaces the whole profile (--allow-replace). So for a
    # profile that already exists, merge its settings in via the settings
    # import, which does merge (or wipes first with --reset).
    pm_post() {  # pm_post URL BODY -> sets code, body
      local r
      r="$(curl -sS -X POST "${AUTH_HEADER[@]}" -H 'Content-Type: application/json' --data-raw "$2" -w '\n%{http_code}' "$1")"
      code="$(tail -n1 <<<"$r")"; body="$(sed '$d' <<<"$r")"
      if [[ "$code" == "403" ]]; then fail_with_auth_help; fi
    }
    wrap() {  # wrap VALIDATE(0|1)
      jq -c --argjson v "$1" --argjson u "$ALLOW_UNKNOWN" --argjson r "$ALLOW_REPLACE" \
        '{export: ., validateOnly: ($v == 1), allowUnknown: ($u == 1), allowReplaceProfiles: ($r == 1)}' <<<"$prof"
    }
    purl="$API_URL/api/v1/sync/profile/import"

    pm_post "$purl" "$(wrap 1)"
    if [[ "$code" != "200" ]]; then
      echo "  - FAILED $pid ($pname): HTTP $code: $body" >&2
      continue
    fi
    exists="$(jq -r '.replacesExisting' <<<"$body")"

    if [[ "$exists" == "true" && "$ALLOW_REPLACE" != "1" ]]; then
      mode="merged into existing profile"; [[ "$RESET" == "1" ]] && mode+=", after reset"
      settings="$(jq -c '{type: "settings", config: (.config // {})}' <<<"$prof")"
      url="$API_URL/api/v1/sync/settings/import?to=$pid$(qs_flags validate="$DRY_RUN" reset="$RESET" allowUnknown="$ALLOW_UNKNOWN")"
      pm_post "$url" "$settings"
    else
      if [[ "$exists" == "true" ]]; then mode="replaced existing profile"; else mode="created"; fi
      if [[ "$DRY_RUN" != "1" ]]; then pm_post "$purl" "$(wrap 0)"; fi
    fi
    if [[ "$code" != "200" ]]; then
      echo "  - FAILED $pid ($pname): HTTP $code: $body" >&2
      continue
    fi
    [[ "$DRY_RUN" == "1" ]] && mode+=", dry run"
    echo "  - OK $pid ($pname) [$mode]: $body" >&2
  done
fi

spn_account="$(jq -c '.spn_account_info // null' "$BUNDLE")"
if [[ "$spn_account" != "null" ]]; then
  echo "==> Reminder: SPN account login was NOT imported (it can't be exported)." >&2
  echo "    The source machine was logged in as '$(jq -r '.username' <<<"$spn_account")'" >&2
  echo "    ($(jq -r '.plan' <<<"$spn_account")). Log into that same Safing account in" >&2
  echo "    Portmaster's UI here for SPN to actually connect — it'll register this" >&2
  echo "    machine as an additional device on the existing subscription." >&2
fi

if [[ "$DRY_RUN" == "1" ]]; then
  echo "==> Dry run complete. Re-run without --dry-run to apply." >&2
else
  echo "==> Import complete. Some settings may require a Portmaster restart to take effect." >&2
fi
