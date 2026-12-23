#!/usr/bin/env bash
set -euo pipefail

DOMAIN="xuann.wang"
OP_ITEM="dolvj2z6q4lbssy4kvrrcghnty"
CERT_DIR="$HOME/.acme.sh/${DOMAIN}_ecc"
CERT_FILE="$CERT_DIR/fullchain.cer"
KEY_FILE="$CERT_DIR/${DOMAIN}.key"
ALIAS="$DOMAIN"
CDN_INSTANCE="${DOMAIN}|on"

FORCE=0
if [ "${1:-}" = "--force" ]; then
  FORCE=1
elif [ $# -gt 0 ]; then
  echo "usage: $0 [--force]" >&2
  exit 2
fi

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

op_field() {
  op item get "$OP_ITEM" --fields "label=$1" --reveal --format json | jq -r '.value'
}

log "Loading Cloudflare credentials from 1Password"
CF_Token="$(op_field credential)"
CF_Zone_ID="$(op_field 'zone id')"
if [ -z "$CF_Token" ] || [ -z "$CF_Zone_ID" ] || [ "$CF_Token" = "null" ] || [ "$CF_Zone_ID" = "null" ]; then
  echo "Failed to load Cloudflare credentials from 1Password" >&2
  exit 1
fi
export CF_Token CF_Zone_ID

log "Requesting certificate for $DOMAIN via acme.sh"
acme_args=(--issue --server letsencrypt --dns dns_cf --keylength ec-384 -d "$DOMAIN")
if [ "$FORCE" -eq 1 ]; then
  acme_args+=(--force)
fi
rc=0
acme.sh "${acme_args[@]}" || rc=$?
# acme.sh exits 2 when the certificate is valid and not due for renewal.
if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
  echo "acme.sh failed with exit code $rc" >&2
  exit "$rc"
fi

if [ ! -s "$CERT_FILE" ] || [ ! -s "$KEY_FILE" ]; then
  echo "Certificate files missing: $CERT_FILE / $KEY_FILE" >&2
  exit 1
fi

cert_end_cst() {
  local end_utc epoch
  end_utc="$(openssl x509 -in "$CERT_FILE" -noout -enddate | cut -d= -f2 | sed 's/ GMT$//')"
  epoch="$(date -u -j -f '%b %d %H:%M:%S %Y' "$end_utc" '+%s')"
  TZ=Asia/Shanghai date -r "$epoch" '+%Y-%m-%d %H:%M:%S'
}
CERT_END="$(cert_end_cst)"
log "Local certificate expires at $CERT_END (Asia/Shanghai)"

cdn_config="$(tccli cdn DescribeDomainsConfig --Offset 0 --Limit 1000)"
cdn_cert_id="$(printf '%s' "$cdn_config" | jq -r --arg d "$DOMAIN" '.Domains[]? | select(.Domain == $d) | .Https.CertInfo.CertId // empty')"
cdn_cert_end="$(printf '%s' "$cdn_config" | jq -r --arg d "$DOMAIN" '.Domains[]? | select(.Domain == $d) | .Https.CertInfo.ExpireTime // empty')"
if [ -z "$cdn_cert_id" ]; then
  echo "CDN domain $DOMAIN not found" >&2
  exit 1
fi

if [ "$cdn_cert_end" = "$CERT_END" ]; then
  log "CDN already serves certificate $cdn_cert_id (expires $cdn_cert_end); skipping upload/deploy"
else
  cert_id=""
  for attempt in 1 2 3; do
    cert_id="$(tccli ssl DescribeCertificates --Offset 0 --Limit 1000 --SearchKey "$DOMAIN" 2>/dev/null \
      | jq -r --arg alias "$ALIAS" --arg end "$CERT_END" \
          '[.Certificates[]? | select(.Alias == $alias and .CertEndTime == $end and .Status == 1)][0].CertificateId // empty' 2>/dev/null || true)"
    if [ -n "$cert_id" ]; then
      log "Reusing uploaded certificate $cert_id"
      break
    fi
    log "Uploading certificate to Tencent Cloud SSL (attempt $attempt)"
    upload_resp="$(tccli ssl UploadCertificate --cli-unfold-argument \
      --CertificatePublicKey "$(cat "$CERT_FILE")" \
      --CertificatePrivateKey "$(cat "$KEY_FILE")" \
      --CertificateType SVR \
      --Alias "$ALIAS" \
      --Repeatable true 2>&1 || true)"
    cert_id="$(printf '%s' "$upload_resp" | jq -r '.CertificateId // empty' 2>/dev/null || true)"
    if [ -n "$cert_id" ]; then
      log "Uploaded as certificate $cert_id"
      break
    fi
    echo "Upload attempt $attempt failed: $upload_resp" >&2
    sleep 5
  done
  if [ -z "$cert_id" ]; then
    echo "UploadCertificate failed after 3 attempts" >&2
    exit 1
  fi

  log "Deploying certificate $cert_id to CDN $CDN_INSTANCE"
  deploy_id=""
  deploy_err=""
  if deploy_resp="$(tccli ssl DeployCertificateInstance --cli-unfold-argument \
      --CertificateId "$cert_id" \
      --InstanceIdList "$CDN_INSTANCE" \
      --ResourceType cdn 2>&1)"; then
    deploy_id="$(printf '%s' "$deploy_resp" | jq -r '.DeployRecordId // empty' 2>/dev/null || true)"
    if [ -n "$deploy_id" ]; then
      log "Deployment task $deploy_id created"
    else
      log "Deploy request returned no task id; verifying CDN state"
    fi
  else
    deploy_err="$deploy_resp"
    log "Deploy request failed or lost response: $deploy_err" >&2
  fi

  case "$deploy_err" in
    ""|*ClientNetworkError*|*Timeout*|*timeout*|*RemoteDisconnected*) ;;
    *)
      echo "DeployCertificateInstance failed: $deploy_err" >&2
      exit 1
      ;;
  esac

  deployed=0
  for _ in $(seq 1 60); do
    cdn_config="$(tccli cdn DescribeDomainsConfig --Offset 0 --Limit 1000 2>/dev/null || true)"
    current_id="$(printf '%s' "$cdn_config" | jq -r --arg d "$DOMAIN" '.Domains[]? | select(.Domain == $d) | .Https.CertInfo.CertId // empty' 2>/dev/null || true)"
    current_end="$(printf '%s' "$cdn_config" | jq -r --arg d "$DOMAIN" '.Domains[]? | select(.Domain == $d) | .Https.CertInfo.ExpireTime // empty' 2>/dev/null || true)"
    if [ "$current_id" = "$cert_id" ] && [ "$current_end" = "$CERT_END" ]; then
      deployed=1
      break
    fi
    if [ -n "$deploy_id" ]; then
      detail="$(tccli ssl DescribeHostDeployRecordDetail --DeployRecordId "$deploy_id" --Limit 20 2>/dev/null || true)"
      fail="$(printf '%s' "$detail" | jq -r '.FailedTotalCount // 0' 2>/dev/null || true)"
      if [ "$fail" != "0" ] && [ "$fail" != "" ]; then
        echo "CDN deployment task $deploy_id failed" >&2
        printf '%s\n' "$detail" | jq '.DeployRecordDetailList' >&2 || true
        exit 1
      fi
    fi
    sleep 5
  done
  if [ "$deployed" -ne 1 ]; then
    echo "Timed out waiting for CDN domain $DOMAIN to serve certificate $cert_id" >&2
    exit 1
  fi
  log "CDN deployment succeeded"
