#!/usr/bin/env bash
set -euo pipefail

# Trigger a Coolify deployment through either:
#   1. A deploy relay (RELAY_URL) using GitHub Actions OIDC or a Bearer token.
#   2. Coolify's HTTP API directly (WEBHOOK_URL or COOLIFY_URL + APP_UUID), always via POST.
#
# Never log bearer tokens or full webhook URLs (query strings may contain secrets or UUIDs).

command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }

RELAY_URL="${RELAY_URL:-}"
RELAY_AUDIENCE="${RELAY_AUDIENCE:-}"
WEBHOOK_URL="${WEBHOOK_URL:-}"
COOLIFY_URL="${COOLIFY_URL:-}"
APP_UUID="${APP_UUID:-}"
COOLIFY_TOKEN="${COOLIFY_TOKEN:-}"
FORCE_DEPLOY="${FORCE_DEPLOY:-true}"
WAIT_FOR_DEPLOY="${WAIT_FOR_DEPLOY:-false}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-600}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-5}"
ALLOW_UNVERIFIED_STATUS="${ALLOW_UNVERIFIED_STATUS:-true}"
MAX_RETRIES="${MAX_RETRIES:-3}"
BACKOFF_BASE_SECONDS="${BACKOFF_BASE_SECONDS:-2}"

normalize_bool() {
  local raw
  raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$raw" in
    true | 1 | yes) echo "true" ;;
    false | 0 | no | "") echo "false" ;;
    *)
      echo "Invalid boolean value: $1" >&2
      exit 1
      ;;
  esac
}

validate_uint() {
  local name="$1" value="$2" min="${3:-0}"
  if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt "$min" ]; then
    echo "${name} must be an integer >= ${min} (got: ${value})" >&2
    exit 1
  fi
}

FORCE_DEPLOY="$(normalize_bool "$FORCE_DEPLOY")"
WAIT_FOR_DEPLOY="$(normalize_bool "$WAIT_FOR_DEPLOY")"
ALLOW_UNVERIFIED_STATUS="$(normalize_bool "$ALLOW_UNVERIFIED_STATUS")"
validate_uint "timeout-seconds" "$TIMEOUT_SECONDS" 1
validate_uint "poll-interval-seconds" "$POLL_INTERVAL_SECONDS" 1
validate_uint "max-retries" "$MAX_RETRIES" 0

set_output() {
  local key="$1" value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
}

