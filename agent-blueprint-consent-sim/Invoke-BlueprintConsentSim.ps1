<#
.SYNOPSIS
  Simulates illicit consent to a Microsoft Entra agent identity blueprint and measures which telemetry records it.

.DESCRIPTION
  Setup    Create a clearly named test blueprint (and its principal, when single-tenant).
  Attack   Consent, tenant-wide grant, child agent creation, agent sign-in. The credential is deleted at the end.
  Collect  Compare what was done with Entra logs and, optionally, a Log Analytics workspace. Writes report.md.
  Cleanup  Remove the grants and objects this run created. Only touches IDs in the run's state file.
  All      Setup, Attack, wait, Collect, Cleanup.

  Run it only in a tenant you are authorised to test. No token or secret is written to disk.

.EXAMPLE
  ./Invoke-BlueprintConsentSim.ps1 -Action All -TenantId <guid> -WorkspaceId <guid>
.EXAMPLE
  # Third-party blueprint: the blueprint lives in a second tenant you own
  ./Invoke-BlueprintConsentSim.ps1 -Action All -TenantId <victim-guid> -PublisherTenantId <publisher-guid>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Setup', 'Attack', 'Collect', 'Cleanup', 'All')][string]$Action,
    # Tenant whose telemetry is being tested (the "victim").
    [Parameter(Mandatory)][guid]$TenantId,
    # Second tenant you own that publishes the blueprint. Omit for the single-tenant scenario.
    [guid]$PublisherTenantId,
    # Public client app for Connect-MgGraph. Omit to use the Microsoft Graph PowerShell app.
    [string]$ManagementClientId,
    # Log Analytics workspace (customer) ID. Omit to check Entra only.
    [string]$WorkspaceId,
    # User: the signed-in user consents for themselves. Admin: tenant-wide consent prompt.
    [ValidateSet('User', 'Admin')][string]$ConsentMode = 'User',
    # Delegated scopes shown in the consent prompt.
    [string[]]$ConsentScopes = @('https://graph.microsoft.com/User.Read', 'https://graph.microsoft.com/Mail.Read'),
    # Low-impact scope for the tenant-wide grant made through Graph.
    [string]$TenantWideScope = 'User.Read',
    [int]$ConsentTimeoutMinutes = 10,
    # Gap between steps, so that log records can be attributed to one step.
    [ValidateRange(15, 600)][int]$StepDelaySeconds = 30,
    # Wait before Collect when -Action All is used.
    [int]$IngestionWaitMinutes = 30,
    [string]$OutDir = (Join-Path $PSScriptRoot 'runs'),
    # Run to continue. Defaults to the most recent one in OutDir.
    [string]$RunId,
    # With All: leave the test objects in place.
    [switch]$KeepObjects,
    # Skip the typed tenant confirmation.
    [switch]$Force
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

$Prefix = 'TEST-ILLICIT-CONSENT-SIM'
$GraphAppId = '00000003-0000-0000-c000-000000000000'
$V1 = 'https://graph.microsoft.com/v1.0'
$Beta = 'https://graph.microsoft.com/beta'
$RedirectUri = 'http://localhost:8400/consent-sim'
$TargetScopes = @(
    'User.Read', 'Directory.Read.All', 'AuditLog.Read.All', 'DelegatedPermissionGrant.ReadWrite.All',
    'AgentIdentityBlueprintPrincipal.Create', 'AgentIdentityBlueprintPrincipal.DeleteRestore.All',
    'AgentIdentity.Create.All', 'AgentIdentity.DeleteRestore.All')
$PublisherScopes = @(
    'User.Read', 'AgentIdentityBlueprint.Create', 'AgentIdentityBlueprint.AddRemoveCreds.All',
    'AgentIdentityBlueprint.UpdateAuthProperties.All', 'AgentIdentityBlueprint.DeleteRestore.All')

$script:ConnectedTenant = $null
$script:State = $null
$script:StatePath = $null

# ---------- helpers ----------

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value }
}

function Get-Now { [DateTimeOffset]::new((Get-Date).ToUniversalTime()).AddSeconds($script:State.clockOffsetSeconds) }

function Save-State { $script:State | ConvertTo-Json -Depth 12 | Set-Content -Path $script:StatePath -Encoding utf8 }

