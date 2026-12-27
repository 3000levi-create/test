# Runs the real script against an in-memory fake of Graph. No network, no tenant.
# This proves the script's logic, not how Entra behaves.
$ErrorActionPreference = 'Stop'
$sim = Join-Path $PSScriptRoot '..' 'Invoke-BlueprintConsentSim.ps1'
$global:Tgt = '11111111-1111-1111-1111-111111111111'; $global:Pub = '22222222-2222-2222-2222-222222222222'
$script:fail = 0
function Assert($cond, $msg) { if ($cond) { Write-Host "  ok   $msg" } else { $script:fail++; Write-Host "  FAIL $msg" -ForegroundColor Red } }

$script:dirs = @()
function Reset($opt = @{}) {
    $global:F = @{ now = [DateTimeOffset]::UtcNow; tenant = $null; audit = @(); grants = @(); objs = @{}; deleted = @(); secrets = 0; opt = $opt; n = 100 }
    $global:Out = Join-Path ([IO.Path]::GetTempPath()) ("sim-" + [guid]::NewGuid())
    $script:dirs += $global:Out
}
function global:New-FakeId { $global:F.n++; '{0:d8}-aaaa-bbbb-cccc-000000000000' -f $global:F.n }
function global:Add-Audit($activity, $id, $type) {
    if ($activity -in $global:F.opt['dropAudit']) { return }
    $global:F.audit += [pscustomobject]@{ tenant = $global:F.tenant; activityDateTime = $global:F.now.ToString('o'); activityDisplayName = $activity
        targetResources = @([pscustomobject]@{ id = $id; agentType = $type }) }
}
function global:Connect-MgGraph { param($TenantId, $Scopes, $ContextScope, [switch]$NoWelcome, $ClientId) $global:F.tenant = $TenantId; $global:F.scopes = $Scopes }
function global:Get-MgContext { [pscustomobject]@{ TenantId = $global:F.tenant; Scopes = $global:F.scopes } }
function global:Get-AzContext { 'ctx' }
# Fake clock: sleeping advances it, and each request takes one second.
function global:Get-Date { $global:F.now.UtcDateTime }
function global:Start-Sleep { param($Seconds, $Milliseconds) $global:F.now = $global:F.now.AddSeconds([double]$Seconds) }
function global:Read-Host { param($p) $global:F.opt['typed'] ?? 'Contoso Test' }
function global:Add-Principal { $id = New-FakeId; $global:F.sp = $id; $global:F.objs[$id] = $global:F.name; Add-Audit 'Add service principal' $id 'agentIdentityBlueprintPrincipal' }
function global:Invoke-MgGraphRequest {
    param($Method, $Uri, $Body, $ContentType, $Headers, $OutputType)
    $b = if ($Body) { $Body | ConvertFrom-Json }
    $f = $global:F
    $f.now = $f.now.AddSeconds(1)
    switch -Regex ("$Method $Uri") {
        'GET .*/organization' { return [pscustomobject]@{ value = @([pscustomobject]@{ id = $f.tenant; displayName = 'Contoso Test' }) } }
        'GET .*/me\?' { return [pscustomobject]@{ id = 'user-1' } }
        'POST .*/applications/$' {
            $f.app = New-FakeId; $f.appId = New-FakeId; $f.name = $b.displayName; $f.audience = $b.signInAudience; $f.objs[$f.app] = $b.displayName
            Add-Audit 'Add application' $f.app 'agenticApp'; return [pscustomobject]@{ id = $f.app; appId = $f.appId } }
        'PATCH .*/applications/' { Add-Audit 'Update application' $f.app 'agenticApp'; return }
        'POST .*/inheritablePermissions' { Add-Audit 'Update application' $f.app 'agenticApp'; return [pscustomobject]@{} }
        'POST .*agentIdentityBlueprintPrincipal' { Add-Principal; return [pscustomobject]@{ id = $f['sp'] } }
        "GET .*filter=appId eq '00000003" { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'graph-sp' }) } }
        'GET .*servicePrincipals\?.*filter=appId' {
            if (-not $f['sp'] -and -not $f.opt['blockConsent']) { Add-Principal }
            return [pscustomobject]@{ value = @(if ($f['sp']) { [pscustomobject]@{ id = $f['sp']; appId = $f.appId } }) } }
        'GET .*/oauth2PermissionGrants' {
            if (-not $f.grants -and -not $f.opt['blockConsent'] -and -not $f['cleaning']) {
                $f.grants += [pscustomobject]@{ id = 'g1'; consentType = 'Principal'; scope = 'User.Read Mail.Read' }
                Add-Audit 'Consent to application' $f['sp'] 'agentIdentityBlueprintPrincipal'; Add-Audit 'Add delegated permission grant' $f['sp'] $null }
            return [pscustomobject]@{ value = @($f.grants) } }
        'POST .*/oauth2PermissionGrants' { $g = [pscustomobject]@{ id = 'g2'; consentType = $b.consentType; scope = $b.scope }; $f.grants += $g; Add-Audit 'Add delegated permission grant' $f['sp'] $null; return $g }
        'POST .*/addPassword' { $f.secrets++; Add-Audit ("Update application $([char]0x2013) Certificates and secrets management") $f.app 'agenticApp'; return [pscustomobject]@{ keyId = 'k1'; secretText = 'TOPSECRET' } }
        'POST .*/removePassword' { $f.secrets--; return }
        'GET .*/inheritedOauth2PermissionGrants' { return [pscustomobject]@{ value = @([pscustomobject]@{ scope = 'User.Read' }) } }
        'POST .*microsoft.graph.agentIdentity$' { $id = New-FakeId; $f.objs[$id] = $b.displayName; Add-Audit 'Add service principal' $id 'agenticAppInstance'; return [pscustomobject]@{ id = $id } }
        'GET .*/directoryAudits' { return [pscustomobject]@{ value = @($f.audit | Where-Object tenant -EQ $f.tenant) } }
        'GET .*/signIns' { if ($f.opt['signInError']) { throw '403 Forbidden' }; return [pscustomobject]@{ value = @() } }
        'DELETE .*/oauth2PermissionGrants/(.+)$' { $f['cleaning'] = $true; $f.grants = @($f.grants | Where-Object id -NE $Matches[1]); return }
        'DELETE .*/(applications|servicePrincipals)/([^/]+)/' { $f.deleted += $Matches[2]; $f.objs.Remove($Matches[2]); return }
        'GET .*/(applications|servicePrincipals)/([^/]+)$' { if ($f.objs.ContainsKey($Matches[2])) { return [pscustomobject]@{ displayName = $f.objs[$Matches[2]] } }; throw '404 NotFound' }
    }
    throw "Fake Graph has no route for $Method $Uri"
}
function global:Invoke-RestMethod {
    param($Method, $Uri, $Body, $Headers, $ContentType)
    if ($Uri -match 'agentIdentity$') {
        if ($global:F.opt['blueprintCannotCreate']) { throw '403 Authorization_RequestDenied' }
        $id = New-FakeId; $global:F.objs[$id] = ($Body | ConvertFrom-Json).displayName
        Add-Audit 'Add service principal' $id 'agenticAppInstance'; return [pscustomobject]@{ id = $id }
    }
    $claims = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{ appid = $Body.client_id; xms_par_app_azp = $global:F.appId; secretclaim = 'nope' } | ConvertTo-Json))).TrimEnd('=')
    [pscustomobject]@{ access_token = "h.$claims.SIGNATURE" }
}
function global:Invoke-WebRequest { param($Uri, $Headers, [switch]$SkipHttpErrorCheck) [pscustomobject]@{ StatusCode = 403; Headers = @{ Date = @($global:F.now.ToString('r')) } } }
function global:Invoke-AzOperationalInsightsQuery {
    param($WorkspaceId, $Query)
    if ($Query -like 'MicrosoftGraphActivityLogs*') { throw "Failed to resolve table 'MicrosoftGraphActivityLogs'" }
    $rows = if ($Query -like 'AuditLogs*') { $global:F.audit | Where-Object { $_.tenant -eq $global:Tgt -and $_.activityDisplayName -ne 'Consent to application' } | ForEach-Object { [pscustomobject]@{ TimeGenerated = $_.activityDateTime; OperationName = $_.activityDisplayName; Raw = '' } } }
    [pscustomobject]@{ Results = @($rows | Where-Object { $_ }) }
}
function Read-Run { $d = (Get-ChildItem $global:Out -Directory)[0].FullName
    @{ dir = $d; cov = @(Import-Csv "$d/coverage.csv" -ErrorAction SilentlyContinue); report = (Get-Content "$d/report.md" -Raw -ErrorAction SilentlyContinue); state = (Get-Content "$d/state.json" -Raw | ConvertFrom-Json) } }
