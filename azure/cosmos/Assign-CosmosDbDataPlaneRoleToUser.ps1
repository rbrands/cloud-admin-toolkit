<#
.SYNOPSIS
    Assigns a Cosmos DB SQL data-plane role to a user account.

.DESCRIPTION
    Creates a Cosmos DB SQL role assignment for a Microsoft Entra user
    on a Cosmos DB account and scope.

    The script is idempotent: if the same principal/role/scope assignment
    already exists, no duplicate assignment is created.

    Authentication must be explicit. Run Connect-AzToolkit.ps1 or
    Connect-AzAccount before executing this script.

.EXAMPLE
    .\azure\cosmos\Assign-CosmosDbDataPlaneRoleToUser.ps1 `
        -SubscriptionId '<subscription-guid>' `
        -AccountName 'cosmos-prod-001' `
        -ResourceGroupName 'rg-data' `
        -Upn 'user@contoso.com'

.EXAMPLE
    .\azure\cosmos\Assign-CosmosDbDataPlaneRoleToUser.ps1 `
        -AccountName 'cosmos-prod-001' `
        -ResourceGroupName 'rg-data' `
        -ObjectId '<principal-object-id>' `
        -RoleName 'Cosmos DB Built-in Data Reader' `
        -Scope '/dbs/mydb/colls/mycontainer'

.NOTES
    Required PowerShell module: Az.CosmosDB
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $true)]
    [string]$AccountName,

    [Parameter(Mandatory = $true)]
    [string]$ResourceGroupName,

    # Data-plane scope. Use '/' for account-wide access.
    [Parameter(Mandatory = $false)]
    [string]$Scope = '/',

    # Preferred role name. Ignored when RoleDefinitionId is supplied.
    [Parameter(Mandatory = $false)]
    [string]$RoleName = 'Cosmos DB Built-in Data Contributor',

    # Role definition id (guid or full resource id). Takes precedence over RoleName.
    [Parameter(Mandatory = $false)]
    [string]$RoleDefinitionId,

    # User principal name (e.g. user@contoso.com). Either Upn or ObjectId is required.
    [Parameter(Mandatory = $false)]
    [string]$Upn,

    # Object ID of the principal. Takes precedence over Upn.
    [Parameter(Mandatory = $false)]
    [string]$ObjectId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-NormalizedId {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Id
    )

    return $Id.Trim().ToLowerInvariant().TrimEnd('/')
}

if (-not (Get-Module -ListAvailable -Name Az.CosmosDB)) {
    Write-Host 'Missing module Az.CosmosDB. Install it first: Install-Module Az.CosmosDB -Scope CurrentUser' -ForegroundColor Red
    exit 1
}

if (-not $Upn -and -not $ObjectId) {
    Write-Host 'Either Upn or ObjectId is required.' -ForegroundColor Red
    exit 1
}

if (-not $Scope.StartsWith('/')) {
    Write-Host "Scope must start with '/'. Example: '/', '/dbs/mydb', '/dbs/mydb/colls/mycontainer'." -ForegroundColor Red
    exit 1
}

Write-Host '=== Assign-CosmosDbDataPlaneRoleToUser ===' -ForegroundColor Cyan
Write-Host "Account        : $AccountName" -ForegroundColor Gray
Write-Host "Resource Group : $ResourceGroupName" -ForegroundColor Gray
if ($SubscriptionId) {
    Write-Host "Subscription   : $SubscriptionId" -ForegroundColor Gray
}
Write-Host "Scope          : $Scope" -ForegroundColor Gray
Write-Host "Role           : $(if ($RoleDefinitionId) { $RoleDefinitionId } else { $RoleName })" -ForegroundColor Gray
Write-Host "Principal      : $(if ($ObjectId) { $ObjectId } else { $Upn })" -ForegroundColor Gray
Write-Host ''

try {
    $context = Get-AzContext -ErrorAction Stop
    if (-not $context) {
        throw 'No context'
    }
}
catch {
    Write-Host 'No active Az PowerShell context. Run Connect-AzToolkit.ps1 or Connect-AzAccount first.' -ForegroundColor Red
    exit 1
}

if ($SubscriptionId -and $context.Subscription.Id -ne $SubscriptionId) {
    Write-Host "Switching Az subscription context to: $SubscriptionId" -ForegroundColor Cyan
    Set-AzContext -SubscriptionId $SubscriptionId -ErrorAction Stop | Out-Null
}

$assigneeObjectId = $ObjectId
$assigneeDisplay = $ObjectId

if (-not $assigneeObjectId) {
    Write-Host "Resolving user '$Upn'..." -ForegroundColor Yellow
    try {
        $user = Get-AzADUser -UserPrincipalName $Upn -ErrorAction Stop
    }
    catch {
        Write-Host "Failed to resolve user by UPN: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }

    if (-not $user) {
        Write-Host "User not found: $Upn" -ForegroundColor Red
        exit 1
    }

    $assigneeObjectId = $user.Id
    $assigneeDisplay = "$($user.DisplayName) [$($user.UserPrincipalName)]"
}

Write-Host "Resolved principal: $assigneeDisplay" -ForegroundColor Green

Write-Host 'Loading Cosmos DB SQL role definitions...' -ForegroundColor Yellow
try {
    $roleDefinitions = @(Get-AzCosmosDBSqlRoleDefinition `
        -AccountName $AccountName `
        -ResourceGroupName $ResourceGroupName `
        -ErrorAction Stop)
}
catch {
    Write-Host "Failed to load role definitions: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$resolvedRoleDefinitionId = $null
$resolvedRoleName = $null

if ($RoleDefinitionId) {
    $targetRoleId = Get-NormalizedId -Id $RoleDefinitionId
    $matchingRole = $roleDefinitions | Where-Object { (Get-NormalizedId -Id $_.Id) -eq $targetRoleId } | Select-Object -First 1

    if (-not $matchingRole) {
        $matchingRole = $roleDefinitions | Where-Object {
            $roleGuid = ($_.Id -split '/')[-1]
            $roleGuid -and $roleGuid.ToLowerInvariant() -eq $targetRoleId
        } | Select-Object -First 1
    }

    if (-not $matchingRole) {
        Write-Host "RoleDefinitionId not found on account: $RoleDefinitionId" -ForegroundColor Red
        exit 1
    }

    $resolvedRoleDefinitionId = $matchingRole.Id
    $resolvedRoleName = $matchingRole.RoleName
}
else {
    $matchingRole = $roleDefinitions | Where-Object { $_.RoleName -eq $RoleName } | Select-Object -First 1
    if (-not $matchingRole) {
        Write-Host "RoleName not found on account: $RoleName" -ForegroundColor Red
        Write-Host 'Available role names:' -ForegroundColor Yellow
        $roleDefinitions | Sort-Object RoleName | ForEach-Object { Write-Host "  - $($_.RoleName)" -ForegroundColor Yellow }
        exit 1
    }

    $resolvedRoleDefinitionId = $matchingRole.Id
    $resolvedRoleName = $matchingRole.RoleName
}

Write-Host "Resolved role: $resolvedRoleName" -ForegroundColor Green

Write-Host 'Loading existing Cosmos DB SQL role assignments...' -ForegroundColor Yellow
try {
    $existingAssignments = @(Get-AzCosmosDBSqlRoleAssignment `
        -AccountName $AccountName `
        -ResourceGroupName $ResourceGroupName `
        -ErrorAction Stop)
}
catch {
    Write-Host "Failed to load role assignments: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$existingAssignment = $existingAssignments | Where-Object {
    $_.PrincipalId -eq $assigneeObjectId -and
    (Get-NormalizedId -Id $_.RoleDefinitionId) -eq (Get-NormalizedId -Id $resolvedRoleDefinitionId) -and
    $_.Scope -eq $Scope
} | Select-Object -First 1

if ($existingAssignment) {
    Write-Host 'Matching role assignment already exists. No change required.' -ForegroundColor Green
    $assignmentState = 'AlreadyAssigned'
    $assignmentId = $existingAssignment.Id
}
else {
    $assignmentId = [Guid]::NewGuid().Guid

    if ($PSCmdlet.ShouldProcess($AccountName, "Assign '$resolvedRoleName' on '$Scope' to '$assigneeDisplay'")) {
        try {
            $created = New-AzCosmosDBSqlRoleAssignment `
                -ResourceGroupName $ResourceGroupName `
                -AccountName $AccountName `
                -RoleDefinitionId $resolvedRoleDefinitionId `
                -Scope $Scope `
                -PrincipalId $assigneeObjectId `
                -Id $assignmentId `
                -ErrorAction Stop

            $assignmentId = $created.Id
            Write-Host 'Role assignment created successfully.' -ForegroundColor Green
        }
        catch {
            Write-Host "Failed to create role assignment: $($_.Exception.Message)" -ForegroundColor Red
            exit 1
        }
    }

    $assignmentState = 'Assigned'
}

$result = [PSCustomObject]@{
    AccountName       = $AccountName
    ResourceGroupName = $ResourceGroupName
    Scope             = $Scope
    RoleName          = $resolvedRoleName
    RoleDefinitionId  = $resolvedRoleDefinitionId
    Principal         = $assigneeDisplay
    PrincipalObjectId = $assigneeObjectId
    State             = $assignmentState
    AssignmentId      = $assignmentId
}

Write-Host ''
Write-Host 'Assignment result:' -ForegroundColor Green
$result
