# Runs Test-BlueprintAuthCode.ps1 against a fake Graph and token endpoint, with a real localhost listener.
# This proves the script's logic, not how Entra behaves.
$ErrorActionPreference = 'Stop'
$sut = Join-Path $PSScriptRoot '..' 'Test-BlueprintAuthCode.ps1'
$Tgt = '11111111-1111-1111-1111-111111111111'
$script:fail = 0
function Assert($c, $m) { if ($c) { "  ok   $m" | Out-Host } else { $script:fail++; "  FAIL $m" | Out-Host } }
function global:New-FakeToken($h) { 'h.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($h | ConvertTo-Json))).TrimEnd('=').Replace('+', '-').Replace('/', '_') + '.SIGNATURE' }
function Reset($opt = @{}) { $global:F = @{ opt = $opt; objs = @{}; grants = @{}; n = 100; challenge = @{} }; $global:Out = Join-Path ([IO.Path]::GetTempPath()) "ac-$([guid]::NewGuid())" }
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
    function New-Obj { $id = "id-$(++$f.n)"; $f.objs[$id] = $b.PSObject.Properties['displayName'] ? $b.displayName : $f.last; $f.last = $f.objs[$id]; $id }
    switch -Regex ("$Method $Uri") {
        'GET .*/organization' { return [pscustomobject]@{ value = @([pscustomobject]@{ displayName = 'Contoso Test' }) } }
        'GET .*/users/' { return [pscustomobject]@{ id = 'user-9' } }
        'GET .*/me\?' { return [pscustomobject]@{ id = 'admin-1' } }
        'GET .*filter=appId' { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'graph-sp' }) } }
        'POST .*/applications/$' { $f.bpApp = 'app-bp'; return [pscustomobject]@{ id = New-Obj; appId = 'app-bp' } }
        'POST .*/applications$' { return [pscustomobject]@{ id = New-Obj; appId = 'app-client' } }
        'POST .*/(serviceprincipals/microsoft.*|servicePrincipals)$' { if ($f.opt['failClientSp'] -and $Uri -match 'servicePrincipals$') { throw '500 boom' }; return [pscustomobject]@{ id = New-Obj } }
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
    param($Method, $Uri, $Body, $ContentType)
    $f = $global:F
    if ($Body.grant_type -eq 'authorization_code') {
        $h = [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($Body.code_verifier))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        if ($f.challenge[$Body.code] -cne $h) { throw 'AADSTS50148: PKCE mismatch' }
        $aud, $scp = if ($Body.client_id -eq $f.bpApp) { 'graph', 'User.Read' } else { $f.bpApp, 'access_agent' }
        return [pscustomobject]@{ access_token = New-FakeToken @{ aud = $aud; scp = $scp } }
    }
    if ($Body['requested_token_use']) { if ($f.opt['oboFails']) { throw 'AADSTS65001: no consent' }; return [pscustomobject]@{ access_token = New-FakeToken @{ scp = 'User.Read'; user = 1 } } }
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
    $script:err = $null
    try { & $sut -TenantId $Tgt -TestUser 'alex@test' -OutDir $Out -Port ($script:port++) -LinkTimeoutSeconds $timeout *> $null } catch { $script:err = $_ }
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
if ($script:fail) { "$($script:fail) failed" | Out-Host; exit 1 } else { 'All passed' | Out-Host }
