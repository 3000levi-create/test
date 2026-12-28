# Agent blueprint consent simulation

Tests which telemetry records an illicit consent to a Microsoft Entra **agent identity blueprint**. The script performs the attack against objects it creates, records when each step ran, then checks whether the step was logged in Entra, reached your workspace, and raised an alert.

> **Status:** tested only against a fake Graph API (`tests/`). It has not run in a real tenant yet. The Agent ID APIs change often, so expect a first run to need adjustment.

## What it does

| Step | Action | Why an attacker does it |
|---|---|---|
| S1-S4 | Create a blueprint, make Graph scopes inheritable, create its principal | Prepares an agent that passes its permissions to child agents |
| A1 | A user accepts a real consent prompt (`User.Read`, `Mail.Read`) | The illicit consent |
| A2 | Tenant-wide `User.Read` grant through Graph | Same result as admin consent, without a prompt |
| A3 | Add a client secret to the blueprint | Lets the attacker act as its agents |
| A4 | Create a child agent identity | New identity that inherits the consent |
| A5 | Sign in as the child agent, without a user, and call Graph once (403 expected) | Shows agent sign-in logging. It does not use the delegated consent, which needs a user token. |

No mail or user data is read. The consent link returns no code or token, the secret stays in memory and is deleted when the attack ends, and cleanup deletes only this run's objects.

## Before you run it

- Written approval and a **test tenant**. A2 creates a tenant-wide grant, which exists until cleanup.
- PowerShell 7, and `Install-Module Microsoft.Graph.Authentication -Scope CurrentUser`
- An account with **Agent ID Administrator** and **Cloud Application Administrator**, plus **Reports Reader**. Someone may need to approve the script's Graph scopes at first sign-in (`$TargetScopes` and `$PublisherScopes` in the script). Microsoft's guide recommends your own management app for this: pass it with `-ManagementClientId`.
- A normal test user to accept the prompt in a private browser window.
- For workspace checks: `Install-Module Az.OperationalInsights`, `Connect-AzAccount`, and read access to the workspace.
- Tell your SOC, unless testing their response is the point.

## Run

```powershell
# Everything: set up, attack, wait 30 minutes, report, clean up
./Invoke-BlueprintConsentSim.ps1 -Action All -TenantId <guid> -WorkspaceId <workspace-guid>

# Check again a few hours later. This works after cleanup.
./Invoke-BlueprintConsentSim.ps1 -Action Collect -TenantId <guid> -WorkspaceId <workspace-guid>
```

For the realistic phishing case, where the blueprint belongs to another organisation, add `-PublisherTenantId <second tenant you own>`. Creation steps then show `OTHER TENANT`, because a victim never sees those logs.

`Setup`, `Attack`, `Collect` and `Cleanup` can also be run one at a time. If a run is interrupted, run `Cleanup`.

## Auth code test

`Test-BlueprintAuthCode.ps1` is a separate, standalone test of one question: **if the blueprint principal holds a delegated permission, can its own redirect URI get a user token?** It compares the blueprint's link with an ordinary client app plus on-behalf-of (OBO).

```powershell
./Test-BlueprintAuthCode.ps1 -TenantId <guid> -TestUser <test user UPN>
```

For the third-party case, the blueprint, its principal and the client app are created in tenant A, and a user in tenant B consents:

```powershell
./Test-BlueprintAuthCode.ps1 -PublisherTenantId <tenant A> -TenantId <tenant B> -TestUser <user in tenant B>
```

This mode also tests whether **one user's consent** is enough for a child agent. Consent makes Entra create principals for both apps in tenant B, and the blueprint then creates a child agent there with its own secret. The tenant B admin is used only to confirm the tenant, read the consent grants and clean up. Add `-UseTenantBAdmin` to let that admin create the agent, or add a tenant-wide `User.Read` grant, if those steps fail. Codes return to `localhost` on your machine, which stands in for the publisher's server.

You open three links in a private window as the test user. If Entra shows an error page instead of returning, paste its AADSTS code when asked. The answer is at the top of `runs/authcode-<id>/report.md`, with a query to find the sign-ins in your logs.

It needs the account described above, plus consent to `Application.ReadWrite.All` for the management sign-in, because it registers a client app. With one tenant, there is a tenant-wide `User.Read` grant on the test blueprint while it runs. Everything is deleted at the end.

## Read the result

Open `runs/<run id>/report.md`. That folder is git-ignored because it contains tenant IDs and raw logs.

| Result | Meaning |
|---|---|
| Entra `YES`, workspace `NO` | Entra logged it, but it did not reach your workspace. Check diagnostic settings. |
| Entra `NO` | Not logged under the expected name. Check "Other audit activities" first, then collect again later. |
| Agent-tagged `NO` | Logged, but nothing marks it as an agent. Detections need a list of blueprint IDs. |
| Logged, no alert | You have the telemetry but no working detection. Start with `detections/`. |
| `NOT TESTED` | The step failed or was blocked. If consent was blocked, that is prevention, not a gap. |
| `QUERY FAILED` | Usually the table is not collected. |

## Detections

The queries in `detections/` parse cleanly against a hand-written schema but have not run on real data. Compare their field names with `entra-audit.json` from your first run.

1. `01-consent-to-blueprint.kql`: consent to a blueprint principal
2. `02-direct-grant-to-blueprint.kql`: grant made through Graph, without a prompt
3. `03-consent-then-agent-activity.kql`: consent followed by a new child agent
4. `04-coverage-check.kql`: which tables have data, and whether agent fields are present

Queries 1 and 2 recognise blueprints created in the last 90 days. For older ones, put their object IDs in `KnownBlueprintIds`:

```powershell
Connect-MgGraph -Scopes AgentIdentityBlueprintPrincipal.Read.All
(Invoke-MgGraphRequest GET 'https://graph.microsoft.com/v1.0/servicePrincipals/microsoft.graph.agentIdentityBlueprintPrincipal').value.id
```

## Open questions the first run answers

- **Is consent to a blueprint logged as `Consent to application`, with an agent tag?** Microsoft's Agent ID log page does not mention consent.
- **Is a change to inheritable permissions logged distinctly?** This is not documented.
- **Are inherited permissions visible?** Microsoft's concept page says not in the admin center or Graph, but the Graph beta reference has `inheritedOauth2PermissionGrants`. The report shows what that call returns. It covers tenant-wide grants only, not single-user consent.
- **Can a user consent directly to a blueprint?** Microsoft's fleet guidance uses the child agent's client ID, while its inheritance page describes consent on the blueprint principal. If A1 fails, note the AADSTS code.

Not covered: agent user accounts and application permissions. On-behalf-of is covered only by the auth code test.

## Sources

- [Agent ID logs](https://learn.microsoft.com/en-us/entra/agent-id/sign-in-audit-logs-agents), [create a blueprint](https://learn.microsoft.com/en-us/entra/agent-id/create-blueprint), [inheritable permissions](https://learn.microsoft.com/en-us/entra/agent-id/concept-inheritable-permissions), [agent app-only flow](https://learn.microsoft.com/en-us/entra/agent-id/agent-autonomous-app-oauth-flow)
- [Proofpoint: BluePhishing](https://www.proofpoint.com/us/blog/threat-insight/BluePhishing-Initial-Access-via-Third-Party-Agent-Blueprint-Consent) and [Qualys: blueprint inheritance abuse](https://blog.qualys.com/qualys-insights/2026/12/01/blueprint-inheritance-abuse-in-entra-agent-id-a-hidden-attack-surface), read as search summaries only
