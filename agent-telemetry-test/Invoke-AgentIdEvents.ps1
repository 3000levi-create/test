<#
Triggers Microsoft Entra Agent ID security events once each, in a TEST tenant, and writes a CSV to compare with collected logs.
All objects are new, named TEST-AgentLog-<time>, and are deleted at the end.
One event needs a browser on this computer: the blocked sign-in (13).

Usage: ./Invoke-AgentIdEvents.ps1 -TenantId <test tenant ID>
Needs: Install-Module Microsoft.Graph.Authentication
#>
param(
    [Parameter(Mandatory)][guid]$TenantId,
    [string]$CsvPath = (Join-Path (Get-Location) "AgentIdEvents-$(Get-Date -Format yyyyMMdd-HHmmss).csv"),
    [ValidateRange(30, 600)][int]$PauseSeconds = 30   # the SQL query relies on events being at least 30 seconds apart
)
$ErrorActionPreference = 'Stop'
$graph = 'https://graph.microsoft.com/v1.0'
$login = "https://login.microsoftonline.com/$TenantId"
$redirect = 'http://localhost:8400/'
$name = "TEST-AgentLog-$(Get-Date -Format yyyyMMddHHmmss)"
$rows = New-Object System.Collections.ArrayList
$csvOptions = @{}; if ($PSVersionTable.PSVersion.Major -lt 6) { $csvOptions.NoTypeInformation = $true }
$bp = $sp = $agent = $agent2 = $user = $group = $secret = $t1 = $null

function Graph($Method, $Path, $Body) {
    $p = @{ Method = $Method; Uri = "$graph/$Path"; Headers = @{ 'OData-Version' = '4.0' } }
    if ($Body) { $p.Body = $Body | ConvertTo-Json -Depth 10; $p.ContentType = 'application/json' }
    Invoke-MgGraphRequest @p
}
function New-Agent($DisplayName) {
    $me = "$graph/users/$((Graph GET 'me?$select=id').id)"
    $new = Graph POST 'servicePrincipals/microsoft.graph.agentIdentity' @{ displayName = $DisplayName; agentIdentityBlueprintId = $bp.appId; 'sponsors@odata.bind' = @($me) }
    $appId = $new.appId; if (-not $appId) { $appId = $new.id }
    @{ id = $new.id; appId = $appId }
}
function Get-Token($Body) { (Invoke-RestMethod -Method POST -Uri "$login/oauth2/v2.0/token" -Body $Body).access_token }
function Get-T1($For) { Get-Token @{ client_id = $bp.appId; client_secret = $secret; scope = 'api://AzureADTokenExchange/.default'; fmi_path = $For.appId; grant_type = 'client_credentials' } }
function Get-AgentToken($For) {
    Get-Token @{ client_id = $For.appId; client_assertion = (Get-T1 $For); client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        scope = 'https://graph.microsoft.com/.default'; grant_type = 'client_credentials' }
}
function Read-TestUser($As) { [void](Invoke-RestMethod -Uri "$graph/users/$($user.id)?`$select=id" -Headers @{ Authorization = "Bearer $(Get-AgentToken $As)" }) }

# Short error text, with anything that looks like a token or the test secret removed
function Get-ErrorText($Err) {
    $text = "$($Err.ErrorDetails.Message)"
    if (-not $text) { $text = $Err.Exception.Message }
    if ($text -match '"(?:message|error_description)"\s*:\s*"((?:[^"\\]|\\.)*)"') { $text = $Matches[1] }
    if ($script:secret) { $text = $text.Replace($script:secret, '[removed]') }
    $text = ($text -replace 'eyJ[\w\-.]+', '[removed]' -replace '\\r|\\n|\s+', ' ').Trim()
    if ($text.Length -gt 400) { $text = $text.Substring(0, 400) }
    $text
}

