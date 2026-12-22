# actions

Shared GitHub Actions for `AI-Hivemind` and sibling organizations.

## Actions

- **Root action (`.`):** Sets up Docker/buildx and registry authentication (`action.yml`).
- **[`coolify-deploy`](./coolify-deploy/README.md) (`AI-Hivemind/actions/coolify-deploy@v1`):** Triggers Coolify deployments via HTTP `POST` (direct API or legacy webhook URL) or through an OIDC-authenticated deploy relay, with retries and optional status polling.