$common = @{ TenantId = $Tgt; StepDelaySeconds = 30; IngestionWaitMinutes = 0 }

Write-Host '1. Single tenant, everything logged except consent in the workspace'
Reset
& $sim -Action All @common -OutDir $Out -WorkspaceId 'ws' *> $null
$r = Read-Run
Assert (-not ($r.state.steps | Where-Object status -NE 'DONE')) 'all steps completed'
Assert (-not ($r.cov | Where-Object Entra -NE 'YES')) 'every expected activity found in Entra'
$c = $r.cov | Where-Object Activity -EQ 'Consent to application'
Assert ($c.Workspace -eq 'NO' -and $c.AgentTagged -eq 'agentIdentityBlueprintPrincipal') 'consent missing from workspace is reported as NO'
Assert (($r.cov | Where-Object { $_.Step -eq 'A2' }).AgentTagged -eq 'NO') 'untagged grant is reported'
Assert ($r.report -match 'MicrosoftGraphActivityLogs \| QUERY FAILED') 'missing table is not reported as zero'
Assert ($r.report -match 'No alert in SecurityAlert') 'no alert is stated'
Assert ($F.objs.Count -eq 0 -and $F.grants.Count -eq 0) 'cleanup removed objects and grants'
Assert ($F.secrets -eq 0) 'client secret removed'
Assert (-not (Get-ChildItem $r.dir -File | Select-String -Pattern 'TOPSECRET|SIGNATURE|secretclaim')) 'no secret or token on disk'