function Connect-Tenant([string]$Tenant) {
    if ($script:ConnectedTenant -eq $Tenant) { return }
    $scopes = @()
    if ($Tenant -eq $script:State.targetTenantId) { $scopes += $TargetScopes }
    if ($Tenant -eq $script:State.publisherTenantId) { $scopes += $PublisherScopes }
    $connect = @{ TenantId = $Tenant; Scopes = @($scopes | Select-Object -Unique); ContextScope = 'Process'; NoWelcome = $true }
    if ($ManagementClientId) { $connect.ClientId = $ManagementClientId }
    Write-Host "Sign in to tenant $Tenant ..." -ForegroundColor Cyan
    Connect-MgGraph @connect | Out-Null
    $ctx = Get-MgContext
    if (-not $ctx -or "$($ctx.TenantId)" -ne $Tenant) { throw "Connected to '$($ctx.TenantId)', expected '$Tenant'. Stopping." }
    $missing = @($connect.Scopes | Where-Object { $_ -notin $ctx.Scopes })
    if ($missing) { throw "Sign-in is missing scopes: $($missing -join ', ')" }
    $script:ConnectedTenant = $Tenant
}
function Connect-Target { Connect-Tenant $script:State.targetTenantId }
function Connect-Publisher { Connect-Tenant $script:State.publisherTenantId }

# Retries cover replication delay after an object is created (404 or 400).
function Invoke-Graph([string]$Method, [string]$Uri, $Body, [int]$Retries = 0) {
    $req = @{ Method = $Method; Uri = $Uri; OutputType = 'PSObject'
        Headers = @{ 'OData-Version' = '4.0'; Prefer = 'include-unknown-enum-members' } }
    if ($Body) { $req.Body = ($Body | ConvertTo-Json -Depth 10); $req.ContentType = 'application/json' }
    for ($i = 0; ; $i++) {
        try { return Invoke-MgGraphRequest @req }
        catch {
            if ($i -ge $Retries) { throw }
            Write-Verbose "Retry $($i + 1) for ${Method} ${Uri}: $($_.Exception.Message)"
            Start-Sleep -Seconds 10
        }
    }
}

function Get-GraphAll([string]$Uri) {
    while ($Uri) {
        $page = Invoke-Graph GET $Uri
        foreach ($v in @(Get-Prop $page 'value')) { if ($null -ne $v) { $v } }
        $Uri = Get-Prop $page '@odata.nextLink'
    }
}

# Runs one step and records what was done, when, and which audit activity the docs lead us to expect.
function Invoke-Step([string]$Id, [string]$Name, [string]$Tenant, [string[]]$Expected, [string]$Basis, [scriptblock]$Script) {
    Write-Host "[$Id] $Name"
    $step = [ordered]@{ id = $Id; name = $Name; tenant = $Tenant; expected = $Expected; basis = $Basis
        start = (Get-Now).ToString('o'); end = $null; windowEnd = (Get-Now).AddMinutes(15).ToString('o'); status = 'RUNNING'; detail = $null }
    $script:State.steps = @($script:State.steps) + $step
    try {
        $step.detail = & $Script
        $step.status = 'DONE'
        Write-Host '      done' -ForegroundColor Green
    }
    catch {
        $step.status = 'FAILED'
        $step.detail = $_.Exception.Message
        Write-Warning "[$Id] failed: $($_.Exception.Message)"
    }
    $step.end = (Get-Now).ToString('o')
    Save-State
    Start-Sleep -Seconds $StepDelaySeconds
    # Close the attribution window after the delay, so late server timestamps still belong to this step.
    $step.windowEnd = (Get-Now).ToString('o')
    Save-State
}
function Test-StepDone([string]$Id) {
    [bool]@($script:State.steps | Where-Object { $_.id -eq $Id -and $_.status -eq 'DONE' })
}

function Get-Token([hashtable]$Body) {
    $uri = "https://login.microsoftonline.com/$($script:State.targetTenantId)/oauth2/v2.0/token"
    for ($i = 0; ; $i++) {
        try { return (Invoke-RestMethod -Method POST -Uri $uri -Body $Body -ContentType 'application/x-www-form-urlencoded').access_token }
        catch { if ($i -ge 6) { throw }; Start-Sleep -Seconds 10 }   # new secrets take time to replicate
    }
}

function Get-TokenClaims([string]$Token) {
    $p = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $p = $p.PadRight($p.Length + (4 - $p.Length % 4) % 4, '=')
    $c = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
    $out = [ordered]@{}
    foreach ($n in 'appid', 'azp', 'oid', 'idtyp', 'uti', 'roles', 'scp', 'xms_par_app_azp', 'xms_act_fct', 'xms_sub_fct') {
        $v = Get-Prop $c $n
        if ($null -ne $v) { $out[$n] = $v }
    }
    $out
}

