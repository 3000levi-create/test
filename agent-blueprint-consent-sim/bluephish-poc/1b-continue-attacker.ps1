<#
Phase 1b - CONTINUE configuring an already-created blueprint for the DELEGATED flow (safe to repeat).
Use this if phase 1 created the blueprint but a later step failed. It also converts a blueprint made by the
earlier application-role version. Pass -BlueprintName to rename the blueprint.
#>
param(
    [string]$TenantId,
    [string]$BlueprintName,
    [int]$Port = 8400,
    [ValidateRange(1, 90)][int]$SecretDays = 7
)
. "$PSScriptRoot\_common.ps1"
. "$PSScriptRoot\_delegated.ps1"

$s = Get-State
if (-not $s.blueprintAppId) { throw 'No blueprintAppId in state - run 1-setup-attacker.ps1 first.' }
$tenantArg = $TenantId
if (-not $tenantArg) { if ($s.attackerTenantId) { $tenantArg = $s.attackerTenantId } else { $tenantArg = 'organizations' } }

Write-Host '== Phase 1b: continue blueprint config (delegated) ==' -ForegroundColor Cyan
$tok = Get-DelegatedToken -Tenant $tenantArg -Scopes @(
    'AgentIdentityBlueprint.Create',
    'AgentIdentityBlueprint.ReadWrite.All',
    'AgentIdentityBlueprint.AddRemoveCreds.All',
    'AgentIdentityBlueprint.UpdateAuthProperties.All',
    'AgentIdentityBlueprintPrincipal.Create',
    'Application.ReadWrite.All',
    'User.Read'
)
$at = $tok.access_token
Write-Host ("Granted scopes (scp): {0}" -f (ConvertFrom-Jwt $at).scp) -ForegroundColor DarkCyan

# Resolve the authoritative object id from the appId
$oid = $s.blueprintObjectId
try {
    $look = Invoke-Graph -AccessToken $at -Uri ("https://graph.microsoft.com/beta/applications/microsoft.graph.agentIdentityBlueprint?`$filter=appId eq '{0}'" -f $s.blueprintAppId)
    $found = $look.value | Select-Object -First 1
    if ($found) { $oid = $found.id; Set-StateValue -Key 'blueprintObjectId' -Value $oid | Out-Null }
} catch { Write-Warning "Blueprint lookup by appId failed: $($_.Exception.Message)" }
Write-Host ("Blueprint objectId  : {0}" -f $oid)
$plain = "https://graph.microsoft.com/v1.0/applications/$oid"

$name = $s.blueprintName
$renamed = $true
if ($BlueprintName) {
    $renamed = Invoke-ConfigStep "rename to $BlueprintName" { Invoke-Graph -Method PATCH -AccessToken $at -Uri $plain -ExtraHeaders $script:OData -Body @{ displayName = $BlueprintName } }
    if ($renamed) { $name = $BlueprintName; Set-StateValue -Key 'blueprintName' -Value $name | Out-Null }
}

$ready = Set-DelegatedBlueprint -AccessToken $at -ObjectId $oid -AppId $s.blueprintAppId -Name $name -Port $Port -SecretDays $SecretDays

# Verify final state of the blueprint
$final = Invoke-Graph -AccessToken $at -Uri ($plain + '?$select=displayName,appId,signInAudience,requiredResourceAccess,identifierUris,web')
Write-Host ''
Write-Host ("Final: name={0} signInAudience={1}" -f $final.displayName, $final.signInAudience) -ForegroundColor Cyan
Write-Host ("       permissions={0}" -f (($final.requiredResourceAccess | ForEach-Object { $_.resourceAccess } | ForEach-Object { "$($_.type):$($_.id)" }) -join ', '))
Write-Host ("       redirectUris={0}" -f ($final.web.redirectUris -join ', '))
Save-Out -Name 'phase1b-final.json' -Object $final
if ($ready -and $renamed) { Write-Host 'Phase 1b done. All steps succeeded.' -ForegroundColor Yellow }
else { Write-Warning 'Phase 1b is incomplete. See the failures above.' }
