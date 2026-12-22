# Coolify Deploy Action

Composite GitHub Action (`AI-Hivemind/actions/coolify-deploy@v1`) that centralizes Coolify deployment triggers so application repositories stop calling `curl` against Coolify directly.

When Coolify changes HTTP verb, auth headers, or status endpoints, update this action once and move the floating `v1` tag.

## Modes

1. **Direct Coolify mode** (default when `relay-url` is unset):
   - Always uses HTTP `POST` (Coolify rejects `GET /api/v1/deploy` with `405` on newer versions).
   - Supports either legacy `webhook-url` or `coolify-url` + `app-uuid`.
   - Retries transient network errors, HTTP `429`, and HTTP `5xx` with exponential backoff.
   - Optionally waits for completion (`wait: true`) by polling `GET /api/v1/deployments/{deployment_uuid}`.
2. **Deploy relay mode** (when `relay-url` is set):
   - Posts to `POST <relay-url>/v1/coolify/deploy`.
   - Authenticates with GitHub Actions OIDC (`permissions: id-token: write`) when `token` is omitted, or with a static Bearer token when `token` is provided.
   - Eliminates distributing `COOLIFY_TOKEN` across application repositories.

## Usage

### Legacy webhook migration (drop-in replacement for `curl --request GET`)

```yaml
- name: Deploy to Coolify - Staging
  uses: AI-Hivemind/actions/coolify-deploy@v1
  with:
    webhook-url: ${{ secrets.COOLIFY_WEBHOOK }}
    token: ${{ secrets.COOLIFY_TOKEN }}
```

### Direct API with `app-uuid` and status polling

```yaml
- name: Deploy to Coolify
  uses: AI-Hivemind/actions/coolify-deploy@v1
  with:
    coolify-url: https://coolify.example.com
    app-uuid: ${{ vars.COOLIFY_APP_UUID }}
    token: ${{ secrets.COOLIFY_TOKEN }}
    wait: "true"
    timeout-seconds: "600"
```

### Relay mode with GitHub Actions OIDC

```yaml
permissions:
  id-token: write
  contents: read

steps:
  - name: Deploy to Coolify via relay
    uses: AI-Hivemind/actions/coolify-deploy@v1
    with:
      relay-url: https://deploy.example.com
      app-uuid: ${{ vars.COOLIFY_APP_UUID }}
      wait: "true"
```

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `relay-url` | No | `""` | Deploy relay base URL. Enables relay mode when set. |
| `relay-audience` | No | `relay-url` | OIDC audience requested when using GitHub Actions OIDC. |
| `webhook-url` | No | `""` | Legacy Coolify deploy webhook URL (invoked with HTTP `POST`). |
| `coolify-url` | No | `""` | Coolify console base URL (used with `app-uuid`, or as polling origin). |
| `app-uuid` | No | `""` | Coolify application or resource UUID. |
| `token` | Direct mode | `""` | Bearer token. Optional in relay mode when using OIDC. |
| `force` | No | `"true"` | Force rebuild/redeploy in Coolify. |
| `wait` | No | `"false"` | Wait for terminal deployment status before succeeding. |
| `timeout-seconds` | No | `"600"` | Maximum wait duration when `wait` is `"true"`. |
| `poll-interval-seconds` | No | `"5"` | Status polling interval in direct mode. |
| `allow-unverified-status` | No | `"true"` | Warn and succeed instead of failing on HTTP `401`/`403` during status polling (or `unverified` relay status). |
| `max-retries` | No | `"3"` | Retry count on curl errors, HTTP `429`, and HTTP `5xx`. |

## Outputs

| Output | Description |
| --- | --- |
| `deployment-uuid` | Deployment UUID returned by Coolify or the relay, when present. |
| `status` | `queued`, `finished`, or `unverified`. |

## Security

- This repository is public; never hardcode internal URLs, tokens, or resource UUIDs.
- The script never logs bearer tokens or full webhook URLs.