# Runs one event and records it. Retries only 4xx errors, because new objects take time to replicate.
function Invoke-TestEvent {
    param($No, $Name, $Category, $Activity, [switch]$Documented, $Requires = $true, $ObjectId, $AppId, [scriptblock]$Action)
    $result = 'Skipped'; $message = 'An object this event needs was not created.'; $time = [DateTime]::UtcNow
    if ($Requires) {
        for ($try = 1; ; $try++) {
            try {
                $out = & $Action
                $time = [DateTime]::UtcNow; $result = 'Triggered'; $message = ''
                if (-not $ObjectId) { $ObjectId = $out.id; $AppId = $out.appId }
                break
            } catch {
                $time = [DateTime]::UtcNow; $result = 'Failed'; $message = Get-ErrorText $_
                $status = 0; try { $status = [int]$_.Exception.Response.StatusCode } catch { $status = 0 }
                if ($try -ge 5 -or $status -lt 400 -or $status -ge 500 -or $status -eq 409) { break }
                Start-Sleep 10
            }
        }
    }
    $nameStatus = 'unverified'; if ($Documented) { $nameStatus = 'documented for agents' }
    [void]$rows.Add([pscustomobject]@{
        EventNo = $No; Event = $Name; UtcTime = ($time + $clockOffset).ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); ObjectId = $ObjectId; AppId = $AppId
        Result = $result; Error = $message; LogCategory = $Category; ExpectedActivity = $Activity; ActivityNameStatus = $nameStatus
    })
    $rows | ConvertTo-Csv @csvOptions | Set-Content -Path $CsvPath -Encoding UTF8   # saved after every event
    $color = 'Green'; if ($result -ne 'Triggered') { $color = 'Yellow' }
    Write-Host ("{0,-4} {1,-10} {2} {3}" -f $No, $result, $Name, $message) -ForegroundColor $color
    if ($result -ne 'Skipped') { Start-Sleep $PauseSeconds }
}

# Shows a link and waits up to 5 minutes for Entra to redirect back to this computer
function Wait-Browser($Url, $Text) {
    $state = [guid]::NewGuid().ToString()
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($redirect)
    try {
        $listener.Start()
        Write-Host "`n$Text`n$Url&state=$state`n" -ForegroundColor Cyan
        $end = [DateTime]::UtcNow.AddMinutes(5); $wait = $listener.GetContextAsync()
        while ([DateTime]::UtcNow -lt $end) {
            if (-not $wait.Wait(500)) { continue }
            $context = $wait.Result; $query = $context.Request.QueryString
            $page = [Text.Encoding]::UTF8.GetBytes('Received. You can close this tab.')
            $context.Response.OutputStream.Write($page, 0, $page.Length); $context.Response.Close()
            if ($query['state'] -eq $state) { return @{ error = $query['error']; description = $query['error_description'] } }
            $wait = $listener.GetContextAsync()
        }
        throw 'No response from the browser within 5 minutes.'
    } finally { $listener.Close() }
}

Connect-MgGraph -TenantId $TenantId -ContextScope Process -NoWelcome -Scopes @(
    'AgentIdentityBlueprint.Create', 'AgentIdentityBlueprint.ReadWrite.All', 'AgentIdentityBlueprintPrincipal.ReadWrite.All'
    'AgentIdentity.ReadWrite.All', 'AgentIdentity.DeleteRestore.All', 'Application.ReadWrite.All'
    'DelegatedPermissionGrant.ReadWrite.All', 'AppRoleAssignment.ReadWrite.All', 'RoleManagement.ReadWrite.Directory'
    'Group.ReadWrite.All', 'User.ReadWrite.All')
$context = Get-MgContext
if ("$($context.TenantId)" -ne "$TenantId") { throw 'Signed in to the wrong tenant.' }
Write-Host "Tenant $TenantId, account $($context.Account). Test objects: $name. Takes about 20 minutes.`n"

