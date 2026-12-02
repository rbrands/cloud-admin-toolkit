<#
.SYNOPSIS
    Assigns an Azure RBAC role on a subscription to a service principal.

.DESCRIPTION
    Assigns a role at subscription scope. Existing assignments at that exact scope
    are not duplicated. The default role is Contributor.

    Configuration is loaded from -ConfigPath or from
    Assign-SubscriptionRoleToServicePrincipal.<Name>.json using -ConfigName.
    Explicit parameters take precedence over configuration values.

.EXAMPLE
    .\Assign-SubscriptionRoleToServicePrincipal.ps1 -ConfigName prod

.EXAMPLE
    .\Assign-SubscriptionRoleToServicePrincipal.ps1 -ObjectId '<sp-object-id>' -Role Reader -WhatIf

.NOTES
    Authenticate explicitly using Connect-AzToolkit.ps1 or Connect-AzAccount.
    The caller needs role assignment read and write permissions at subscription
    scope and directory read permissions when resolving an AppId or DisplayName.
    Subscription-level permissions apply to resources throughout the subscription.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath,
    [string]$ConfigName,
    [string]$ConfigDir,
    [string]$SubscriptionId,
    [string]$Role = 'Contributor',
    [string]$DisplayName,
    [string]$AppId,
    [string]$ObjectId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot '..\..\shared\AzToolkit.Config.psm1') -Force

$resolvedConfigPath = Resolve-ToolkitConfigPath `
    -ExplicitPath $ConfigPath `
    -Name $ConfigName `
    -ConfigDir $(if ($ConfigDir) { $ConfigDir } else { $PSScriptRoot }) `
    -Prefix 'Assign-SubscriptionRoleToServicePrincipal'
$config = Read-ToolkitJsonConfig -Path $resolvedConfigPath

if ($null -ne $config) {
    $ctxCfg = $config.PSObject.Properties['context']?.Value
    $principalCfg = $config.PSObject.Properties['principal']?.Value
    if (-not $SubscriptionId -and $null -ne $ctxCfg) {
        $SubscriptionId = $ctxCfg.PSObject.Properties['subscriptionId']?.Value
    }
    if (-not ($DisplayName -or $AppId -or $ObjectId) -and $null -ne $principalCfg) {
        $DisplayName = $principalCfg.PSObject.Properties['displayName']?.Value
        $AppId = $principalCfg.PSObject.Properties['appId']?.Value
        $ObjectId = $principalCfg.PSObject.Properties['objectId']?.Value
    }
    if (-not $PSBoundParameters.ContainsKey('Role') -and $config.PSObject.Properties['role']) {
        $Role = [string]$config.role
    }
}

if (-not ($DisplayName -or $AppId -or $ObjectId)) {
    throw 'Either DisplayName, AppId, or ObjectId is required.'
}
if ([string]::IsNullOrWhiteSpace($Role)) {
    throw 'Role must not be empty.'
}

$azCtx = Get-AzContext -ErrorAction Stop
if (-not $azCtx) {
    throw 'No Azure context found. Run Connect-AzToolkit.ps1 or Connect-AzAccount first.'
}

if ($SubscriptionId) {
    Write-Host "Setting subscription context: $SubscriptionId" -ForegroundColor Yellow
    $azCtx = & {
        $WhatIfPreference = $false
        Set-ToolkitAzContext -SubscriptionId $SubscriptionId
    }
}
elseif ($azCtx.Subscription -and $azCtx.Subscription.Id) {
    $SubscriptionId = $azCtx.Subscription.Id
    Write-Host "Using current subscription context: $SubscriptionId" -ForegroundColor Yellow
}
else {
    throw 'No subscription configured or selected in the current Azure context.'
}

$scope = "/subscriptions/$SubscriptionId"
Write-Host '=== Assign-SubscriptionRoleToServicePrincipal ===' -ForegroundColor Cyan
if ($resolvedConfigPath) {
    Write-Host "Config: $resolvedConfigPath"
}
Write-Host "Scope: $scope"
Write-Host "Role: $Role"

$assigneeObjectId = $ObjectId
$assigneeDisplay = $ObjectId
if (-not $assigneeObjectId -and $AppId) {
    Write-Host "Resolving service principal for AppId '$AppId'..." -ForegroundColor Yellow
    $principals = @(Get-AzADServicePrincipal -ApplicationId $AppId -ErrorAction Stop)
}
elseif (-not $assigneeObjectId) {
    Write-Host "Resolving service principal by display name '$DisplayName'..." -ForegroundColor Yellow
    $principals = @(Get-AzADServicePrincipal -DisplayName $DisplayName -ErrorAction Stop)
}

if (-not $assigneeObjectId) {
    if ($principals.Count -eq 0) {
        throw 'Service principal not found.'
    }
    if ($principals.Count -gt 1) {
        throw 'Multiple service principals found. Use -AppId or -ObjectId to disambiguate.'
    }
    $assigneeObjectId = $principals[0].Id
    if (-not $assigneeObjectId) {
        throw 'The resolved service principal has no object ID.'
    }
    $assigneeDisplay = "$($principals[0].DisplayName) (ObjectId: $assigneeObjectId)"
}
Write-Host "Resolved principal: $assigneeDisplay" -ForegroundColor Green

Write-Host 'Checking existing role assignment...' -ForegroundColor Yellow
$existingAssignment = Get-AzRoleAssignment `
    -ObjectId $assigneeObjectId `
    -Scope $scope `
    -RoleDefinitionName $Role `
    -ErrorAction Stop |
    Where-Object { $_.Scope -eq $scope }

if ($existingAssignment) {
    $state = 'AlreadyAssigned'
    Write-Host 'Role assignment already exists. No change required.' -ForegroundColor Green
}
elseif ($PSCmdlet.ShouldProcess($scope, "Assign '$Role' to '$assigneeDisplay'")) {
    $null = New-AzRoleAssignment `
        -ObjectId $assigneeObjectId `
        -Scope $scope `
        -RoleDefinitionName $Role `
        -ErrorAction Stop
    $state = 'Assigned'
    Write-Host 'Role assignment created successfully.' -ForegroundColor Green
}
else {
    $state = 'NotAssigned'
}

$result = [PSCustomObject]@{
    SubscriptionId = $SubscriptionId
    SubscriptionScope = $scope
    Role = $Role
    Principal = $assigneeDisplay
    PrincipalObjectId = $assigneeObjectId
    AssignmentState = $state
}

Write-Host 'Result:' -ForegroundColor Cyan
$result | Format-List