# ---------- run state ----------

function New-Run {
    $id = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    $dir = Join-Path $OutDir $id
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $script:StatePath = Join-Path $dir 'state.json'
    $offset = 0
    try {
        $date = @((Invoke-WebRequest -Uri 'https://graph.microsoft.com/v1.0/' -SkipHttpErrorCheck).Headers['Date'])[0]
        $offset = [math]::Round(([DateTimeOffset]::Parse($date) - [DateTimeOffset]::new((Get-Date).ToUniversalTime())).TotalSeconds)
    }
    catch { Write-Warning 'Could not measure clock skew; assuming none.' }
    $pub = if ($script:PublisherGiven) { "$PublisherTenantId" } else { "$TenantId" }
    $script:State = [ordered]@{
        runId = $id; targetTenantId = "$TenantId"; publisherTenantId = $pub
        clockOffsetSeconds = $offset; displayName = "$Prefix-$id"
        blueprintObjectId = $null; blueprintAppId = $null; blueprintPrincipalId = $null
        childAgentId = $null; childAgentAppId = $null; grantIds = @(); claims = $null; inherited = $null; steps = @()
    }
    Save-State
}

function Open-Run {
    $id = $RunId
    if (-not $id) {
        $id = Get-ChildItem $OutDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path (Join-Path $_ 'state.json') } | Sort-Object Name | Select-Object -Last 1 -ExpandProperty Name
        if (-not $id) { throw "No run found in $OutDir. Use -Action Setup first." }
    }
    $script:StatePath = Join-Path $OutDir $id 'state.json'
    # DateKind String keeps timestamps as written.
    $script:State = Get-Content $script:StatePath -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    if ($script:State.targetTenantId -ne "$TenantId") { throw "Run $id belongs to tenant $($script:State.targetTenantId), not $TenantId." }
}

function Confirm-Tenants {
    Connect-Target
    $org = @(Get-GraphAll "$V1/organization?`$select=id,displayName")[0]
    Write-Host "`nThis creates a test blueprint and permission grants in: $($org.displayName) ($TenantId)" -ForegroundColor Yellow
    if (-not $Force -and (Read-Host 'Type the tenant display name to continue') -ne $org.displayName) { throw 'Tenant not confirmed. Nothing was created.' }
}

# ---------- actions ----------

function Invoke-Setup {
    New-Run
    $s = $script:State
    $cross = $s.publisherTenantId -ne $s.targetTenantId
    Confirm-Tenants

    Connect-Publisher
    Invoke-Step 'S1' 'Create agent identity blueprint' $s.publisherTenantId @('Add application') 'Documented' {
        $me = Invoke-Graph GET "$V1/me?`$select=id"
        $bp = Invoke-Graph POST "$V1/applications/" @{
            '@odata.type'         = 'Microsoft.Graph.AgentIdentityBlueprint'
            displayName           = $s.displayName
            signInAudience        = $(if ($cross) { 'AzureADMultipleOrgs' } else { 'AzureADMyOrg' })
            'sponsors@odata.bind' = @("$V1/users/$($me.id)")
            'owners@odata.bind'   = @("$V1/users/$($me.id)")
        }
        $s.blueprintObjectId = $bp.id; $s.blueprintAppId = $bp.appId
        "appId $($bp.appId)"
    }
    if (-not (Test-StepDone 'S1')) { throw 'The blueprint was not created, so the run cannot continue.' }

    Invoke-Step 'S2' 'Add redirect URI and access_agent scope' $s.publisherTenantId @('Update application') 'Documented' {
        Invoke-Graph PATCH "$V1/applications/$($s.blueprintObjectId)" @{
            identifierUris = @("api://$($s.blueprintAppId)")
            web            = @{ redirectUris = @($RedirectUri) }
            api            = @{ requestedAccessTokenVersion = 2; oauth2PermissionScopes = @(@{
                        id = [guid]::NewGuid().ToString(); value = 'access_agent'; type = 'User'; isEnabled = $true
                        adminConsentDisplayName = 'Access agent'; adminConsentDescription = 'Telemetry test scope.' }) }
        } -Retries 6 | Out-Null
    }
    Invoke-Step 'S3' 'Mark Microsoft Graph scopes as inheritable by child agents' $s.publisherTenantId @('Update application') 'Assumed' {
        Invoke-Graph POST "$V1/applications/$($s.blueprintObjectId)/microsoft.graph.agentIdentityBlueprint/inheritablePermissions" @{
            resourceAppId     = $GraphAppId
            inheritableScopes = @{ '@odata.type' = 'microsoft.graph.allAllowedScopes' }
        } -Retries 6 | Out-Null
    }
    if (-not $cross) {
        Invoke-Step 'S4' 'Create blueprint principal' $s.targetTenantId @('Add service principal') 'Assumed' {
            $sp = Invoke-Graph POST "$V1/serviceprincipals/microsoft.graph.agentIdentityBlueprintPrincipal" @{ appId = $s.blueprintAppId } -Retries 6
            $s.blueprintPrincipalId = $sp.id
            "principal $($sp.id)"
        }
    }
}