# Correct for a wrong clock on this computer, so that times match the logs
$clockOffset = [TimeSpan]::Zero
try {
    $date = @((Invoke-WebRequest -UseBasicParsing -Uri "$login/v2.0/.well-known/openid-configuration").Headers['Date'])[0]
    $clockOffset = [DateTimeOffset]::Parse($date, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime - [DateTime]::UtcNow
} catch { Write-Warning 'Could not check the clock. Make sure that it is right.' }

try {
    # Helper objects: a disabled user and an empty security group
    try {
        $domain = ((Graph GET 'organization?$select=verifiedDomains').value[0].verifiedDomains | Where-Object { $_.isInitial }).name
        $user = Graph POST 'users' @{ accountEnabled = $false; displayName = "$name-user"; mailNickname = "$name-user"; userPrincipalName = "$name-user@$domain"
            passwordProfile = @{ password = "aA1!$([guid]::NewGuid())"; forceChangePasswordNextSignIn = $true } }
    } catch { Write-Warning "Test user not created: $(Get-ErrorText $_)" }
    try { $group = Graph POST 'groups' @{ displayName = "$name-group"; mailNickname = "$name-group"; mailEnabled = $false; securityEnabled = $true } }
    catch { Write-Warning "Test group not created: $(Get-ErrorText $_)" }
    $graphSp = $null
    try { $graphSp = (Graph GET "servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id").value[0].id }
    catch { Write-Warning "Microsoft Graph service principal not found: $(Get-ErrorText $_)" }

    # 1-3 Create
    Invoke-TestEvent '1' 'Blueprint created' AuditLogs 'Add application' -Documented -Action {
        $me = "$graph/users/$((Graph GET 'me?$select=id').id)"
        $script:bp = Graph POST 'applications/microsoft.graph.agentIdentityBlueprint' @{ displayName = "$name-blueprint"; 'sponsors@odata.bind' = @($me); 'owners@odata.bind' = @($me) }
        $script:bp
    }
    Invoke-TestEvent '2' 'Blueprint principal added' AuditLogs 'Add service principal' -Requires $bp -Action {
        $script:sp = Graph POST 'servicePrincipals/microsoft.graph.agentIdentityBlueprintPrincipal' @{ appId = $bp.appId }
        @{ id = $sp.id; appId = $bp.appId }
    }
    Invoke-TestEvent '3' 'Agent identity created' AuditLogs 'Add service principal' -Documented -Requires $sp -Action {
        $script:agent = New-Agent "$name-agent"
        $script:agent
    }

    # 4 Credentials
    $onBlueprint = @{ Requires = $bp; ObjectId = $bp.id; AppId = $bp.appId; Category = 'AuditLogs'; Activity = 'Update application'; Documented = $true }
    Invoke-TestEvent '4a' 'Secret added to blueprint' @onBlueprint -Action {
        $end = [DateTime]::UtcNow.AddHours(2).ToString('yyyy-MM-ddTHH:mm:ssZ')
        $script:secret = (Graph POST "applications/$($bp.id)/addPassword" @{ passwordCredential = @{ displayName = 'test'; endDateTime = $end } }).secretText
    }
    Invoke-TestEvent '4b' 'Certificate added to blueprint' @onBlueprint -Action {
        $rsa = [Security.Cryptography.RSA]::Create(2048)   # the private key is never saved
        try {
            $request = New-Object Security.Cryptography.X509Certificates.CertificateRequest("CN=$name", $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $cert = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-5), [DateTimeOffset]::UtcNow.AddHours(2))
            Graph PATCH "applications/$($bp.id)" @{ keyCredentials = @(@{ type = 'AsymmetricX509Cert'; usage = 'Verify'; displayName = 'test'; key = [Convert]::ToBase64String($cert.RawData) }) }
        } finally { $rsa.Dispose() }
    }
    Invoke-TestEvent '4c' 'Federated credential added to blueprint' @onBlueprint -Action {
        # .invalid can never be a real issuer, so nobody can use this credential
        Graph POST "applications/$($bp.id)/federatedIdentityCredentials" @{ name = 'test'; issuer = 'https://test.invalid'; subject = "$name"; audiences = @('api://AzureADTokenExchange') }
    }

    # 5 Manifest
    Invoke-TestEvent '5a' 'Redirect URI changed' @onBlueprint -Action { Graph PATCH "applications/$($bp.id)" @{ web = @{ redirectUris = @($redirect) } } }
    Invoke-TestEvent '5b' 'Exposed scope added' @onBlueprint -Action {
        Graph PATCH "applications/$($bp.id)" @{ identifierUris = @("api://$($bp.appId)"); api = @{ oauth2PermissionScopes = @(@{
            id = [guid]::NewGuid().ToString(); value = 'access_agent'; type = 'User'; isEnabled = $true; adminConsentDisplayName = 'Test'; adminConsentDescription = 'Test' }) } }
    }
    Invoke-TestEvent '5c' 'Multitenant setting changed' @onBlueprint -Action {
        $audience = 'AzureADMultipleOrgs'
        if ((Graph GET "applications/$($bp.id)?`$select=signInAudience").signInAudience -eq $audience) { $audience = 'AzureADMyOrg' }
        Graph PATCH "applications/$($bp.id)" @{ signInAudience = $audience }
    }

    # 6 Inheritable permissions
    $onBlueprint.Documented = $false
    Invoke-TestEvent '6' 'Inheritable permissions changed' @onBlueprint -Action {
        Graph POST "applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint/inheritablePermissions" @{
            resourceAppId = '00000003-0000-0000-c000-000000000000'; inheritableScopes = @{ '@odata.type' = 'microsoft.graph.enumeratedScopes'; scopes = @('User.Read') } }
    }

    # 7 Owner and sponsor
    $onBlueprint.Requires = $bp -and $user
    $onBlueprint.Activity = 'Add owner to application'
    Invoke-TestEvent '7a' 'Owner added to blueprint' @onBlueprint -Action { Graph POST "applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint/owners/`$ref" @{ '@odata.id' = "$graph/directoryObjects/$($user.id)" } }
    $onBlueprint.Activity = 'Unknown'
    Invoke-TestEvent '7b' 'Sponsor added to blueprint' @onBlueprint -Action { Graph POST "applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint/sponsors/`$ref" @{ '@odata.id' = "$graph/directoryObjects/$($user.id)" } }

    # 8 Delegated grant, made directly through Graph without a consent screen
    Invoke-TestEvent '8' 'Delegated permission granted to blueprint principal' AuditLogs 'Add delegated permission grant' -Requires ($sp -and $user -and $graphSp) -ObjectId $sp.id -AppId $bp.appId -Action {
        Graph POST 'oauth2PermissionGrants' @{ clientId = $sp.id; consentType = 'Principal'; principalId = $user.id; resourceId = $graphSp; scope = 'User.Read' }
    }

    # 9-11 Access given to the agent
    $onAgent = @{ ObjectId = $agent.id; AppId = $agent.appId; Category = 'AuditLogs' }
    Invoke-TestEvent '9' 'Application role assigned to agent' @onAgent -Activity 'Add app role assignment to service principal' -Requires ($agent -and $graphSp) -Action {
        Graph POST "servicePrincipals/$($agent.id)/appRoleAssignments" @{ principalId = $agent.id; resourceId = $graphSp; appRoleId = '97235f07-e226-4f63-ace3-39588e11d3a1' }   # User.ReadBasic.All
    }
    Invoke-TestEvent '10' 'Entra role given to agent (Message Center Reader)' @onAgent -Activity 'Add member to role' -Requires $agent -Action {
        $role = (Graph GET "roleManagement/directory/roleDefinitions?`$filter=displayName eq 'Message Center Reader'").value[0].id
        Graph POST 'roleManagement/directory/roleAssignments' @{ '@odata.type' = '#microsoft.graph.unifiedRoleAssignment'; principalId = $agent.id; roleDefinitionId = $role; directoryScopeId = '/' }
    }
    Invoke-TestEvent '11' 'Agent added to group' @onAgent -Activity 'Add member to group' -Requires ($agent -and $group) -Action {
        Graph POST "groups/$($group.id)/members/`$ref" @{ '@odata.id' = "$graph/directoryObjects/$($agent.id)" }
    }

    # 12 Agent signs in and reads one user
    $canSignIn = $agent -and $secret
    Invoke-TestEvent '12a' 'Blueprint gets a token for the agent' ServicePrincipalSignInLogs 'Sign-in' -Requires $canSignIn -ObjectId $sp.id -AppId $bp.appId -Action { [void](Get-T1 $agent) }
    Invoke-TestEvent '12b' 'Agent signs in as itself' ServicePrincipalSignInLogs 'Sign-in' -Requires $canSignIn -ObjectId $agent.id -AppId $agent.appId -Action { [void](Get-AgentToken $agent) }
    Invoke-TestEvent '12c' 'Agent reads one user from Graph' MicrosoftGraphActivityLogs 'GET /users/{id}' -Requires ($canSignIn -and $user) -ObjectId $user.id -AppId $agent.appId -Action {
        Read-TestUser $agent
    }

    # 13 Blocked sign-in
    Invoke-TestEvent '13' 'Blocked auth code sign-in with blueprint' SignInLogs 'Sign-in error 82018' -Requires $sp -ObjectId $sp.id -AppId $bp.appId -Action {
        $url = "$login/oauth2/v2.0/authorize?client_id=$($bp.appId)&response_type=code&redirect_uri=$([uri]::EscapeDataString($redirect))&scope=$([uri]::EscapeDataString('https://graph.microsoft.com/User.Read'))"
        $reply = Wait-Browser $url 'EVENT 13: open this link on this computer. Entra should refuse it with AADSTS82018:'
        if ("$($reply.description)" -notmatch 'AADSTS82018') { throw "Expected AADSTS82018, got: $($reply.error) $($reply.description)" }
    }

    # 15 Inherited permissions: a second agent, created after inheritance is set up. It has no access of its own, so its Graph read works only through inheritance.
    $onBlueprint.Requires = $bp; $onBlueprint.Activity = 'Update application'
    Invoke-TestEvent '15a' 'Inheritable application roles set on blueprint' @onBlueprint -Action {
        Graph PATCH "applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint/inheritablePermissions/00000003-0000-0000-c000-000000000000" @{ inheritableRoles = @{ '@odata.type' = 'microsoft.graph.allAllowedRoles' } }
    }
    Invoke-TestEvent '15b' 'Application role assigned to blueprint principal' AuditLogs 'Add app role assignment to service principal' -Requires ($sp -and $graphSp) -ObjectId $sp.id -AppId $bp.appId -Action {
        Graph POST "servicePrincipals/$($sp.id)/appRoleAssignments" @{ principalId = $sp.id; resourceId = $graphSp; appRoleId = '97235f07-e226-4f63-ace3-39588e11d3a1' }   # User.ReadBasic.All
    }
    Invoke-TestEvent '15c' 'Agent identity created with inheritable permissions' AuditLogs 'Add service principal' -Documented -Requires $sp -Action {
        $script:agent2 = New-Agent "$name-agent2"
        $script:agent2
    }
    Invoke-TestEvent '15d' 'Agent uses inherited permission to read one user' MicrosoftGraphActivityLogs 'GET /users/{id}' -Requires ($agent2 -and $secret -and $user) -ObjectId $user.id -AppId $agent2.appId -Action {
        Read-TestUser $agent2
    }

    # 14 Disable
    Invoke-TestEvent '14a' 'Agent disabled' @onAgent -Activity 'Update service principal' -Documented -Requires $agent -Action {
        Graph PATCH "servicePrincipals/$($agent.id)/microsoft.graph.agentIdentity" @{ accountEnabled = $false }
    }
}
finally {
    # 14 Delete. Always runs, also after an error or Ctrl+C.
    $delete = @{ Category = 'AuditLogs' }
    if ($agent2) { try { [void](Graph DELETE "servicePrincipals/$($agent2.id)/microsoft.graph.agentIdentity") } catch { Write-Warning "Delete the second agent $($agent2.id) by hand: $(Get-ErrorText $_)" } }
    Invoke-TestEvent '14b' 'Agent identity deleted' @delete -Activity 'Delete service principal' -Documented -Requires $agent -ObjectId $agent.id -AppId $agent.appId -Action { Graph DELETE "servicePrincipals/$($agent.id)/microsoft.graph.agentIdentity" }
    Invoke-TestEvent '14c' 'Blueprint principal deleted' @delete -Activity 'Remove service principal' -Requires $sp -ObjectId $sp.id -AppId $bp.appId -Action { Graph DELETE "servicePrincipals/$($sp.id)/microsoft.graph.agentIdentityBlueprintPrincipal" }
    Invoke-TestEvent '14d' 'Blueprint deleted' @delete -Activity 'Delete application' -Documented -Requires $bp -ObjectId $bp.id -AppId $bp.appId -Action { Graph DELETE "applications/$($bp.id)/microsoft.graph.agentIdentityBlueprint" }
    foreach ($item in @(@('groups', $group), @('users', $user))) {
        if ($item[1]) { try { [void](Graph DELETE "$($item[0])/$($item[1].id)") } catch { Write-Warning "Delete $($item[0])/$($item[1].id) by hand: $(Get-ErrorText $_)" } }
    }
    $secret = $null
    foreach ($row in $rows) { if ($row.EventNo -in '14b', '14c', '14d' -and $row.Result -eq 'Failed') { Write-Warning "NOT CLEANED UP: $($row.Event), object $($row.ObjectId). Delete it by hand." } }
    [void](Disconnect-MgGraph)
    Write-Host "`nCSV: $CsvPath`nTo check for leftovers, search Entra for: $name"
}