url_origin() {
  local url="$1"
  if [[ "$url" =~ ^(https?://[^/?#]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

is_retryable_status() {
  local code="$1"
  if [ "$code" -eq 429 ] || { [ "$code" -ge 500 ] && [ "$code" -le 599 ]; }; then
    return 0
  fi
  return 1
}

# Sets globals LAST_HTTP_CODE and LAST_BODY.
# Never prints the URL or Authorization header.
http_request() {
  local method="$1"
  local url="$2"
  local auth_token="$3"
  local body="${4:-}"
  local label="$5"

  local attempt=0
  local max_attempts=$((MAX_RETRIES + 1))
  local delay="$BACKOFF_BASE_SECONDS"
  local tmp_file
  tmp_file="$(mktemp)"
  LAST_HTTP_CODE="000"
  LAST_BODY=""

  while [ "$attempt" -lt "$max_attempts" ]; do
    attempt=$((attempt + 1))
    local -a args=(
      --silent
      --show-error
      --max-time 60
      --request "$method"
      --header "Accept: application/json"
      --output "$tmp_file"
      --write-out "%{http_code}"
    )
    if [ -n "$auth_token" ]; then
      args+=(--header "Authorization: Bearer ${auth_token}")
    fi
    if [ -n "$body" ]; then
      args+=(--header "Content-Type: application/json" --data "$body")
    fi

    local curl_rc=0
    local code="000"
    code="$(curl "${args[@]}" "$url")" || curl_rc=$?

    LAST_HTTP_CODE="$code"
    LAST_BODY="$(cat "$tmp_file" 2>/dev/null || true)"

    if [ "$curl_rc" -eq 0 ] && ! is_retryable_status "$code"; then
      rm -f "$tmp_file"
      return 0
    fi

    if [ "$attempt" -lt "$max_attempts" ]; then
      if [ "$curl_rc" -ne 0 ]; then
        echo "${label} failed with curl exit ${curl_rc} (attempt ${attempt}/${max_attempts}); retrying in ${delay}s" >&2
      else
        echo "${label} returned HTTP ${code} (attempt ${attempt}/${max_attempts}); retrying in ${delay}s" >&2
      fi
      sleep "$delay"
      delay=$((delay * 2))
    fi
  done

  rm -f "$tmp_file"
  if [ "$LAST_HTTP_CODE" = "000" ]; then
    return 1
  fi
  return 0
}

fetch_oidc_token() {
  local audience="$1"
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    echo "relay-url requires either token input or GitHub Actions OIDC (permissions: id-token: write)" >&2
    exit 1
  fi
  local encoded_aud sep="?"
  encoded_aud="$(jq -rn --arg v "$audience" '$v | @uri')"
  if [[ "$ACTIONS_ID_TOKEN_REQUEST_URL" == *\?* ]]; then
    sep="&"
  fi
  local oidc_url="${ACTIONS_ID_TOKEN_REQUEST_URL}${sep}audience=${encoded_aud}"
  if ! http_request "GET" "$oidc_url" "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" "" "GitHub OIDC token request"; then
    echo "Failed to request GitHub Actions OIDC token" >&2
    exit 1
  fi
  if [ "$LAST_HTTP_CODE" -lt 200 ] || [ "$LAST_HTTP_CODE" -ge 300 ]; then
    echo "GitHub Actions OIDC token request returned HTTP ${LAST_HTTP_CODE}" >&2
    exit 1
  fi
  local jwt
  jwt="$(printf '%s' "$LAST_BODY" | jq -er '.value // empty' 2>/dev/null || true)"
  if [ -z "$jwt" ]; then
    echo "GitHub Actions OIDC token response did not include a token value" >&2
    exit 1
  fi
  printf '%s' "$jwt"
}

run_relay_mode() {
  if [ -z "$APP_UUID" ] && [ -z "$WEBHOOK_URL" ]; then
    echo "Either app-uuid or webhook-url is required in relay mode" >&2
    exit 1
  fi

  local auth_token="$COOLIFY_TOKEN"
  local audience="${RELAY_AUDIENCE:-${RELAY_URL%/}}"
  if [ -z "$auth_token" ]; then
    auth_token="$(fetch_oidc_token "$audience")"
  fi

  local payload
  payload="$(
    jq -nc \
      --arg app_uuid "$APP_UUID" \
      --arg webhook_url "$WEBHOOK_URL" \
      --argjson force "$FORCE_DEPLOY" \
      --argjson wait "$WAIT_FOR_DEPLOY" \
      --argjson timeout_seconds "$TIMEOUT_SECONDS" \
      --arg sha "${GITHUB_SHA:-}" \
      --arg repository "${GITHUB_REPOSITORY:-}" \
      --arg ref "${GITHUB_REF:-}" \
      '
      {
        force: $force,
        wait: $wait,
        timeout_seconds: $timeout_seconds
      }
      + (if $app_uuid != "" then {app_uuid: $app_uuid} else {} end)
      + (if $webhook_url != "" then {webhook_url: $webhook_url} else {} end)
      + (if $sha != "" then {sha: $sha} else {} end)
      + (if $repository != "" then {repository: $repository} else {} end)
      + (if $ref != "" then {ref: $ref} else {} end)
      '
  )"

  local endpoint="${RELAY_URL%/}/v1/coolify/deploy"
  local http_timeout_msg="Relay deploy request"
  if ! http_request "POST" "$endpoint" "$auth_token" "$payload" "$http_timeout_msg"; then
    echo "Deploy relay request failed after retries" >&2
    exit 1
  fi

  if [ "$LAST_HTTP_CODE" -lt 200 ] || [ "$LAST_HTTP_CODE" -ge 300 ]; then
    local err_msg
    err_msg="$(printf '%s' "$LAST_BODY" | jq -r '.error // .message // empty' 2>/dev/null || true)"
    echo "Deploy relay returned HTTP ${LAST_HTTP_CODE}${err_msg:+: ${err_msg}}" >&2
    exit 1
  fi

  local deployment_uuid status
  deployment_uuid="$(printf '%s' "$LAST_BODY" | jq -r '.deployment_uuid // empty' 2>/dev/null || true)"
  status="$(printf '%s' "$LAST_BODY" | jq -r '.status // "queued"' 2>/dev/null || echo "queued")"

  set_output "deployment-uuid" "$deployment_uuid"
  set_output "status" "$status"

  case "$status" in
    queued)
      echo "Coolify deployment queued via relay${deployment_uuid:+ (${deployment_uuid})}"
      ;;
    finished | success | succeeded)
      echo "Coolify deployment finished via relay${deployment_uuid:+ (${deployment_uuid})}"
      ;;
    unverified)
      if [ "$ALLOW_UNVERIFIED_STATUS" = "true" ]; then
        echo "::warning::Coolify deployment${deployment_uuid:+ ${deployment_uuid}} was queued via relay, but status could not be verified."
        echo "Coolify deployment queued via relay with unverified status${deployment_uuid:+ (${deployment_uuid})}"
      else
        echo "Coolify deployment status was unverified and allow-unverified-status is false" >&2
        exit 1
      fi
      ;;
    failed | error | cancelled | canceled | cancelled-by-user | timeout)
      echo "Coolify deployment ended with status ${status}${deployment_uuid:+ (${deployment_uuid})}" >&2
      exit 1
      ;;
    *)
      echo "Deploy relay returned unexpected status: ${status}" >&2
      exit 1
      ;;
  esac
}

