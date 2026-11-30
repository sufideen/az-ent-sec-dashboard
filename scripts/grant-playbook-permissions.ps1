<#
.SYNOPSIS
    Grants the Microsoft Graph application permission PB03 (Revoke sessions)
    needs, and prints the Sentinel service principal object ID for the
    sentinelAutomationPrincipalId parameter.

.DESCRIPTION
    Azure RBAC (workspace, Key Vault, NSG) is granted in Bicep. Microsoft Graph
    application permissions are Entra ID app-role assignments, which ARM/Bicep
    does not manage, so this one step is scripted and run by a human with
    Privileged Role Administrator (or Global Administrator) - deliberately:
    granting a workload identity the power to revoke users' sessions should be
    a visible, reviewed action, not a side effect of a pipeline run.

    Idempotent: re-running skips permissions that are already granted.

.PARAMETER PlaybookPrincipalId
    Object ID of the PB03 managed identity. From the deployment output
    playbookPrincipalIds.revoke, or:
      az logic workflow show -g <rg> -n <pb03 name> --query identity.principalId -o tsv

.EXAMPLE
    ./scripts/grant-playbook-permissions.ps1 -PlaybookPrincipalId 00000000-0000-0000-0000-000000000000
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F-]{36}$')]
    [string]$PlaybookPrincipalId,

    # Least privilege: only what PB03 calls.
    [string[]]$GraphPermissions = @('User.RevokeSessions.All')
)

$ErrorActionPreference = 'Stop'

$graphAppId    = '00000003-0000-0000-c000-000000000000' # Microsoft Graph
$sentinelAppId = '98785600-1bb7-4fb9-b9fa-19afe2c8a360' # Azure Security Insights (Microsoft Sentinel)

if (-not (Get-Module -ListAvailable Microsoft.Graph.Applications)) {
    Install-Module Microsoft.Graph.Applications -Scope CurrentUser -Force
}
Connect-MgGraph -Scopes 'AppRoleAssignment.ReadWrite.All', 'Application.Read.All' -NoWelcome

$graphSp = Get-MgServicePrincipal -Filter "appId eq '$graphAppId'"
$existing = Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $PlaybookPrincipalId -All

foreach ($permission in $GraphPermissions) {
    $role = $graphSp.AppRoles | Where-Object { $_.Value -eq $permission -and $_.AllowedMemberTypes -contains 'Application' }
    if (-not $role) { throw "Graph application permission '$permission' not found." }

    if ($existing | Where-Object { $_.AppRoleId -eq $role.Id -and $_.ResourceId -eq $graphSp.Id }) {
        Write-Host "[skip]    $permission already granted" -ForegroundColor Yellow
        continue
    }
    if ($PSCmdlet.ShouldProcess($PlaybookPrincipalId, "Grant Graph $permission")) {
        New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $PlaybookPrincipalId `
            -PrincipalId $PlaybookPrincipalId -ResourceId $graphSp.Id -AppRoleId $role.Id | Out-Null
        Write-Host "[granted] $permission" -ForegroundColor Green
    }
}

$sentinelSp = Get-MgServicePrincipal -Filter "appId eq '$sentinelAppId'"
Write-Host ''
Write-Host 'Set this in your .bicepparam to enable the automation rule:' -ForegroundColor Cyan
Write-Host "  param sentinelAutomationPrincipalId = '$($sentinelSp.Id)'"
Write-Host ''
Write-Host 'Note: a new app-role grant can take a few minutes to reach the token the playbook receives.'
