#!/usr/bin/env bash
set -euo pipefail

# --- CONFIG (override with env vars) ---
UNIFI_URL="${UNIFI_URL:-https://unifilab.norvado.net:8443}"
UNIFI_USER="${UNIFI_USER:-superadmin}"
UNIFI_PASS="${UNIFI_PASS:-changeme}"
INSECURE="${INSECURE:-1}"           # 1 = ignore TLS errors (self-signed)

# --- deps check ---
command -v curl >/dev/null || { echo "curl is required"; exit 1; }
command -v jq   >/dev/null || { echo "jq is required";   exit 1; }

tmpdir="$(mktemp -d)"
COOKIE="$tmpdir/cookie.jar"
HEADERS="$tmpdir/headers.txt"
cleanup(){ rm -rf "$tmpdir"; }
trap cleanup EXIT

curl_flags=(-sS -c "$COOKIE" -b "$COOKIE" -H "Accept: application/json" -H "Content-Type: application/json")
[[ "$INSECURE" == "1" ]] && curl_flags+=(-k)

# Get CSRF helper
get_csrf() {
  curl "${curl_flags[@]}" "$UNIFI_URL/api/auth/csrf" | jq -r '.data[0].csrf_token // empty'
}

# Login (newer auth path)
csrf="$(get_csrf || true)"
login_headers=("${curl_flags[@]}")
[[ -n "${csrf:-}" ]] && login_headers+=(-H "X-Csrf-Token: $csrf")
curl "${login_headers[@]}" -D "$HEADERS" -X POST "$UNIFI_URL/api/auth/login" \
  --data "{\"username\":\"$UNIFI_USER\",\"password\":\"$UNIFI_PASS\"}" >/dev/null

# Refresh CSRF after login
csrf="$(get_csrf)"
[[ -z "$csrf" ]] && { echo "Failed to obtain CSRF token after login."; exit 1; }
auth_headers=("${curl_flags[@]}" -H "X-Csrf-Token: $csrf")

# Fetch sites
sites_json="$(curl "${auth_headers[@]}" "$UNIFI_URL/api/self/sites")"
count="$(jq 'length' <<<"$sites_json")"
[[ "$count" -eq 0 ]] && { echo "No sites found. Nothing to delete."; exit 0; }

# Choose a context site and order deletions so context is last
default_exists="$(jq '[.[]|select(.name=="default")]|length' <<<"$sites_json")"
if [[ "$default_exists" -gt 0 ]]; then
  context="default"
else
  context="$(jq -r '.[0].name' <<<"$sites_json")"
fi

# Build deletion list: everything except context, then context last
mapfile -t delete_names < <(jq -r --arg ctx "$context" '.[]|select(.name!=$ctx)|.name' <<<"$sites_json")
mapfile -t delete_ids   < <(jq -r --arg ctx "$context" '.[]|select(.name!=$ctx)|._id' <<<"$sites_json")

ctx_id="$(jq -r --arg ctx "$context" '.[]|select(.name==$ctx)|._id' <<<"$sites_json")"

# Delete non-context sites
for i in "${!delete_ids[@]}"; do
  tgt_id="${delete_ids[$i]}"
  tgt_name="${delete_names[$i]}"
  echo "Deleting site: $tgt_name ($tgt_id)"
  curl "${auth_headers[@]}" -X POST "$UNIFI_URL/api/s/$context/cmd/sitemgr" \
    --data "{\"cmd\":\"delete-site\",\"site\":\"$tgt_id\"}" \
    | jq -e '.meta.rc=="ok"' >/dev/null
  echo "✔ Deleted $tgt_name"
done

# Delete the context site last
if [[ -n "${ctx_id:-}" ]]; then
  echo "Deleting final site (context): $context ($ctx_id)"
  curl "${auth_headers[@]}" -X POST "$UNIFI_URL/api/s/$context/cmd/sitemgr" \
    --data "{\"cmd\":\"delete-site\",\"site\":\"$ctx_id\"}" \
    | jq -e '.meta.rc=="ok"' >/dev/null || {
      echo "Context delete via /api/s/$context failed; retrying with a fresh context…"
      # Try again with a no-op context if any site remains (rare), else reuse same path
      curl "${auth_headers[@]}" -X POST "$UNIFI_URL/api/s/default/cmd/sitemgr" \
        --data "{\"cmd\":\"delete-site\",\"site\":\"$ctx_id\"}" \
        | jq -e '.meta.rc=="ok"' >/dev/null
    }
  echo "✔ Deleted $context"
fi

echo "All sites deleted."