poll_direct_deployment() {
  local origin="$1"
  local deployment_uuid="$2"
  local deadline=$((SECONDS + TIMEOUT_SECONDS))
  local status_url="${origin%/}/api/v1/deployments/${deployment_uuid}"

  while true; do
    if ! http_request "GET" "$status_url" "$COOLIFY_TOKEN" "" "Coolify deployment status poll"; then
      echo "Failed to poll Coolify deployment status for ${deployment_uuid}" >&2
      exit 1
    fi

    case "$LAST_HTTP_CODE" in
      200)
        local deploy_status
        deploy_status="$(printf '%s' "$LAST_BODY" | jq -r '.status // .deployment.status // "unknown"' 2>/dev/null || echo "unknown")"
        case "$deploy_status" in
          finished | success | succeeded)
            set_output "status" "finished"
            echo "Coolify deployment ${deployment_uuid} finished"
            return 0
            ;;
          failed | cancelled | canceled | cancelled-by-user | error)
            echo "Coolify deployment ${deployment_uuid} ended with status ${deploy_status}" >&2
            exit 1
            ;;
        esac
        ;;
      401 | 403)
        if [ "$ALLOW_UNVERIFIED_STATUS" = "true" ]; then
          set_output "status" "unverified"
          echo "::warning::Coolify deployment ${deployment_uuid} was queued, but token cannot read deployment status (HTTP ${LAST_HTTP_CODE})."
          echo "Coolify deployment ${deployment_uuid} queued (status unverified, HTTP ${LAST_HTTP_CODE})"
          return 0
        fi
        echo "Coolify deployment status returned HTTP ${LAST_HTTP_CODE} and allow-unverified-status is false" >&2
        exit 1
        ;;
      *)
        echo "Coolify deployment status returned HTTP ${LAST_HTTP_CODE}" >&2
        exit 1
        ;;
    esac

    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "Coolify deployment ${deployment_uuid} did not finish within ${TIMEOUT_SECONDS}s" >&2
      exit 1
    fi

    sleep "$POLL_INTERVAL_SECONDS"
  done
}

run_direct_mode() {
  if [ -z "$COOLIFY_TOKEN" ]; then
    echo "token input is required in direct mode" >&2
    exit 1
  fi

  local deploy_url=""
  local payload=""
  local status_origin=""

  if [ -n "$WEBHOOK_URL" ]; then
    deploy_url="$WEBHOOK_URL"
    status_origin="${COOLIFY_URL:-$(url_origin "$WEBHOOK_URL" || true)}"
  elif [ -n "$COOLIFY_URL" ] && [ -n "$APP_UUID" ]; then
    deploy_url="${COOLIFY_URL%/}/api/v1/deploy"
    payload="$(jq -nc --arg uuid "$APP_UUID" --argjson force "$FORCE_DEPLOY" '{uuid: $uuid, force: $force}')"
    status_origin="${COOLIFY_URL%/}"
  else
    echo "Direct mode requires webhook-url, or both coolify-url and app-uuid" >&2
    exit 1
  fi

  if ! http_request "POST" "$deploy_url" "$COOLIFY_TOKEN" "$payload" "Coolify deploy request"; then
    echo "Coolify deploy request failed after retries" >&2
    exit 1
  fi

  if [ "$LAST_HTTP_CODE" -lt 200 ] || [ "$LAST_HTTP_CODE" -ge 300 ]; then
    echo "Coolify deploy request returned HTTP ${LAST_HTTP_CODE}" >&2
    exit 1
  fi

  local deployment_uuid=""
  deployment_uuid="$(printf '%s' "$LAST_BODY" | jq -r '.deployment_uuid // .deployments[0].deployment_uuid // .deployments[0].uuid // empty' 2>/dev/null || true)"
  set_output "deployment-uuid" "$deployment_uuid"

  if [ "$WAIT_FOR_DEPLOY" = "true" ]; then
    if [ -z "$deployment_uuid" ]; then
      if [ "$ALLOW_UNVERIFIED_STATUS" = "true" ]; then
        set_output "status" "unverified"
        echo "::warning::Coolify accepted the deploy request without returning a deployment UUID."
        return 0
      fi
      echo "Coolify response did not include a deployment UUID" >&2
      exit 1
    fi
    if [ -z "$status_origin" ]; then
      echo "Could not determine Coolify origin URL for status polling; set coolify-url" >&2
      exit 1
    fi
    poll_direct_deployment "$status_origin" "$deployment_uuid"
  else
    set_output "status" "queued"
    echo "Coolify deployment queued${deployment_uuid:+ (${deployment_uuid})}"
  fi
}

if [ -n "$RELAY_URL" ]; then
  run_relay_mode
else
  run_direct_mode
fi
