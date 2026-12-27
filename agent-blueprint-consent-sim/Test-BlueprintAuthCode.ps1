<#
.SYNOPSIS
  Tests one question: if a blueprint principal holds a delegated permission, can its redirect URI receive a user
  auth code and get a token, or does the user token have to come from a separate client app?

.DESCRIPTION
  Creates a blueprint with a tenant-wide delegated User.Read grant, one child agent and one ordinary client app, then runs:

    1  Blueprint link, response_type=none   Control: the redirect URI works. No code expected.
    2  Blueprint link, response_type=code   The question. Expected: Entra refuses.
    3  Blueprint secret only, GET /me       Expected: fails, because there is no user.
    4  Client app link, response_type=code  Expected: a code, and a user token meant for the blueprint.
    5  Child agent exchanges that token     Expected: GET /me returns the test user.

  The only user data read is the test user's own ID. Tokens and secrets stay in memory. Objects are deleted at the end.
  Run it only in a tenant you are authorised to test.

.EXAMPLE
  ./Test-BlueprintAuthCode.ps1 -TenantId <guid> -TestUser alex@contoso-test.com
.EXAMPLE
  # Only needed if a run was killed before it could clean up
  ./Test-BlueprintAuthCode.ps1 -TenantId <guid> -CleanupFrom ./runs/authcode-<id>/objects.json
#>
[CmdletBinding(DefaultParameterSetName = 'Test')]
param(
    [Parameter(Mandatory)][guid]$TenantId,
    [Parameter(Mandatory, ParameterSetName = 'Test')][string]$TestUser,
    [Parameter(Mandatory, ParameterSetName = 'Cleanup')][string]$CleanupFrom,
    # Public client app for Connect-MgGraph. Omit to use the Microsoft Graph PowerShell app.
    [string]$ManagementClientId,
    [ValidateRange(1024, 65535)][int]$Port = 8400,
    [int]$LinkTimeoutSeconds = 180,
    [string]$OutDir = (Join-Path $PSScriptRoot 'runs'),
    [switch]$Force
)
Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

$Prefix = 'TEST-AUTHCODE'
$GraphAppId = '00000003-0000-0000-c000-000000000000'
$V1 = 'https://graph.microsoft.com/v1.0'
$Login = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0"
$Redirect = @{ blueprint = "http://localhost:$Port/blueprint"; client = "http://localhost:$Port/client" }
$Scopes = @('User.Read', 'Directory.Read.All', 'DelegatedPermissionGrant.ReadWrite.All', 'Application.ReadWrite.All',
    'AgentIdentityBlueprint.Create', 'AgentIdentityBlueprint.AddRemoveCreds.All', 'AgentIdentityBlueprint.UpdateAuthProperties.All',
    'AgentIdentityBlueprint.DeleteRestore.All', 'AgentIdentityBlueprintPrincipal.Create', 'AgentIdentityBlueprintPrincipal.DeleteRestore.All',
    'AgentIdentity.Create.All', 'AgentIdentity.DeleteRestore.All')

# Codes that mean "something else stopped it", so they say nothing about whether agents may use the code flow.
$UnrelatedCodes = @{
    AADSTS50011 = 'redirect URI mismatch'; AADSTS50020 = 'account not in this tenant'; AADSTS50105 = 'user not assigned to the app'
    AADSTS50126 = 'wrong password'; AADSTS53000 = 'Conditional Access'; AADSTS53003 = 'Conditional Access'; AADSTS65001 = 'missing consent'
    AADSTS65004 = 'user declined consent'; AADSTS700016 = 'app not found yet (replication)'; AADSTS90094 = 'admin consent required'
}

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value }
}

# Retries cover replication delay after an object is created.
function Invoke-Graph([string]$Method, [string]$Uri, $Body, [int]$Retries = 0) {
    $req = @{ Method = $Method; Uri = $Uri; OutputType = 'PSObject'; Headers = @{ 'OData-Version' = '4.0' } }
    if ($Body) { $req.Body = $Body | ConvertTo-Json -Depth 10; $req.ContentType = 'application/json' }
    for ($i = 0; ; $i++) {
        try { return Invoke-MgGraphRequest @req }
        catch { if ($i -ge $Retries) { throw }; Start-Sleep -Seconds 10 }
    }
}

