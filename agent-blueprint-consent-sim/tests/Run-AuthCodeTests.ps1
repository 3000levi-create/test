# Runs Test-BlueprintAuthCode.ps1 against a fake Graph and token endpoint, with a real localhost listener.
# This proves the script's logic, not how Entra behaves.
$ErrorActionPreference = 'Stop'
$sut = Join-Path $PSScriptRoot '..' 'Test-BlueprintAuthCode.ps1'
$Tgt = '11111111-1111-1111-1111-111111111111'; $global:Pub = '22222222-2222-2222-2222-222222222222'
$script:fail = 0
function Assert($c, $m) { if ($c) { "  ok   $m" | Out-Host } else { $script:fail++; "  FAIL $m" | Out-Host } }
function global:New-FakeToken($h) { 'h.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($h | ConvertTo-Json))).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.SIGNATURE' }
function Reset($opt = @{}) { $global:F = @{ opt = $opt; objs = @{}; grants = @{}; n = 100; challenge = @{}; where = @{}; sps = @{}; consent = @() }; $global:Out = Join-Path ([IO.Path]::GetTempPath()) "ac-$([guid]::NewGuid())" }
function global:Start-Sleep { }
function global:Connect-MgGraph { param($TenantId, $Scopes, $ContextScope, [switch]$NoWelcome, $ClientId) $global:F.ctx = [pscustomobject]@{ TenantId = $TenantId; Scopes = $Scopes } }
function global:Get-MgContext { $global:F.ctx }
function global:Read-Host { param($p) if ($p -like '*browser*') { $global:F.opt['pageError'] } else { 'Contoso Test' } }
# Plays the browser: when the script prints a link, "sign in" and call back.
function global:Write-Host {
    param($Object, $ForegroundColor)
    if ("$Object" -notmatch '^\s+(https://login\S+)$') { return }
    $u = [uri]$Matches[1]; $q = [System.Web.HttpUtility]::ParseQueryString($u.Query); $f = $global:F
    $isBp = $q['client_id'] -eq $f.bpApp
    $reply = "state=$($q['state'])"
    $f.links += @($u.AbsolutePath.Split('/')[1])
    # Two-tenant mode: accepting a link creates the principal and grant in the user's tenant.
    if ($f.cross -and -not $f.opt['noConsent']) {
        $app = $q['client_id']
        if (-not $f.sps[$app]) { $id = "sp-$app"; $f.sps[$app] = $id; $f.objs[$id] = $isBp ? $f.bpName : "$($f.bpName)-client"; $f.where[$id] = $f.userTenant
            $g = "ug-$app"; $f.grants[$g] = [pscustomobject]@{ clientId = $id; consentType = 'Principal'; scope = $isBp ? 'User.Read' : 'access_agent' } }
    }
    if ($q['response_type'] -eq 'code') {
        if ($isBp -and $f.opt['pageError']) { return }
        if ($isBp -and -not $f.opt['bpCode']) { $reply += '&error=invalid_request&error_description=' + [uri]::EscapeDataString($f.opt['bpError'] ?? 'AADSTS82014: agents cannot sign in users') }
        else { $c = "code-$(++$f.n)"; $f.challenge[$c] = $q['code_challenge']; $reply += "&code=$c" }
    }
    $null = Start-ThreadJob { param($a, $b)
        try { Invoke-WebRequest "$a`?code=forged&state=wrong" -SkipHttpErrorCheck | Out-Null } catch { }   # must be ignored
        Invoke-WebRequest "$a`?$b" -SkipHttpErrorCheck | Out-Null } -ArgumentList $q['redirect_uri'], $reply
}
function global:Invoke-MgGraphRequest {
    param($Method, $Uri, $Body, $ContentType, $Headers, $OutputType)
    $f = $global:F; $b = if ($Body) { $Body | ConvertFrom-Json }
    function New-Obj { $id = "id-$(++$f.n)"; $f.objs[$id] = $b.PSObject.Properties['displayName'] ? $b.displayName : $f.last; $f.last = $f.objs[$id]; $f.where[$id] = $f.ctx.TenantId; $id }
    if ("$Uri" -match '/(applications|servicePrincipals)/((id|sp)-[^/?]+)' -and $f.where[$Matches[2]] -and $f.where[$Matches[2]] -ne $f.ctx.TenantId) { throw "wrong tenant for $Uri" }
    switch -Regex ("$Method $Uri") {
        'GET .*/organization' { return [pscustomobject]@{ value = @([pscustomobject]@{ displayName = 'Contoso Test' }) } }
        'GET .*/users/' { return [pscustomobject]@{ id = 'user-9' } }
        'GET .*/me\?' { return [pscustomobject]@{ id = 'admin-1' } }
        "GET .*filter=appId eq '(app-[a-z]+)'" { $id = $f.sps[$Matches[1]]; return [pscustomobject]@{ value = @(if ($id) { [pscustomobject]@{ id = $id } }) } }
        'GET .*/servicePrincipals/([^/]+)/oauth2PermissionGrants' { $sp = $Matches[1]; return [pscustomobject]@{ value = @($f.grants.GetEnumerator() | Where-Object { $_.Value.clientId -eq $sp } | ForEach-Object { [pscustomobject]@{ id = $_.Key; consentType = $_.Value.consentType; scope = $_.Value.scope } }) } }
        'GET .*filter=appId' { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'graph-sp'; oauth2PermissionScopes = @([pscustomobject]@{ id = 'ur'; value = 'User.Read' }) }) } }
        'POST .*/applications/$' { $f.bpApp = 'app-bp'; $f.bpName = $b.displayName; $f.audience = $b.signInAudience; return [pscustomobject]@{ id = New-Obj; appId = 'app-bp' } }
        'POST .*/applications$' { return [pscustomobject]@{ id = New-Obj; appId = 'app-client' } }
        'POST .*/(serviceprincipals/microsoft.*|servicePrincipals)$' { if ($f.opt['failClientSp'] -and $Uri -match 'servicePrincipals$') { throw '500 boom' }; $x = New-Obj; if ($Uri -like '*BlueprintPrincipal') { $f.bpSpTenant = $f.ctx.TenantId }; if ($Uri -like '*agentIdentity') { $f.childBy = 'admin' }; return [pscustomobject]@{ id = $x } }
        'POST .*/oauth2PermissionGrants' { $id = "g-$(++$f.n)"; $f.grants[$id] = $b; return [pscustomobject]@{ id = $id } }
        'POST .*/addPassword' { return [pscustomobject]@{ secretText = 'TOPSECRET' } }
        '(PATCH|POST .*inheritablePermissions)' { return }
        'DELETE .*/oauth2PermissionGrants/(.+)$' { $f.grants.Remove($Matches[1]); return }
        'DELETE .*/(applications|servicePrincipals)/([^/]+)' { $f.objs.Remove($Matches[2]); return }
        'GET .*/(applications|servicePrincipals)/([^/]+)$' { if ($f.objs.ContainsKey($Matches[2])) { return [pscustomobject]@{ displayName = $f.objs[$Matches[2]] } }; throw '404 NotFound' }
    }
    throw "No fake route for $Method $Uri"
}
function global:Invoke-RestMethod {
    param($Method, $Uri, $Body, $ContentType, $Headers)
    $f = $global:F
    if ($Uri -match 'agentIdentity$') {
        if ($f.opt['bpCannotCreate']) { throw '403 Authorization_RequestDenied' }
        $f.childBy = 'blueprint'; $id = "id-$(++$f.n)"; $f.objs[$id] = ($Body | ConvertFrom-Json).displayName; $f.where[$id] = $f.userTenant
        return [pscustomobject]@{ id = $id }
    }
    if ($Body.grant_type -eq 'authorization_code') {
        $h = [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($Body.code_verifier))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        if ($f.challenge[$Body.code] -cne $h) { throw 'AADSTS50148: PKCE mismatch' }
        $aud, $scp = if ($Body.client_id -eq $f.bpApp) { 'graph', 'User.Read' } else { $f.bpApp, 'access_agent' }
        return [pscustomobject]@{ access_token = New-FakeToken @{ aud = $aud; scp = $scp } }
    }
    if ($Body['requested_token_use']) { if ($f.opt['oboFails'] -or ($f.opt['needsAdmin'] -and -not @($f.grants.Values | Where-Object consentType -EQ 'AllPrincipals'))) { throw 'AADSTS65001: no consent' }; return [pscustomobject]@{ access_token = New-FakeToken @{ scp = 'User.Read'; user = 1 } } }
    [pscustomobject]@{ access_token = New-FakeToken @{ idtyp = 'app' } }
}
function global:Invoke-WebRequest {
    param($Uri, $Headers, [switch]$SkipHttpErrorCheck)
    $user = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($s = $Headers.Authorization.Split('.')[1]).PadRight($s.Length + (4 - $s.Length % 4) % 4, '='))) -match '"user"'
    if ($user) { [pscustomobject]@{ StatusCode = 200; Content = '{"id":"user-9"}' } } else { [pscustomobject]@{ StatusCode = 400; Content = '{}' } }
}
$script:port = 18400
function Run([hashtable]$opt, $timeout = 20) {
    Reset $opt
    $F.cross = [bool]$opt['cross']; $F.userTenant = $Tgt; $F.links = @()
    $extra = if ($opt['cross']) { @{ PublisherTenantId = $Pub; UseTenantBAdmin = [bool]$opt['admin'] } } else { @{} }
    $script:err = $null
    try { & $sut -TenantId $Tgt -TestUser 'alex@test' @extra -OutDir $Out -Port ($script:port++) -LinkTimeoutSeconds $timeout *> $null } catch { $script:err = $_ }
    $script:rep = Get-Content "$Out/*/report.md" -Raw -ErrorAction SilentlyContinue
    $script:leak = Get-ChildItem $Out -Recurse -File | Select-String 'TOPSECRET|SIGNATURE|code-1'
    $script:clean = $F.objs.Count -eq 0 -and $F.grants.Count -eq 0
    Remove-Item $Out -Recurse
}
function Row($n) { ($script:rep -split "`n" | Where-Object { $_ -like "| $n |*" }) }

