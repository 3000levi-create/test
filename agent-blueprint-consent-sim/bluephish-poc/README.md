# BluePhishing PoC - delegated (auth code + OBO) variant

Adjusts phase 1 of the attacker setup from an **application role** (client-credentials) to **delegated
permissions**, the path that goes with the authorization code + on-behalf-of flow.

Drop `_delegated.ps1`, `1-setup-attacker.ps1` and `1b-continue-attacker.ps1` next to your existing
`_common.ps1`. Your `_common.ps1` is unchanged.

## What changed from the application-role version

| | Application-role version | This version |
|---|---|---|
| Blueprint name | `BluePhish-PoC` | `TEST-Delegated-Agent-PoC` (test prefix; change with `-BlueprintName`) |
| Graph permission | `User.Read.All`, type **Role** | `User.Read`, type **Scope** (delegated) |
| `access_agent` scope | none | added, so the client app can get a user token for the blueprint |
| Inheritable permissions | all scopes **and roles** | `User.Read` scope only |
| Blueprint principal | not created in phase 1 | created in phase 1 |
| Client app | none | multi-tenant public client, its redirect URI receives the auth code |
| Secret lifetime | 3 months | 7 days (`-SecretDays`) |

The delegated flow needs a separate client app, because the blueprint's own redirect URI can't be used to get a
user token (`response_type=none`). The client app gets the code; the blueprint then does the OBO exchange.

## Run

```powershell
# Full setup in the attacker test tenant
./1-setup-attacker.ps1 -BlueprintName 'TEST-Delegated-Agent-PoC'

# If a step failed, or to convert a blueprint from the application-role version
./1b-continue-attacker.ps1
./1b-continue-attacker.ps1 -BlueprintName 'TEST-New-Name'   # also renames
```

Both are safe to run again: they skip a secret or scope that already exists, and `1b` replaces the old
inheritable-permissions entry rather than failing on it. IDs are saved to `out\state.json` as soon as the
blueprint is created, so a later failure doesn't orphan it.

## Notes

- The secret goes to `out\state.json` in clear text, same as before. Keep that folder private and delete it after.
- This only sets up the attacker side. Phase 2 (the consent link to the victim tenant) and later phases are unchanged.
- Test tenants you are authorised to use only.
