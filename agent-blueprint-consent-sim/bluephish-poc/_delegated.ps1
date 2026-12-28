# Blueprint configuration for the delegated (auth code + OBO) test. Used by phase 1 and phase 1b.
# Dot-source after _common.ps1.

$script:UserReadScope = 'e1fe6dd8-ba31-4d61-89e7-88639da4683d'  # Microsoft Graph User.Read (Delegated)
$script:OData = @{ 'OData-Version' = '4.0' }

# Runs one step, retrying because new objects take time to replicate. Returns $true or $false.
function Invoke-ConfigStep {
    param([string]$Label, [scriptblock]$Action, [int]$Tries = 4)
    for ($i = 1; $i -le $Tries; $i++) {
        try { & $Action | Out-Null; Write-Host "OK   $Label" -ForegroundColor Green; return $true }
        catch {
            $msg = $_.Exception.Message
            if ($_.ErrorDetails) { $msg = "$msg $($_.ErrorDetails.Message)" }   # PowerShell 7 keeps the Graph error here
            if ($i -lt $Tries) { Start-Sleep -Seconds 10 }
        }
    }
    Write-Warning "FAIL ${Label}: $msg"
    return $false
}

# Safe to run again on the same blueprint.
function Set-DelegatedBlueprint {
    param([string]$AccessToken, [string]$ObjectId, [string]$AppId, [string]$Name, [int]$Port, [int]$SecretDays)
    $at = $AccessToken
    $app = "https://graph.microsoft.com/v1.0/applications/$ObjectId"
    $inherit = "$app/microsoft.graph.agentIdentityBlueprint/inheritablePermissions"
    $blueprintRedirect = "http://localhost:$Port/blueprint"
    $clientRedirect = "http://localhost:$Port/client"
    $ok = @()

    # A. Multi-tenant, delegated User.Read (type Scope, not Role), redirect URI for the consent link
    $ok += Invoke-ConfigStep 'multi-tenant + delegated User.Read + redirect URI' {
        Invoke-Graph -Method PATCH -AccessToken $at -Uri $app -ExtraHeaders $script:OData -Body @{
            signInAudience         = 'AzureADMultipleOrgs'
            requiredResourceAccess = @(@{ resourceAppId = $script:GraphAppId; resourceAccess = @(@{ id = $script:UserReadScope; type = 'Scope' }) })
            web                    = @{ redirectUris = @($blueprintRedirect) }
        }
    }

    # B. The access_agent scope: the client app asks for this, so the user token is issued for the blueprint
    $scopeId = $null
    try {
        $current = Invoke-Graph -AccessToken $at -Uri "$app`?`$select=id,api"
        $scopeId = ($current.api.oauth2PermissionScopes | Where-Object { $_.value -eq 'access_agent' } | Select-Object -First 1).id
    } catch { Write-Verbose "No existing scope found: $_" }
    if ($scopeId) { Write-Host 'OK   access_agent scope already present' -ForegroundColor DarkGray; $ok += $true }
    else {
        $scopeId = [guid]::NewGuid().ToString()
        $ok += Invoke-ConfigStep 'access_agent scope' {
            Invoke-Graph -Method PATCH -AccessToken $at -Uri $app -ExtraHeaders $script:OData -Body @{
                identifierUris = @("api://$AppId")
                api            = @{
                    requestedAccessTokenVersion = 2
                    oauth2PermissionScopes      = @(@{
                        id = $scopeId; value = 'access_agent'; type = 'User'; isEnabled = $true
                        adminConsentDisplayName = 'Access agent'; adminConsentDescription = 'Access the test agent as the signed-in user.'
                        userConsentDisplayName  = 'Access agent'; userConsentDescription  = 'Access the test agent as you.'
                    })
                }
            }
        }
    }

    # C. Child agents inherit delegated User.Read only. Replaces any earlier entry, such as all scopes + roles.
    try { Invoke-Graph -Method DELETE -AccessToken $at -Uri "$inherit/$($script:GraphAppId)" -ExtraHeaders $script:OData | Out-Null }
    catch { Write-Verbose "No earlier inheritablePermissions entry: $_" }
    $ok += Invoke-ConfigStep 'inheritablePermissions (Graph User.Read scope only)' {
        Invoke-Graph -Method POST -AccessToken $at -Uri $inherit -ExtraHeaders $script:OData -Body @{
            resourceAppId     = $script:GraphAppId
            inheritableScopes = @{ '@odata.type' = 'microsoft.graph.enumeratedScopes'; scopes = @('User.Read') }
        }
    }

    # D. Blueprint principal in this tenant. Consent creates a separate one in the other tenant.
    $filter = "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$AppId'&`$select=id"
    $sp = $null
    try { $sp = (Invoke-Graph -AccessToken $at -Uri $filter).value | Select-Object -First 1 } catch { Write-Verbose "$_" }
    if ($sp) { Write-Host 'OK   blueprint principal already present' -ForegroundColor DarkGray; $ok += $true }
    else {
        $ok += Invoke-ConfigStep 'blueprint principal' {
            $new = Invoke-Graph -Method POST -AccessToken $at -ExtraHeaders $script:OData -Body @{ appId = $AppId } `
                -Uri 'https://graph.microsoft.com/v1.0/serviceprincipals/microsoft.graph.agentIdentityBlueprintPrincipal'
            Set-StateValue -Key 'attackerBlueprintPrincipalId' -Value $new.id
        }
    }

    # E. Ordinary client app. Its redirect URI receives the auth code; public client, so PKCE and no secret.
    $clientBody = @{
        displayName            = "$Name-client"
        signInAudience         = 'AzureADMultipleOrgs'
        publicClient           = @{ redirectUris = @($clientRedirect) }
        requiredResourceAccess = @(@{ resourceAppId = $AppId; resourceAccess = @(@{ id = $scopeId; type = 'Scope' }) })
    }
    $state = Get-State
    if ($state.clientObjectId) {
        $ok += Invoke-ConfigStep 'client app (updated)' { Invoke-Graph -Method PATCH -AccessToken $at -Uri "https://graph.microsoft.com/v1.0/applications/$($state.clientObjectId)" -Body $clientBody }
    } else {
        $ok += Invoke-ConfigStep 'client app' {
            $client = Invoke-Graph -Method POST -AccessToken $at -Uri 'https://graph.microsoft.com/v1.0/applications' -Body $clientBody
            Set-StateValue -Key 'clientObjectId' -Value $client.id | Out-Null
            Set-StateValue -Key 'clientAppId' -Value $client.appId | Out-Null
        }
    }

    # F. Blueprint secret, only if none is stored
    if ($state.blueprintSecret) { Write-Host 'OK   secret already in state' -ForegroundColor DarkGray; $ok += $true }
    else {
        $ok += Invoke-ConfigStep "client secret (expires in $SecretDays days)" {
            $secret = Invoke-Graph -Method POST -AccessToken $at -Uri "$app/addPassword" -Body @{
                passwordCredential = @{ displayName = 'delegated-poc-secret'; endDateTime = (Get-Date).ToUniversalTime().AddDays($SecretDays).ToString('yyyy-MM-ddTHH:mm:ssZ') }
            }
            Set-StateValue -Key 'blueprintSecret' -Value $secret.secretText
        }
    }

    Set-StateValue -Key 'blueprintRedirectUri' -Value $blueprintRedirect | Out-Null
    Set-StateValue -Key 'clientRedirectUri' -Value $clientRedirect | Out-Null
    return ($ok -notcontains $false)
}
