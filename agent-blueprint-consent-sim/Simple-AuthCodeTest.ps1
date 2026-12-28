# Grants delegated User.Read to a blueprint principal, then tries the auth code flow with the blueprint itself.
# Usage: ./Simple-AuthCodeTest.ps1 -TenantId <test tenant ID>
param([Parameter(Mandatory)][guid]$TenantId)
$ErrorActionPreference = 'Stop'
$graph = 'https://graph.microsoft.com/v1.0'
$login = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0"
$redirect = 'http://localhost:8400/'
function Graph($Method, $Path, $Body) {
    $p = @{ Method = $Method; Uri = "$graph/$Path"; Headers = @{ 'OData-Version' = '4.0' } }
    if ($Body) { $p.Body = $Body | ConvertTo-Json -Depth 10; $p.ContentType = 'application/json' }
    for ($i = 1; ; $i++) { try { return Invoke-MgGraphRequest @p } catch { if ($i -ge 5) { throw }; Start-Sleep 10 } }
}

Connect-MgGraph -TenantId $TenantId -ContextScope Process -NoWelcome -Scopes 'User.Read', 'Directory.Read.All', 'DelegatedPermissionGrant.ReadWrite.All',
    'AgentIdentityBlueprint.Create', 'AgentIdentityBlueprint.ReadWrite.All', 'AgentIdentityBlueprintPrincipal.Create', 'AgentIdentityBlueprintPrincipal.DeleteRestore.All'
if ("$((Get-MgContext).TenantId)" -ne "$TenantId") { throw 'Signed in to the wrong tenant.' }

$bp = $sp = $listener = $null
try {
    # 1. Blueprint, secret, principal
    $me = "$graph/users/$((Graph GET 'me').id)"
    $bp = Graph POST 'applications/' @{ '@odata.type' = 'Microsoft.Graph.AgentIdentityBlueprint'; displayName = 'TEST-AuthCode-Blueprint'; 'sponsors@odata.bind' = @($me); 'owners@odata.bind' = @($me) }
    Graph PATCH "applications/$($bp.id)" @{ web = @{ redirectUris = @($redirect) } } | Out-Null
    $secret = (Graph POST "applications/$($bp.id)/addPassword" @{ passwordCredential = @{ displayName = 'test'; endDateTime = (Get-Date).ToUniversalTime().AddHours(2).ToString('yyyy-MM-ddTHH:mm:ssZ') } }).secretText
    $sp = Graph POST 'serviceprincipals/microsoft.graph.agentIdentityBlueprintPrincipal' @{ appId = $bp.appId }

    # 2. Delegated permission on the blueprint principal
    $graphSp = (Graph GET "servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id").value[0].id
    Graph POST 'oauth2PermissionGrants' @{ clientId = $sp.id; consentType = 'AllPrincipals'; resourceId = $graphSp; scope = 'User.Read' } | Out-Null
    Write-Host 'Blueprint principal has delegated User.Read. Waiting 60 seconds for replication ...'
    Start-Sleep 60

    # 3. Auth code request, with the blueprint as the client
    $state = [guid]::NewGuid().ToString()
    $scope = [uri]::EscapeDataString('https://graph.microsoft.com/User.Read')
    $listener = [System.Net.HttpListener]::new(); $listener.Prefixes.Add($redirect); $listener.Start()
    Write-Host "`nOpen this link on this computer and sign in as a test user:`n$login/authorize?client_id=$($bp.appId)&response_type=code&response_mode=query&redirect_uri=$([uri]::EscapeDataString($redirect))&scope=$scope&state=$state`n" -ForegroundColor Yellow
    Write-Host 'Waiting up to 5 minutes. If Microsoft shows an error page, note its AADSTS code.'
    $end = [DateTime]::UtcNow.AddMinutes(5); $query = $null; $wait = $listener.GetContextAsync()
    while (-not $query -and [DateTime]::UtcNow -lt $end) {
        if (-not $wait.Wait(500)) { continue }
        $c = $wait.Result
        if ($c.Request.QueryString['state'] -eq $state) { $query = $c.Request.QueryString }
        $c.Response.Close(); $wait = $listener.GetContextAsync()
    }

    # 4. Result
    if (-not $query) { Write-Host 'RESULT: no auth code reached the redirect URI. The AADSTS code in the browser says why.' -ForegroundColor Cyan }
    elseif (-not $query['code']) { Write-Host "RESULT: no auth code. $($query['error']): $($query['error_description'])" -ForegroundColor Cyan }
    else {
        Write-Host 'Auth code received. Exchanging it for a token ...'
        try {
            $t = Invoke-RestMethod -Method POST -Uri "$login/token" -Body @{ client_id = $bp.appId; client_secret = $secret; grant_type = 'authorization_code'; code = $query['code']; redirect_uri = $redirect }
            Write-Host "RESULT: the blueprint got a USER token. Scopes: $($t.scope)" -ForegroundColor Red
        }
        catch { Write-Host "RESULT: code received, but the exchange was refused. $($_.ErrorDetails.Message) $($_.Exception.Message)" -ForegroundColor Cyan }
    }
}
finally {
    if ($listener) { $listener.Close() }
    if ($sp) { try { Graph DELETE "servicePrincipals/$($sp.id)/microsoft.graph.agentIdentityBlueprintPrincipal" | Out-Null } catch { Write-Warning "Delete the blueprint principal $($sp.id) by hand: $_" } }
    if ($bp) { try { Graph DELETE "applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint" | Out-Null } catch { Write-Warning "Delete the blueprint $($bp.id) by hand: $_" } }
    Write-Host 'Cleanup finished.'
}
