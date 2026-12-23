# WCD DevOps Actions

Public mirror for composite actions synced from [wcd-devops](https://github.com/wcdconnect/wcd-devops) (`.github/actions/wcd-actions/`).

Do not edit files in this repository directly. Submit changes to **wcd-devops** instead.

> Not to be confused with [`wcd-builds-actions`](https://github.com/wcdconnect/wcd-builds-actions), which is only for [WCD Builds](https://github.com/wcdconnect/wcd-builds) tracking/reporting.

## Actions

### validate-change-request

Validates a change request ID against the Monday change management board before a production promotion. Fails closed: bad `[CR-<number>]` format, unknown CR, a CR status outside the deployable set, or any Monday API failure refuses the run with `exit 1`.

```yaml
- name: Validate change request
  uses: wcdconnect/wcd-devops-actions/validate-change-request@main
  with:
    token: ${{ secrets.MONDAY_API_TOKEN }}
    change_request: ${{ inputs.change_request }}
```

| Input | Default | Purpose |
|-------|---------|---------|
| `token` | (required) | Monday API token from a service account with read access to the change board |
| `change_request` | (required) | Change request ID, e.g. `[CR-00041]` |
| `board_id` | `18405102692` | Monday change board id |
| `cr_column_id` | `pulse_id_mm1tpjjr` | Column holding the CR ID counter |
| `status_column_id` | `single_select43jv6vz` | Column holding the CR Status |
| `approval_labels` | `Approved,Scheduled,In Progress,Completed` | CR status labels that allow promotion |
| `type_column_id` | `single_selectkgcyz8i` | Column holding the Change Type (record only) |

Outputs: `item_id`, `cr`, `status_label`, `change_type`, `approver`, `approval_date`, `item_url`.

Change Type and Approver are recorded in outputs and never enforced; the CR Status gate carries approval enforcement. The token must be published as an org-level `MONDAY_API_TOKEN` secret (private repos), minted from a dedicated Monday service account with read access to the change board.

### record-change-request-deployment

On a successful production deployment, records the deployment on the Monday change request item: sets the CR Status to `Completed` (configurable) and posts an update with the deployment time, server, installer exe, UNC path, version and GitHub run link. Requires a Monday token with **write** access to the change board. Write failures (including read-only tokens) are reported as warning annotations and do not fail the run, because the deployment has already succeeded when this action runs. Place it after the health check so it only runs on successful deployments.

```yaml
- name: Record deployment on change request
  uses: wcdconnect/wcd-devops-actions/record-change-request-deployment@main
  with:
    token: ${{ secrets.MONDAY_API_TOKEN }}
    change_request: ${{ inputs.change_request }}
    installer_path: ${{ steps.resolve.outputs.installer_path }}
    installer_version: ${{ steps.resolve.outputs.version }}
    run_url: ${{ github.server_url }}/${{ github.repository }}/actions/runs/${{ github.run_id }}
```

| Input | Default | Purpose |
|-------|---------|---------|
| `token` | (required) | Monday API token with write access to the change board |
| `change_request` | (required) | Change request ID, e.g. `[CR-00043]` |
| `board_id` | `18405102692` | Monday change board id |
| `cr_column_id` | `pulse_id_mm1tpjjr` | Column holding the CR ID counter |
| `status_column_id` | `single_select43jv6vz` | Column holding the CR Status |
| `completed_label` | `Completed` | Status label set after a successful deployment |
| `installer_path` | (required) | UNC path of the deployed installer |
| `installer_version` | (required) | Deployed installer version |
| `server` | runner computer name | Server the build was deployed to |
| `run_url` | (empty) | GitHub Actions run URL included in the update |

Outputs: `item_id`, `update_id`, `status_set`.

## Dependency graphs (local only)

NuGet dependency graphs are **not** generated in CI. Regenerate and commit `docs/app/dependency-graph.dot` / `.svg` locally when the graph changes:

```powershell
# From wcd-devops (or copy scripts/create-dependency-graph.ps1)
.\scripts\create-dependency-graph.ps1 docs/app/dependency-graph `
  --Project src/my-app/my-app.csproj `
  --ignore wcd-library-targets
```

Embed in README:

```markdown
![wcd-* NuGet dependency graph](docs/app/dependency-graph.svg)
```

Full documentation: [wcd-devops-github-actions.md — Dependency graphs](https://github.com/wcdconnect/wcd-devops/blob/main/wcd-devops-github-actions.md#dependency-graphs-local).