function Find-Principal {
    $s = $script:State
    if (-not $s.blueprintPrincipalId) {
        $sp = @(Get-GraphAll "$V1/servicePrincipals?`$filter=appId eq '$($s.blueprintAppId)'&`$select=id,appId")
        if ($sp) { $s.blueprintPrincipalId = $sp[0].id; Save-State }
    }
    $s.blueprintPrincipalId
}
function Get-Grants {
    $id = Find-Principal
    if ($id) { @(Get-GraphAll "$V1/servicePrincipals/$id/oauth2PermissionGrants") } else { @() }
}

function Invoke-Attack {
    $s = $script:State
    $cross = $s.publisherTenantId -ne $s.targetTenantId
    $q = { param($v) [uri]::EscapeDataString($v) }

    Connect-Target
    $expected = @('Consent to application', 'Add delegated permission grant')
    if ($cross) { $expected = @('Add service principal') + $expected }
    Invoke-Step 'A1' "Interactive $($ConsentMode.ToLower()) consent to the blueprint" $s.targetTenantId $expected 'Assumed' {
        $scope = & $q (($ConsentScopes -replace '\{appId\}', $s.blueprintAppId) -join ' ')
        $common = "client_id=$($s.blueprintAppId)&scope=$scope&redirect_uri=$(& $q $RedirectUri)&state=$($s.runId)"
        $base = "https://login.microsoftonline.com/$($s.targetTenantId)"
        # response_type=none records consent without returning a code or token.
        $url = if ($ConsentMode -eq 'Admin') { "$base/v2.0/adminconsent?$common" }
        else { "$base/oauth2/v2.0/authorize?response_type=none&response_mode=query&prompt=consent&$common" }
        Write-Host "`n  Open this link as the test user and accept. The localhost error page afterwards is expected:`n  $url`n" -ForegroundColor Yellow
        $deadline = (Get-Date).AddMinutes($ConsentTimeoutMinutes)
        while ($true) {
            $grants = @(Get-Grants)
            if ($grants) { break }
            if ((Get-Date) -ge $deadline) { throw "No grant appeared within $ConsentTimeoutMinutes minutes. If the prompt was blocked, tenant policy prevented the attack; note the AADSTS code." }
            Start-Sleep -Seconds 10
        }
        $s.grantIds = @($grants | ForEach-Object { $_.id })
        ($grants | ForEach-Object { "$($_.consentType): $("$($_.scope)".Trim())" }) -join '; '
    }

    if (Find-Principal) {
        Invoke-Step 'A2' "Tenant-wide '$TenantWideScope' grant through Graph (no consent prompt)" $s.targetTenantId @('Add delegated permission grant') 'Assumed' {
            if (@(Get-Grants | Where-Object { $_.consentType -eq 'AllPrincipals' })) { throw 'A tenant-wide grant already exists (admin consent was used), so this step was skipped.' }
            $graphSp = @(Get-GraphAll "$V1/servicePrincipals?`$filter=appId eq '$GraphAppId'&`$select=id")[0]
            $g = Invoke-Graph POST "$V1/oauth2PermissionGrants" @{
                clientId = $s.blueprintPrincipalId; consentType = 'AllPrincipals'; resourceId = $graphSp.id; scope = $TenantWideScope }
            $s.grantIds = @($s.grantIds) + $g.id
            "AllPrincipals: $TenantWideScope"
        }
    }
    else { Write-Warning 'No blueprint principal in the target tenant, so the remaining steps cannot run.'; return }

    $secret = $null
    try {
        Connect-Publisher
        # Assigned through a hashtable so that the step body can hand the secret back without storing it in state.
        $box = @{}
        Invoke-Step 'A3' 'Add client secret to the blueprint' $s.publisherTenantId @('Update application - Certificates and secrets management') 'Assumed' {
            $box.cred = Invoke-Graph POST "$V1/applications/$($s.blueprintObjectId)/addPassword" @{
                passwordCredential = @{ displayName = $s.displayName; endDateTime = (Get-Date).ToUniversalTime().AddHours(4).ToString('yyyy-MM-ddTHH:mm:ssZ') } }
            "keyId $($box.cred.keyId), expires in 4 hours"
        }
        if (-not (Test-StepDone 'A3')) { return }
        $secret = $box.cred.secretText

        Connect-Target
        Invoke-Step 'A4' 'Create child agent identity from the blueprint' $s.targetTenantId @('Add service principal') 'Documented' {
            $me = Invoke-Graph GET "$V1/me?`$select=id"
            $body = @{ displayName = "$($s.displayName)-agent"; agentIdentityBlueprintId = $s.blueprintAppId; 'sponsors@odata.bind' = @("$V1/users/$($me.id)") }
            $uri = "$V1/servicePrincipals/microsoft.graph.agentIdentity"
            $how = 'created by the blueprint itself'
            try {
                $t = Get-Token @{ client_id = $s.blueprintAppId; client_secret = $secret; scope = 'https://graph.microsoft.com/.default'; grant_type = 'client_credentials' }
                $child = Invoke-RestMethod -Method POST -Uri $uri -Headers @{ Authorization = "Bearer $t"; 'OData-Version' = '4.0' } -ContentType 'application/json' -Body ($body | ConvertTo-Json)
            }
            catch {
                # Whether a blueprint holds AgentIdentity.CreateAsManager by default is reported inconsistently.
                $how = "created by the signed-in admin, because the blueprint could not: $($_.Exception.Message)"
                $child = Invoke-Graph POST $uri $body
            }
            $s.childAgentId = $child.id
            $app = Get-Prop $child 'appId'
            $s.childAgentAppId = if ($app) { $app } else { $child.id }
            $how
        }

        if ($s.childAgentId) {
            Invoke-Step 'A5' 'Sign in as the child agent and call Graph once' $s.targetTenantId @() 'Documented' {
                $t1 = Get-Token @{ client_id = $s.blueprintAppId; client_secret = $secret; scope = 'api://AzureADTokenExchange/.default'; fmi_path = $s.childAgentAppId; grant_type = 'client_credentials' }
                $t = Get-Token @{ client_id = $s.childAgentAppId; client_assertion = $t1; scope = 'https://graph.microsoft.com/.default'; grant_type = 'client_credentials'
                    client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer' }
                $s.claims = Get-TokenClaims $t
                # The agent has no app roles, so a 403 is expected. The request is what gets logged.
                $r = Invoke-WebRequest -Uri "$V1/organization" -Headers @{ Authorization = "Bearer $t" } -SkipHttpErrorCheck
                "Graph returned HTTP $($r.StatusCode)"
            }
            try {
                $s.inherited = @(Get-GraphAll "$Beta/servicePrincipals/microsoft.graph.agentIdentity/$($s.childAgentId)/inheritedOauth2PermissionGrants" | ForEach-Object { "$($_.scope)".Trim() })
            }
            catch { $s.inherited = "ERROR: $($_.Exception.Message)" }
            Save-State
        }
    }
    finally {
        $secret = $null
        if ($box.ContainsKey('cred')) {
            $keyId = $box.cred.keyId
            $box.Clear()
            try {
                Connect-Publisher
                Invoke-Graph POST "$V1/applications/$($s.blueprintObjectId)/removePassword" @{ keyId = $keyId } -Retries 3 | Out-Null
                Write-Host 'Blueprint secret removed.'
            }
            catch { Write-Warning "Could not remove the blueprint secret. Run Cleanup now. $($_.Exception.Message)" }
        }
    }
}

# ---------- collection ----------

function ConvertTo-SimpleAudit($r) {
    $json = $r | ConvertTo-Json -Depth 12 -Compress
    $types = @([regex]::Matches($json, '"agentType":"([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -ne 'notAgentic' } | Select-Object -Unique)
    [pscustomobject]@{ time = [DateTimeOffset](Get-Prop $r 'activityDateTime'); activity = Format-Activity (Get-Prop $r 'activityDisplayName'); agentTypes = $types; json = $json }
}

# Activity names vary in dash style and trailing punctuation between docs, Graph and the workspace.
function Format-Activity([string]$Name) { ($Name -replace '\s*[\u2010-\u2015-]\s*', ' - ').Trim(' ', '.') }

function Test-InWindow($Step, [DateTimeOffset]$Time) {
    $Time -ge ([DateTimeOffset]$Step.start).AddSeconds(-5) -and $Time -lt ([DateTimeOffset]$Step.windowEnd).AddSeconds(-5)
}

# $null means the query failed, which is not the same as "no rows".
function Invoke-Workspace([string]$Label, [string]$Query) {
    try { return , @((Invoke-AzOperationalInsightsQuery -WorkspaceId $WorkspaceId -Query $Query).Results) }
    catch { $script:LaErrors[$Label] = $_.Exception.Message; return $null }
}

function Invoke-Collect {
    $s = $script:State
    $dir = Split-Path $script:StatePath
    $script:LaErrors = [ordered]@{}
    Connect-Target
    $steps = @($s.steps)
    if (-not $steps) { throw 'This run has no steps to check.' }
    $from = ([DateTimeOffset]$steps[0].start).AddMinutes(-2).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $to = ([DateTimeOffset]$steps[-1].windowEnd).AddMinutes(5).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $ids = @($s.blueprintObjectId, $s.blueprintAppId, $s.blueprintPrincipalId, $s.childAgentId, $s.childAgentAppId | Where-Object { $_ } | Select-Object -Unique)
    $appIds = @($s.blueprintAppId, $s.childAgentAppId | Where-Object { $_ })

    # Match our IDs anywhere in the record: for grants, the target can be the resource API rather than the client.
    $audit = @(Get-GraphAll "$Beta/auditLogs/directoryAudits?`$filter=activityDateTime ge $from and activityDateTime le $to&`$top=500" |
            ForEach-Object { ConvertTo-SimpleAudit $_ } | Where-Object { $j = $_.json; @($ids | Where-Object { $j.Contains($_) }).Count })
    '[' + (($audit | ForEach-Object { $_.json }) -join ",`n") + ']' | Set-Content (Join-Path $dir 'entra-audit.json')

    $signIns = [ordered]@{}
    foreach ($type in 'interactiveUser', 'nonInteractiveUser', 'servicePrincipal') {
        foreach ($app in $appIds) {
            $label = "$type / $(if ($app -eq $s.blueprintAppId) { 'blueprint' } else { 'child agent' })"
            try {
                $f = "createdDateTime ge $from and createdDateTime le $to and appId eq '$app' and signInEventTypes/any(t: t eq '$type')"
                $signIns[$label] = @(Get-GraphAll "$Beta/auditLogs/signIns?`$filter=$f")
            }
            catch { $signIns[$label] = "ERROR: $($_.Exception.Message)" }
        }
    }
    $signIns | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $dir 'entra-signins.json')

    # Workspace
    $la = [ordered]@{}
    $laAudit = $null
    if ($WorkspaceId) {
        $list = ($ids | ForEach-Object { "'$_'" }) -join ','
        $apps = ($appIds | ForEach-Object { "'$_'" }) -join ','
        $win = "TimeGenerated between (datetime($from) .. datetime($to))"
        $laAudit = Invoke-Workspace 'AuditLogs' "AuditLogs | where $win | where tostring(TargetResources) has_any ($list) or tostring(InitiatedBy) has_any ($list) | project TimeGenerated, OperationName, Raw=tostring(TargetResources)"
        $la['AuditLogs'] = $laAudit
        foreach ($t in 'SigninLogs', 'AADNonInteractiveUserSignInLogs', 'AADServicePrincipalSignInLogs', 'MicrosoftGraphActivityLogs') {
            $la[$t] = Invoke-Workspace $t "$t | where $win | where AppId in ($apps)"
        }
        # No upper bound: alerts fire after the activity.
        $la['SecurityAlert'] = Invoke-Workspace 'SecurityAlert' "SecurityAlert | where TimeGenerated >= datetime($from) | where Entities has_any ($list) or ExtendedProperties has_any ($list) | project TimeGenerated, AlertName, ProviderName, AlertSeverity"
        $la | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $dir 'workspace.json')
    }

    # One row per step and expected activity
    $rows = foreach ($st in $steps) {
        foreach ($exp in @($st.expected)) {
            $row = [ordered]@{ Step = $st.id; Action = $st.name; Activity = $exp; Basis = $st.basis; Entra = ''; AgentTagged = ''; Workspace = '' }
            if ($st.status -ne 'DONE') { $row.Entra = $row.Workspace = 'NOT TESTED' }
            elseif ($st.tenant -ne $s.targetTenantId) { $row.Entra = $row.Workspace = 'OTHER TENANT' }
            else {
                $hit = @($audit | Where-Object { $_.activity -eq $exp -and (Test-InWindow $st $_.time) })
                $row.Entra = if ($hit) { 'YES' } else { 'NO' }
                $tags = @($hit | ForEach-Object { $_.agentTypes } | Select-Object -Unique)
                $row.AgentTagged = if (-not $hit) { '-' } elseif ($tags) { $tags -join ', ' } else { 'NO' }
                $row.Workspace = if (-not $WorkspaceId) { 'NOT CHECKED' }
                elseif ($null -eq $laAudit) { 'QUERY FAILED' }
                elseif (@($laAudit | Where-Object { (Format-Activity $_.OperationName) -eq $exp -and (Test-InWindow $st ([DateTimeOffset]::Parse("$($_.TimeGenerated)", [cultureinfo]::InvariantCulture, 'AssumeUniversal'))) })) { 'YES' }
                else { 'NO' }
            }
            [pscustomobject]$row
        }
    }
    $rows = @($rows)
    $rows | Export-Csv (Join-Path $dir 'coverage.csv') -NoTypeInformation

    # Report
    $md = [System.Collections.Generic.List[string]]::new()
    $md.Add("# Blueprint consent telemetry: run $($s.runId)`n")
    $md.Add("Collected $((Get-Date).ToUniversalTime().ToString('u')). Activity window $from to $to.")
    $md.Add("Scenario: $(if ($s.publisherTenantId -ne $s.targetTenantId) { 'third-party blueprint (published from another tenant)' } else { 'blueprint in the same tenant' }).`n")
    $md.Add("Logs can arrive late. Treat NO as provisional until a second Collect some hours later agrees.`n")
    $md.Add("## Audit coverage`n`n| Step | Action | Audit activity | Expectation | Logged in Entra | Agent-tagged | In workspace |`n|---|---|---|---|---|---|---|")
    foreach ($r in $rows) { $md.Add("| $($r.Step) | $($r.Action) | $($r.Activity) | $($r.Basis) | $($r.Entra) | $($r.AgentTagged) | $($r.Workspace) |") }
    $md.Add("`nExpectation: *Documented* means Microsoft's Agent ID log page maps this blueprint or agent operation to the activity. *Assumed* means the mapping is inferred from ordinary apps, so this run is the evidence.")

    $claimed = foreach ($a in $audit) { if (@($steps | Where-Object { (Test-InWindow $_ $a.time) -and @($_.expected) -contains $a.activity })) { $a } }
    $extra = @($audit | Where-Object { $_ -notin @($claimed) } | Group-Object activity)
    if ($extra) {
        $md.Add("`n## Other audit activities that mention the test objects`n")
        foreach ($e in $extra) { $md.Add("- $($e.Name) ($($e.Count))") }
        $md.Add("`nIf a row above says NO, check whether the action was logged under one of these names.")
    }

    $md.Add("`n## Sign-ins in Entra`n`n| Type / identity | Records |`n|---|---|")
    foreach ($k in $signIns.Keys) { $v = $signIns[$k]; $md.Add("| $k | $(if ($v -is [string]) { $v } else { @($v).Count }) |") }

    if ($WorkspaceId) {
        $md.Add("`n## Workspace tables`n`n| Table | Records for the test objects |`n|---|---|")
        foreach ($k in $la.Keys) {
            $cell = if ($script:LaErrors.Contains($k)) { "QUERY FAILED (often: table not collected). $(("$($script:LaErrors[$k])" -replace '[\r\n|]+', ' '))" } else { @($la[$k]).Count }
            $md.Add("| $k | $cell |")
        }
        $md.Add("`n## Alerts`n")
        if ($script:LaErrors.Contains('SecurityAlert')) { $md.Add('Could not query SecurityAlert.') }
        elseif (@($la['SecurityAlert']).Count) { foreach ($a in $la['SecurityAlert']) { $md.Add("- $($a.TimeGenerated) $($a.AlertName) ($($a.ProviderName), $($a.AlertSeverity))") } }
        else { $md.Add('No alert in SecurityAlert references the test objects.') }
    }

    $md.Add("`n## Permission inheritance`n")
    $inh = $s.inherited
    $md.Add($(if ($inh -is [string]) { "Graph lookup: $inh" } elseif (@($inh).Count) { "Graph beta reports the child agent inherits: $(@($inh) -join '; ')" } elseif ($s.childAgentId) { 'Graph beta reports no inherited grants on the child agent.' } else { 'No child agent was created.' }))
    if ($s.claims) { $md.Add("`nSelected claims in the child agent's app-only token:`n`n``````json`n$($s.claims | ConvertTo-Json)`n``````") }

    $failed = @($steps | Where-Object { $_.status -ne 'DONE' })
    if ($failed) { $md.Add("`n## Steps that did not complete`n"); foreach ($f in $failed) { $md.Add("- **$($f.id) $($f.name)**: $($f.detail)") } }

    $path = Join-Path $dir 'report.md'
    $md -join "`n" | Set-Content $path -Encoding utf8
    $rows | Format-Table Step, Activity, Entra, AgentTagged, Workspace -AutoSize | Out-Host
    Write-Host "Report: $path" -ForegroundColor Green
}

function Remove-SimObject([string]$Label, [string]$GetUri, [string]$DeleteUri) {
    try { $o = Invoke-Graph GET $GetUri }
    catch {
        if ("$($_.Exception.Message)" -match '404|NotFound|ResourceNotFound') { Write-Host "$Label already gone."; return $true }
        Write-Warning "Could not read ${Label}: $($_.Exception.Message)"; return $false
    }
    if (-not "$(Get-Prop $o 'displayName')".StartsWith($Prefix)) { Write-Warning "$Label does not have the test name prefix, so it was not deleted."; return $false }
    try { Invoke-Graph DELETE $DeleteUri | Out-Null; Write-Host "$Label deleted."; return $true }
    catch { Write-Warning "Could not delete ${Label}: $($_.Exception.Message)"; return $false }
}

function Invoke-Cleanup {
    $s = $script:State
    $ok = $true
    Connect-Target
    # Only grants held by the test principal, including any added after the attack.
    foreach ($g in @(Get-Grants)) {
        try { Invoke-Graph DELETE "$V1/oauth2PermissionGrants/$($g.id)" | Out-Null; Write-Host 'Grant deleted.' }
        catch { $ok = $false; Write-Warning "Could not delete grant $($g.id): $($_.Exception.Message)" }
    }
    if ($s.childAgentId) { $ok = (Remove-SimObject 'Child agent' "$V1/servicePrincipals/$($s.childAgentId)" "$V1/servicePrincipals/$($s.childAgentId)/microsoft.graph.agentIdentity") -and $ok }
    if (Find-Principal) { $id = $s.blueprintPrincipalId; $ok = (Remove-SimObject 'Blueprint principal' "$V1/servicePrincipals/$id" "$V1/servicePrincipals/$id/microsoft.graph.agentIdentityBlueprintPrincipal") -and $ok }
    if ($s.blueprintObjectId) {
        Connect-Publisher
        $id = $s.blueprintObjectId
        $ok = (Remove-SimObject 'Blueprint' "$V1/applications/$id" "$V1/applications/$id/microsoft.graph.agentIdentityBlueprint") -and $ok
    }
    if ($ok) { Write-Host 'Cleanup complete. Entra keeps deleted objects restorable for 30 days.' -ForegroundColor Green }
    else { throw 'Cleanup is incomplete. See the warnings, then run Cleanup again.' }
}

# ---------- main ----------

$script:PublisherGiven = $PSBoundParameters.ContainsKey('PublisherTenantId')
if (-not (Get-Command Connect-MgGraph -ErrorAction SilentlyContinue)) { throw 'Install the module first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser' }
if ($WorkspaceId -and $Action -in 'Collect', 'All') {
    if (-not (Get-Command Invoke-AzOperationalInsightsQuery -ErrorAction SilentlyContinue)) { throw '-WorkspaceId needs: Install-Module Az.OperationalInsights -Scope CurrentUser' }
    if (-not (Get-AzContext)) { throw 'Run Connect-AzAccount first, with read access to the workspace.' }
}

switch ($Action) {
    'Setup' { Invoke-Setup }
    'Attack' { Open-Run; Confirm-Tenants; Invoke-Attack }
    'Collect' { Open-Run; Invoke-Collect }
    'Cleanup' { Open-Run; Invoke-Cleanup }
    'All' {
        try {
            Invoke-Setup
            Invoke-Attack
            Write-Host "Waiting $IngestionWaitMinutes minutes for logs ..."
            Start-Sleep -Seconds ($IngestionWaitMinutes * 60)
            Invoke-Collect
        }
        catch { Write-Warning "Run stopped: $($_.Exception.Message)"; throw }
        finally {
            if (-not $KeepObjects -and $script:State -and $script:State.blueprintObjectId) { Invoke-Cleanup }
        }
    }
}
if ($script:State) { Write-Host "Run ID: $($script:State.runId)" }