'1. Entra behaves as documented' | Out-Host
Run @{}
Assert (-not $err) "no error $err"
Assert ((1..5 | Where-Object { (Row $_) -match 'AS DOCUMENTED' }).Count -eq 5) 'all five checks as documented'
Assert ($rep -match '\*\*No\. .*OBO did reach Graph') 'answer is No, with the working OBO path'
Assert ($clean -and -not $leak) 'everything deleted, no secret, token or code on disk'
'2. Blueprint does get a code' | Out-Host
Run @{ bpCode = $true }
Assert ($rep -match '\*\*Yes\.' -and (Row 2) -match 'DIFFERENT') 'answer is Yes'
'3. Error shown only on the Entra page' | Out-Host
Run @{ pageError = 'AADSTS82014' } 1
Assert ((Row 2) -match 'AS DOCUMENTED.*AADSTS82014') 'pasted code is used'
'4. Conditional Access blocks the link' | Out-Host
Run @{ bpError = 'AADSTS53003: blocked' }
Assert ((Row 2) -match 'INCONCLUSIVE.*Conditional Access' -and $rep -match 'Not settled') 'not mistaken for the agent rule'
'5. OBO fails' | Out-Host
Run @{ oboFails = $true }
Assert ((Row 5) -match 'DIFFERENT.*AADSTS65001') 'failure and code reported'
'6. Setup fails halfway' | Out-Host
Run @{ failClientSp = $true }
Assert ($err -and $clean) 'partial objects are still deleted'
'7. Two tenants, one user''s consent is enough' | Out-Host
Run @{ cross = $true }
Assert (-not $err) "no error $err"
Assert ($F.audience -eq 'AzureADMultipleOrgs' -and -not ($F.links | Where-Object { $_ -ne $Tgt })) 'multitenant blueprint, links target tenant B'
Assert ((Row 5) -match 'WORKED' -and $rep -match "one user's consent was enough" -and -not (Row 6)) 'answer reported without a tenant-wide grant'
Assert ($rep -match 'Principal \(User.Read\)') 'consent found in tenant B'
Assert ($F.bpSpTenant -eq $Pub -and $F.childBy -eq 'blueprint') 'principal created in tenant A, child created by the blueprint'
Assert ($clean -and -not $leak) 'both tenants cleaned, nothing sensitive on disk'
'8. Two tenants, admin grant needed' | Out-Host
Run @{ cross = $true; needsAdmin = $true }
Assert ((Row 5) -match 'FAILED' -and -not (Row 6)) 'no admin grant in tenant B unless asked'
Run @{ cross = $true; needsAdmin = $true; admin = $true; bpCannotCreate = $true }
Assert ($F.childBy -eq 'admin' -and $rep -match 'tenant B admin created it instead') 'admin creates the child when asked'
Assert ((Row 5) -match 'FAILED' -and (Row 6) -match 'AS DOCUMENTED' -and $rep -match 'but a tenant-wide admin grant was') 'falls back to check 6'
Assert $clean 'both tenants cleaned'
'9. Two tenants, blueprint cannot create a child' | Out-Host
Run @{ cross = $true; bpCannotCreate = $true }
Assert ((Row 5) -match 'INCONCLUSIVE.*no child agent' -and $rep -match 'could not create it \(403' -and $clean) 'reported, not done by the admin'
'10. Two tenants, consent blocked' | Out-Host
Run @{ cross = $true; noConsent = $true }
Assert ($rep -match 'not created, so consent did not go through' -and (Row 5) -match 'INCONCLUSIVE') 'blocked consent is not a result'
Assert ($clean -and -not $err) 'both tenants cleaned'
if ($script:fail) { "$($script:fail) failed" | Out-Host; exit 1 } else { 'All passed' | Out-Host }
