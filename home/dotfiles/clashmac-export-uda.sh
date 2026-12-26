#!/usr/bin/env bash
set -euo pipefail
umask 077

OP_TOKEN_REF="op://Personal/Proxy - UDA/credential"
OUT_FILE="$HOME/Library/Application Support/ClashMac/work/uda.yaml"

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

tmp=""
cleanup() {
  if [ -n "$tmp" ]; then
    rm -f -- "$tmp"
  fi
}
trap cleanup EXIT

log "Reading OOCv1 token from 1Password"
if ! token="$(op read "$OP_TOKEN_REF")"; then
  echo "Failed to read OOCv1 token from 1Password" >&2
  exit 1
fi

if ! api_url="$(printf '%s' "$token" | jq -er '
  select(.version == 1)
  | select((.baseUrl | type) == "string" and (.secret | type) == "string" and (.userId | type) == "string")
  | "\(.baseUrl | sub("/+$"; ""))/\(.secret)/ooc/v1/\(.userId)"
')" || [ -z "$api_url" ]; then
  echo "Invalid OOCv1 token format" >&2
  exit 1
fi

log "Fetching UDA nodes from OOCv1 API"
if ! payload="$(curl -fsSL --proto '=https' --retry 3 --connect-timeout 10 --max-time 60 "$api_url")"; then
  echo "Failed to fetch OOCv1 nodes" >&2
  exit 1
fi

if ! node_count="$(printf '%s' "$payload" | jq -er '
  if (.shadowsocks | type) == "array"
    and (.shadowsocks | length) > 0
    and all(.shadowsocks[]; (.name | type) == "string"
      and (.address | type) == "string"
      and (.port | type) == "number"
      and (.method | type) == "string"
      and (.password | type) == "string")
  then
    .shadowsocks | length
  else
    error("invalid OOCv1 payload")
  end
')"; then
  echo "Invalid OOCv1 response" >&2
  exit 1
fi

out_dir="$(dirname "$OUT_FILE")"
mkdir -p "$out_dir"
tmp="$(mktemp "${OUT_FILE}.tmp.XXXXXX")"

printf '%s' "$payload" | jq -r '
  "proxies:",
  (.shadowsocks[]
    | "  - name: \(.name | tojson)",
      "    type: ss",
      "    server: \(.address | tojson)",
      "    port: \(.port | tojson)",
      "    cipher: \(.method | tojson)",
      ("    pass" + "word: " + (.password | tojson)),
      "    udp: true",
      "    tfo: \(((.tags // []) | index("TFO")) != null)"
  )
' > "$tmp"

written_count="$(grep -c '^  - name:' "$tmp" || true)"
if [ "$written_count" -ne "$node_count" ]; then
  echo "Generated node count mismatch: expected $node_count, got $written_count" >&2
  exit 1
fi

chmod 600 "$tmp"
mv -f -- "$tmp" "$OUT_FILE"
tmp=""
log "Exported $node_count nodes to $OUT_FILE"