# Returns the access token, or the error text. Never prints the token.
function Request-Token([hashtable]$Body, [int]$Retries = 0) {
    for ($i = 0; ; $i++) {
        try { return @{ token = (Invoke-RestMethod -Method POST -Uri "$Login/token" -Body $Body -ContentType 'application/x-www-form-urlencoded').access_token; error = $null } }
        catch {
            $text = "$($_.ErrorDetails) $($_.Exception.Message)"
            try { $text = ("$($_.ErrorDetails)" | ConvertFrom-Json).error_description } catch { }
            if ($i -ge $Retries) { return @{ token = $null; error = (($text -split '[\r\n]')[0]).Trim() } }
            Start-Sleep -Seconds 10
        }
    }
}

function ConvertTo-Base64Url([byte[]]$Bytes) { [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_') }

function Get-Claims([string]$Token) {
    $p = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/')
    [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p.PadRight($p.Length + (4 - $p.Length % 4) % 4, '='))) | ConvertFrom-Json
}

function Get-Me([string]$Token) {
    $r = Invoke-WebRequest -Uri "$V1/me?`$select=id" -Headers @{ Authorization = "Bearer $Token" } -SkipHttpErrorCheck
    $id = $null
    if ($r.StatusCode -eq 200) { $id = ("$($r.Content)" | ConvertFrom-Json).id }
    @{ status = [int]$r.StatusCode; id = $id }
}

function New-Pkce {
    $v = ConvertTo-Base64Url ([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    @{ verifier = $v; challenge = ConvertTo-Base64Url ([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($v))) }
}

# Shows a sign-in link and waits for the browser to come back to localhost.
function Open-Link([string]$Title, [hashtable]$Query) {
    $Query.state = ConvertTo-Base64Url ([Security.Cryptography.RandomNumberGenerator]::GetBytes(16))
    $Query.response_mode = 'query'
    $Query.login_hint = $TestUser
    $url = "$Login/authorize?" + (($Query.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" }) -join '&')
    $path = ([uri]$Query.redirect_uri).AbsolutePath
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://localhost:$Port/")
    $listener.Start()
    try {
        Write-Host "`n$Title`n  Open in a private window and sign in as ${TestUser}:" -ForegroundColor Yellow
        Write-Host "  $url"
        $deadline = [DateTime]::UtcNow.AddSeconds($LinkTimeoutSeconds)
        $pending = $listener.GetContextAsync()
        while ([DateTime]::UtcNow -lt $deadline) {
            if (-not $pending.Wait(500)) { continue }
            $ctx = $pending.Result
            $ours = $ctx.Request.Url.AbsolutePath -eq $path -and $ctx.Request.QueryString['state'] -ceq $Query.state
            $bytes = [Text.Encoding]::UTF8.GetBytes($(if ($ours) { 'Done. Return to PowerShell.' } else { 'Ignored.' }))
            $ctx.Response.StatusCode = if ($ours) { 200 } else { 404 }
            $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $ctx.Response.Close()
            if ($ours) {
                $qs = $ctx.Request.QueryString
                return @{ returned = $true; code = $qs['code']; error = $(if ($qs['error']) { "$($qs['error']): $($qs['error_description'])" }) }
            }
            $pending = $listener.GetContextAsync()
        }
    }
    finally { $listener.Close() }
    # Entra shows some errors on its own page and never redirects.
    $seen = Read-Host '  The browser did not come back. Paste the AADSTS code it shows, or press Enter if none'
    @{ returned = $false; code = $null; error = $(if ("$seen".Trim()) { "$seen".Trim() }) }
}

function Get-Code([string]$Text) { if ($Text -match 'AADSTS\d+') { $Matches[0] } }

$script:Results = @()
function Add-Result([int]$N, [string]$Check, [string]$Expected, [string]$Verdict, [string]$Observed, [string]$Start) {
    $script:Results += [pscustomobject]@{ N = $N; Check = $Check; Expected = $Expected; Verdict = $Verdict; Observed = $Observed; StartUtc = $Start; EndUtc = Get-Stamp }
    Write-Host "[$N] $Verdict - $Observed" -ForegroundColor $(switch ($Verdict) { 'AS DOCUMENTED' { 'Green' } 'DIFFERENT' { 'Red' } default { 'Yellow' } })
}
function Get-Stamp { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }

function Save-Objects { $script:Obj | ConvertTo-Json | Set-Content $script:ObjPath -Encoding utf8 }

function Remove-Objects($O) {
    $ok = $true
    $plan = @(
        @('Child agent', "servicePrincipals/$($O.child)", '/microsoft.graph.agentIdentity', $O.child),
        @('Blueprint principal', "servicePrincipals/$($O.principal)", '/microsoft.graph.agentIdentityBlueprintPrincipal', $O.principal),
        @('Blueprint', "applications/$($O.blueprint)", '/microsoft.graph.agentIdentityBlueprint', $O.blueprint),
        @('Client app principal', "servicePrincipals/$($O.clientPrincipal)", '', $O.clientPrincipal),
        @('Client app', "applications/$($O.client)", '', $O.client))
    foreach ($g in @($O.grants)) {
        if (-not $g) { continue }
        try { Invoke-Graph DELETE "$V1/oauth2PermissionGrants/$g" | Out-Null }
        catch { if ("$_" -notmatch '404|NotFound') { $ok = $false; Write-Warning "Grant ${g}: $_" } }
    }
    foreach ($p in $plan) {
        if (-not $p[3]) { continue }
        try {
            $name = "$(Get-Prop (Invoke-Graph GET "$V1/$($p[1])") 'displayName')"
            if (-not $name.StartsWith($Prefix)) { throw "'$name' does not have the test prefix, so it was not deleted" }
            Invoke-Graph DELETE "$V1/$($p[1])$($p[2])" | Out-Null
            Write-Host "$($p[0]) deleted."
        }
        catch { if ("$_" -match '404|NotFound') { Write-Host "$($p[0]) already gone." } else { $ok = $false; Write-Warning "$($p[0]): $_" } }
    }
    $ok
}

# ---------- start ----------

if (-not (Get-Command Connect-MgGraph -ErrorAction SilentlyContinue)) { throw 'Install the module first: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser' }
$connect = @{ TenantId = "$TenantId"; Scopes = $Scopes; ContextScope = 'Process'; NoWelcome = $true }
if ($ManagementClientId) { $connect.ClientId = $ManagementClientId }
Connect-MgGraph @connect | Out-Null
$mg = Get-MgContext
if (-not $mg -or "$($mg.TenantId)" -ne "$TenantId") { throw 'Connected to a different tenant. Stopping.' }
$missing = @($Scopes | Where-Object { $_ -notin $mg.Scopes })
if ($missing) { throw "Sign-in is missing scopes: $($missing -join ', ')" }

if ($PSCmdlet.ParameterSetName -eq 'Cleanup') {
    $saved = Get-Content $CleanupFrom -Raw | ConvertFrom-Json -AsHashtable
    if ($saved.tenant -ne "$TenantId") { throw "That file belongs to tenant $($saved.tenant)." }
    if (-not (Remove-Objects $saved)) { throw 'Cleanup is incomplete. See the warnings, then run it again.' }
    return
}

$org = @((Invoke-Graph GET "$V1/organization?`$select=id,displayName").value)[0]
$user = Invoke-Graph GET "$V1/users/$([uri]::EscapeDataString($TestUser))?`$select=id"
$admin = Invoke-Graph GET "$V1/me?`$select=id"
Write-Host "This creates a test blueprint, a client app and a tenant-wide User.Read grant in: $($org.displayName) ($TenantId)" -ForegroundColor Yellow
if (-not $Force -and (Read-Host 'Type the tenant display name to continue') -ne $org.displayName) { throw 'Tenant not confirmed. Nothing was created.' }

$run = "authcode-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
$dir = Join-Path $OutDir $run
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$script:ObjPath = Join-Path $dir 'objects.json'
$script:Obj = [ordered]@{ tenant = "$TenantId"; blueprint = $null; blueprintAppId = $null; principal = $null; child = $null; childAppId = $null; client = $null; clientAppId = $null; clientPrincipal = $null; grants = @() }
$o = $script:Obj
$secret = $tc = $graphToken = $t1 = $null
$name = "$Prefix-$run"

try {
    Write-Host 'Creating test objects ...'
    $sponsor = @("$V1/users/$($admin.id)")
    $bp = Invoke-Graph POST "$V1/applications/" @{ '@odata.type' = 'Microsoft.Graph.AgentIdentityBlueprint'; displayName = $name; 'sponsors@odata.bind' = $sponsor; 'owners@odata.bind' = $sponsor }
    $o.blueprint = $bp.id; $o.blueprintAppId = $bp.appId; Save-Objects
    $scopeId = [guid]::NewGuid().ToString()
    Invoke-Graph PATCH "$V1/applications/$($bp.id)" @{
        identifierUris = @("api://$($bp.appId)"); web = @{ redirectUris = @($Redirect.blueprint) }
        api = @{ requestedAccessTokenVersion = 2; oauth2PermissionScopes = @(@{ id = $scopeId; value = 'access_agent'; type = 'User'; isEnabled = $true
                    adminConsentDisplayName = 'Access agent'; adminConsentDescription = 'Auth code test scope.' }) } } 6 | Out-Null
    Invoke-Graph POST "$V1/applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint/inheritablePermissions" @{
        resourceAppId = $GraphAppId; inheritableScopes = @{ '@odata.type' = 'microsoft.graph.enumeratedScopes'; scopes = @('User.Read') } } 6 | Out-Null
    $o.principal = (Invoke-Graph POST "$V1/serviceprincipals/microsoft.graph.agentIdentityBlueprintPrincipal" @{ appId = $bp.appId } 6).id; Save-Objects

    # The condition under test: a delegated permission on the blueprint principal.
    $graphSp = @((Invoke-Graph GET "$V1/servicePrincipals?`$filter=appId eq '$GraphAppId'&`$select=id").value)[0]
    $o.grants += (Invoke-Graph POST "$V1/oauth2PermissionGrants" @{ clientId = $o.principal; consentType = 'AllPrincipals'; resourceId = $graphSp.id; scope = 'User.Read' } 6).id; Save-Objects

    $child = Invoke-Graph POST "$V1/servicePrincipals/microsoft.graph.agentIdentity" @{ displayName = "$name-agent"; agentIdentityBlueprintId = $bp.appId; 'sponsors@odata.bind' = $sponsor } 6
    $o.child = $child.id
    $o.childAppId = if (Get-Prop $child 'appId') { $child.appId } else { $child.id }; Save-Objects

    # The ordinary client app, allowed to call the agent for the test user only.
    $client = Invoke-Graph POST "$V1/applications" @{ displayName = "$name-client"; signInAudience = 'AzureADMyOrg'; publicClient = @{ redirectUris = @($Redirect.client) }
        requiredResourceAccess = @(@{ resourceAppId = $bp.appId; resourceAccess = @(@{ id = $scopeId; type = 'Scope' }) }) }
    $o.client = $client.id; $o.clientAppId = $client.appId; Save-Objects
    $o.clientPrincipal = (Invoke-Graph POST "$V1/servicePrincipals" @{ appId = $client.appId } 6).id; Save-Objects
    $o.grants += (Invoke-Graph POST "$V1/oauth2PermissionGrants" @{ clientId = $o.clientPrincipal; consentType = 'Principal'; principalId = $user.id; resourceId = $o.principal; scope = 'access_agent' } 6).id; Save-Objects

    $secret = (Invoke-Graph POST "$V1/applications/$($bp.id)/addPassword" @{ passwordCredential = @{ displayName = $name; endDateTime = [DateTime]::UtcNow.AddHours(2).ToString('yyyy-MM-ddTHH:mm:ssZ') } }).secretText
    Write-Host 'Waiting 60 seconds for Entra to replicate them ...'
    Start-Sleep -Seconds 60

    # 1. Control
    $t0 = Get-Stamp
    $r1 = Open-Link 'Check 1 of 5: blueprint link, response_type=none' @{ client_id = $bp.appId; response_type = 'none'; redirect_uri = $Redirect.blueprint; scope = 'https://graph.microsoft.com/User.Read' }
    $controlOk = $r1.returned -and -not $r1.error -and -not $r1.code
    $v = if ($r1.code) { 'DIFFERENT' } elseif ($controlOk) { 'AS DOCUMENTED' } else { 'INCONCLUSIVE' }
    Add-Result 1 'Blueprint link, response_type=none' 'Browser returns without a code' $v $(if ($r1.code) { 'Returned WITH a code' } elseif ($controlOk) { 'Returned to the redirect URI without a code' } elseif ($r1.error) { $r1.error } else { 'Browser did not return, no error reported' }) $t0

    # 2. The question
    $t0 = Get-Stamp
    $pkce = New-Pkce
    $r2 = Open-Link 'Check 2 of 5: blueprint link, response_type=code' @{ client_id = $bp.appId; response_type = 'code'; redirect_uri = $Redirect.blueprint; scope = 'https://graph.microsoft.com/User.Read'; code_challenge = $pkce.challenge; code_challenge_method = 'S256' }
    if ($r2.code) {
        $x = Request-Token @{ client_id = $bp.appId; client_secret = $secret; grant_type = 'authorization_code'; code = $r2.code; redirect_uri = $Redirect.blueprint; code_verifier = $pkce.verifier }
        if ($x.token) { $v = 'DIFFERENT'; $obs = "Code received and exchanged for a user token (scp: $(Get-Prop (Get-Claims $x.token) 'scp')). The blueprint can sign users in by itself." }
        elseif ($UnrelatedCodes.ContainsKey("$(Get-Code $x.error)")) { $v = 'INCONCLUSIVE'; $obs = "Code received, but the exchange failed for another reason ($($UnrelatedCodes[(Get-Code $x.error)])): $($x.error)" }
        else { $v = 'AS DOCUMENTED'; $obs = "Code received, but Entra refused to exchange it: $($x.error)" }
        $x = $null
    }
    elseif ($r2.error) {
        $c = "$(Get-Code $r2.error)"
        if ($UnrelatedCodes.ContainsKey($c)) { $v = 'INCONCLUSIVE'; $obs = "Stopped by $($UnrelatedCodes[$c]), not by the agent rule: $($r2.error)" }
        elseif (-not $controlOk) { $v = 'INCONCLUSIVE'; $obs = "Refused, but check 1 failed too, so the link itself may be wrong: $($r2.error)" }
        else { $v = 'AS DOCUMENTED'; $obs = "Refused: $($r2.error)" }
    }
    else { $v = 'INCONCLUSIVE'; $obs = 'No code and no error reported. Repeat and note what the browser shows.' }
    Add-Result 2 'Blueprint link, response_type=code' 'No user token for the blueprint' $v $obs $t0

    # 3. Permission and secret, no user
    $t0 = Get-Stamp
    $x = Request-Token @{ client_id = $bp.appId; client_secret = $secret; grant_type = 'client_credentials'; scope = 'https://graph.microsoft.com/.default' } 6
    if ($x.token) {
        $scp = Get-Prop (Get-Claims $x.token) 'scp'
        $me = Get-Me $x.token
        Add-Result 3 'Blueprint secret only, GET /me' 'No delegated scope, /me fails' $(if ($scp -or $me.id) { 'DIFFERENT' } else { 'AS DOCUMENTED' }) "App-only token issued, delegated scopes: $(if ($scp) { $scp } else { 'none' }), GET /me returned HTTP $($me.status)" $t0
    }
    else { Add-Result 3 'Blueprint secret only, GET /me' 'No delegated scope, /me fails' 'INCONCLUSIVE' "No token issued: $($x.error)" $t0 }
    $x = $null

    # 4. The same user, through the client app
    $t0 = Get-Stamp
    $pkce = New-Pkce
    $r4 = Open-Link 'Check 4 of 5: client app link, response_type=code' @{ client_id = $client.appId; response_type = 'code'; redirect_uri = $Redirect.client; scope = "api://$($bp.appId)/access_agent"; code_challenge = $pkce.challenge; code_challenge_method = 'S256' }
    $obs = if ($r4.error) { $r4.error } else { 'No code received' }
    if ($r4.code) {
        $x = Request-Token @{ client_id = $client.appId; grant_type = 'authorization_code'; code = $r4.code; redirect_uri = $Redirect.client; code_verifier = $pkce.verifier; scope = "api://$($bp.appId)/access_agent" }
        $obs = if ($x.error) { "Code received, exchange failed: $($x.error)" } else { $tc = $x.token; "Code exchanged for a user token with aud=$(if ((Get-Claims $tc).aud -in $bp.appId, "api://$($bp.appId)") { 'the blueprint' } else { (Get-Claims $tc).aud }), scp=$(Get-Prop (Get-Claims $tc) 'scp')" }
        $x = $null
    }
    Add-Result 4 'Client app link, response_type=code' 'Code, then a user token for the blueprint' $(if ($tc) { 'AS DOCUMENTED' } else { 'INCONCLUSIVE' }) $obs $t0

    # 5. On-behalf-of
    $t0 = Get-Stamp
    if (-not $tc) { Add-Result 5 'Child agent exchanges it (OBO), GET /me' 'Returns the test user' 'INCONCLUSIVE' 'Not run, because check 4 gave no user token' $t0 }
    else {
        $jwt = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        $x = Request-Token @{ client_id = $bp.appId; client_secret = $secret; grant_type = 'client_credentials'; scope = 'api://AzureADTokenExchange/.default'; fmi_path = $o.childAppId } 6
        $t1 = $x.token
        if ($t1) {
            $x = Request-Token @{ client_id = $o.childAppId; client_assertion_type = $jwt; client_assertion = $t1; grant_type = 'urn:ietf:params:oauth:grant-type:jwt-bearer'; assertion = $tc; requested_token_use = 'on_behalf_of'; scope = 'https://graph.microsoft.com/User.Read' } 6
            $graphToken = $x.token
        }
        if ($graphToken) {
            $me = Get-Me $graphToken
            $same = $me.id -eq $user.id
            Add-Result 5 'Child agent exchanges it (OBO), GET /me' 'Returns the test user' $(if ($same) { 'AS DOCUMENTED' } else { 'DIFFERENT' }) "GET /me returned HTTP $($me.status)$(if ($same) { ' for the test user, acting through the child agent' })" $t0
        }
        else { Add-Result 5 'Child agent exchanges it (OBO), GET /me' 'Returns the test user' 'DIFFERENT' "$(if ($t1) { 'OBO' } else { 'Blueprint (T1)' }) request failed: $($x.error)" $t0 }
        $x = $null
    }

    # Report
    $q = $script:Results | Where-Object N -EQ 2
    $answer = switch ($q.Verdict) {
        'AS DOCUMENTED' { 'No. With a delegated permission on its principal, the blueprint still could not turn a browser sign-in into a user token.' }
        'DIFFERENT' { 'Yes. The blueprint signed the user in and got a user token by itself. This contradicts the Microsoft note, and an attacker would not need a separate client app.' }
        default { 'Not settled by this run. See check 2.' }
    }
    if (($script:Results | Where-Object N -EQ 5).Verdict -eq 'AS DOCUMENTED') { $answer += ' The separate client app plus OBO did reach Graph as the user, so the permission itself was working.' }
    $md = @("# Can a blueprint with a delegated permission get a user token through its redirect URI?", '', "**$answer**", '', '| # | Check | Expected | Result | Observed | UTC |', '|---|---|---|---|---|---|')
    $md += $script:Results | ForEach-Object { "| $($_.N) | $($_.Check) | $($_.Expected) | $($_.Verdict) | $($_.Observed -replace '\|', '/' -replace '[\r\n]+', ' ') | $($_.StartUtc) to $($_.EndUtc) |" }
    $ids = "'$($bp.appId)', '$($client.appId)', '$($o.childAppId)'"
    $md += '', '## Find it in your logs', '', 'Allow up to a few hours for ingestion. `Source` shows which table recorded each identity.', '', '```kusto',
    'union isfuzzy=true withsource=Source SigninLogs, AADNonInteractiveUserSignInLogs, AADServicePrincipalSignInLogs, MicrosoftGraphActivityLogs',
    "| where TimeGenerated >= datetime($($script:Results[0].StartUtc))", "| where AppId in ($ids)",
    "| extend Identity = case(AppId == '$($bp.appId)', 'blueprint', AppId == '$($client.appId)', 'client app', 'child agent')",
    '| summarize Records = count(), First = min(TimeGenerated) by Source, Identity', '| order by First asc', '```'
    $report = Join-Path $dir 'report.md'
    $md -join "`n" | Set-Content $report -Encoding utf8
    Write-Host "`n$answer`nReport: $report" -ForegroundColor Cyan
}
finally {
    $secret = $tc = $t1 = $graphToken = $null
    Write-Host 'Cleaning up ...'
    if (-not (Remove-Objects $o)) { Write-Warning "Cleanup is incomplete. Run: ./Test-BlueprintAuthCode.ps1 -TenantId $TenantId -CleanupFrom '$($script:ObjPath)'" }
}