Write-Host '2. Consent blocked by policy'
Reset @{ blockConsent = $true }
& $sim -Action All @common -OutDir $Out -ConsentTimeoutMinutes 0 *> $null
$r = Read-Run
Assert (($r.cov | Where-Object Step -EQ 'A1' | Select-Object -First 1).Entra -eq 'NOT TESTED') 'blocked consent is NOT TESTED, not a telemetry gap'
Assert ($r.report -match 'tenant policy prevented the attack') 'report explains the block'

Write-Host '3. Third-party blueprint'
Reset @{ blueprintCannotCreate = $true; signInError = $true }
& $sim -Action All @common -OutDir $Out -PublisherTenantId $Pub *> $null
$r = Read-Run
Assert ($F.audience -eq 'AzureADMultipleOrgs') 'blueprint is multitenant'
Assert (($r.cov | Where-Object Step -EQ 'S1').Entra -eq 'OTHER TENANT') 'publisher-side steps are marked as another tenant'
Assert (($r.cov | Where-Object { $_.Step -eq 'A1' -and $_.Activity -eq 'Add service principal' }).Entra -eq 'YES') 'principal created by consent is found'
Assert (($r.state.steps | Where-Object id -EQ 'A4').detail -match 'signed-in admin') 'child creation falls back to the admin'
Assert ($r.report -match 'interactiveUser / blueprint \| ERROR') 'sign-in query error is shown'
Assert ($F.objs.Count -eq 0 -and $F.secrets -eq 0) 'cleanup removed everything in both tenants'

Write-Host '4. Missing event, wrong tenant name, foreign object'
Reset @{ dropAudit = @('Add delegated permission grant') }
& $sim -Action All @common -OutDir $Out -KeepObjects *> $null
$r = Read-Run
Assert (($r.cov | Where-Object Step -EQ 'A2').Entra -eq 'NO') 'missing event is reported as NO'
$F.objs[$F.app] = 'Payroll'
$err = $null; try { & $sim -Action Cleanup -TenantId $Tgt -OutDir $Out *> $null } catch { $err = $_ }
Assert ($err -and $F.objs.ContainsKey($F.app)) 'cleanup refuses an object without the test prefix'
Reset @{ typed = 'nope' }
$err = $null; try { & $sim -Action Setup @common -OutDir $Out *> $null } catch { $err = $_ }
Assert ("$err" -match 'not confirmed' -and $F.objs.Count -eq 0) 'nothing is created without confirmation'

$script:dirs | Where-Object { Test-Path $_ } | Remove-Item -Recurse
if ($script:fail) { Write-Host "$($script:fail) failed" -ForegroundColor Red; exit 1 } else { Write-Host 'All passed' -ForegroundColor Green }
