<#
Phase 1 - ATTACKER tenant setup for the DELEGATED (auth code + OBO) flow. Device-code token + REST; no Graph SDK.
Creates, in the attacker test tenant:
  - a multi-tenant agent identity blueprint and its principal
  - requiredResourceAccess = Microsoft Graph User.Read (DELEGATED scope, not an application role)
  - an access_agent scope, so a user token can be issued for the blueprint
  - inheritablePermissions = Graph User.Read scope only
  - a client secret for the blueprint (stored in out\state.json)
  - an ordinary multi-tenant client app, whose redirect URI receives the auth code
Both redirect URIs are on localhost. Sign in with your ATTACKER test-tenant admin account at the device-code prompt.
#>
param(
    [string]$BlueprintName = 'TEST-Delegated-Agent-PoC',
    [string]$TenantId = 'organizations',
    [int]$Port = 8400,
    [ValidateRange(1, 90)][int]$SecretDays = 7
)
. "$PSScriptRoot\_common.ps1"
. "$PSScriptRoot\_delegated.ps1"

Write-Host '== Phase 1: attacker blueprint setup (delegated) ==' -ForegroundColor Cyan
$tok = Get-DelegatedToken -Tenant $TenantId -Scopes @(
    'AgentIdentityBlueprint.Create',
    'AgentIdentityBlueprint.ReadWrite.All',
    'AgentIdentityBlueprint.AddRemoveCreds.All',
    'AgentIdentityBlueprint.UpdateAuthProperties.All',
    'AgentIdentityBlueprintPrincipal.Create',
    'Application.ReadWrite.All',
    'User.Read'
)
$at = $tok.access_token
$attackerTid = (ConvertFrom-Jwt $at).tid
$me = Invoke-Graph -AccessToken $at -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,displayName,userPrincipalName'
Write-Host ("Attacker tenant : {0}" -f $attackerTid) -ForegroundColor Green
Write-Host ("Signed in as    : {0} ({1})" -f $me.displayName, $me.id)

# Keep the details of any earlier blueprint: they are needed to clean it up.
$old = Get-State
if ($old.blueprintAppId) {
    $archive = Join-Path $script:OutDir "state-$($old.blueprintAppId).json"
    Move-Item -Path $script:StateFile -Destination $archive -Force
    Write-Warning "Earlier blueprint '$($old.blueprintName)' still exists. Its details were moved to $archive. Delete that blueprint when you no longer need it."
}

# Create the blueprint (sponsor + owner = current user) and save its IDs at once, so that phase 1b can continue after a failure.
$bp = Invoke-Graph -Method POST -AccessToken $at -ExtraHeaders $script:OData `
    -Uri 'https://graph.microsoft.com/v1.0/applications/microsoft.graph.agentIdentityBlueprint' -Body @{
        '@odata.type'         = 'Microsoft.Graph.AgentIdentityBlueprint'
        displayName           = $BlueprintName
        'sponsors@odata.bind' = @("https://graph.microsoft.com/v1.0/users/$($me.id)")
        'owners@odata.bind'   = @("https://graph.microsoft.com/v1.0/users/$($me.id)")
    }
Set-StateValue -Key 'attackerTenantId'  -Value $attackerTid   | Out-Null
Set-StateValue -Key 'blueprintName'     -Value $BlueprintName | Out-Null
Set-StateValue -Key 'blueprintAppId'    -Value $bp.appId      | Out-Null
Set-StateValue -Key 'blueprintObjectId' -Value $bp.id         | Out-Null
Write-Host ("Blueprint created: {0} appId={1} objectId={2}" -f $BlueprintName, $bp.appId, $bp.id) -ForegroundColor Green

$ready = Set-DelegatedBlueprint -AccessToken $at -ObjectId $bp.id -AppId $bp.appId -Name $BlueprintName -Port $Port -SecretDays $SecretDays

$s = Get-State
Save-Out -Name 'phase1-blueprint.json' -Object ([pscustomobject]@{
    attackerTenantId = $attackerTid; blueprintName = $BlueprintName; blueprintAppId = $s.blueprintAppId; blueprintObjectId = $s.blueprintObjectId
    signInAudience = 'AzureADMultipleOrgs'; requiredResourceAccess = 'Graph User.Read (Scope)'; inheritablePermissions = 'Graph User.Read (scope only)'
    clientAppId = $s.clientAppId; blueprintRedirectUri = $s.blueprintRedirectUri; clientRedirectUri = $s.clientRedirectUri
})
Write-Host ''
if ($ready) { Write-Host 'Phase 1 done. All steps succeeded.' -ForegroundColor Yellow }
else { Write-Warning 'Phase 1 is incomplete. Fix the failure above, then run 1b-continue-attacker.ps1.' }