fi

cdn_config="$(tccli cdn DescribeDomainsConfig --Offset 0 --Limit 1000)"
current_id="$(printf '%s' "$cdn_config" | jq -r --arg d "$DOMAIN" '.Domains[]? | select(.Domain == $d) | .Https.CertInfo.CertId // empty')"
current_end="$(printf '%s' "$cdn_config" | jq -r --arg d "$DOMAIN" '.Domains[]? | select(.Domain == $d) | .Https.CertInfo.ExpireTime // empty')"
if [ "$current_end" != "$CERT_END" ]; then
  echo "CDN certificate expiry ($current_end) does not match local certificate ($CERT_END)" >&2
  exit 1
fi
log "CDN domain $DOMAIN now serves certificate $current_id (expires $current_end)"

in_use_ids="$(printf '%s' "$cdn_config" | jq -r '.Domains[]? | .Https.CertInfo.CertId // empty' | sort -u)"
certs_json="$(tccli ssl DescribeCertificates --Offset 0 --Limit 1000 --SearchKey "$DOMAIN")"
old_ids="$(printf '%s' "$certs_json" | jq -r --arg alias "$ALIAS" --arg keep "$current_id" '
  .Certificates[]?
  | select(.Alias == $alias and .CertificateId != $keep)
  | .CertificateId')"
for old_id in $old_ids; do
  if printf '%s\n' "$in_use_ids" | grep -qx "$old_id"; then
    log "Keeping old certificate $old_id (used by a CDN domain)"
    continue
  fi
  log "Deleting old certificate $old_id"
  deleted="$(tccli ssl DeleteCertificate --CertificateId "$old_id" | jq -r '.DeleteResult // false')"
  if [ "$deleted" != "true" ]; then
    echo "Failed to delete old certificate $old_id" >&2
    exit 1
  fi
done
