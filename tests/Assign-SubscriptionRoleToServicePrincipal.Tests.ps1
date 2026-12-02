$scriptPath = Join-Path $PSScriptRoot '..\azure\iam\Assign-SubscriptionRoleToServicePrincipal.ps1'

function global:Get-AzContext {
    [CmdletBinding()]
    param()
    [PSCustomObject]@{ Subscription = [PSCustomObject]@{ Id = $global:subscriptionTest.ContextId } }
}

function global:Set-AzContext {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$SubscriptionId)
    if ($PSCmdlet.ShouldProcess($SubscriptionId, 'Set context')) {
        $global:subscriptionTest.ContextId = $SubscriptionId
    }
}

function global:Get-AzADServicePrincipal {
    [CmdletBinding()]
    param([string]$ApplicationId, [string]$DisplayName)
    $global:subscriptionTest.Lookup = if ($ApplicationId) { $ApplicationId } else { $DisplayName }
    return $global:subscriptionTest.Principals
}

function global:Get-AzRoleAssignment {
    [CmdletBinding()]
    param([string]$ObjectId, [string]$Scope, [string]$RoleDefinitionName)
    if ($global:subscriptionTest.FailRead) { throw 'Read failed' }
    $global:subscriptionTest.Checked = @($ObjectId, $Scope, $RoleDefinitionName)
    return $global:subscriptionTest.Existing
}

function global:New-AzRoleAssignment {
    [CmdletBinding()]
    param([string]$ObjectId, [string]$Scope, [string]$RoleDefinitionName)
    $global:subscriptionTest.Created = @($ObjectId, $Scope, $RoleDefinitionName)
}

Describe 'Assign-SubscriptionRoleToServicePrincipal' {
    BeforeEach {
        $global:subscriptionTest = @{
            ContextId = 'current-sub'
            Lookup = $null
            Principals = @()
            Existing = @()
            Created = $null
            Checked = $null
            FailRead = $false
        }
    }

    It 'creates the requested assignment at subscription scope' {
        & $scriptPath -SubscriptionId 'target-sub' -ObjectId 'sp-id' -Role Reader | Out-Null
        $global:subscriptionTest.Created | Should Be @('sp-id', '/subscriptions/target-sub', 'Reader')
    }

    It 'ignores inherited assignments and skips exact-scope assignments' {
        $global:subscriptionTest.Existing = @([PSCustomObject]@{ Scope = '/providers/Microsoft.Management/managementGroups/parent' })
        & $scriptPath -ObjectId 'sp-id' | Out-Null
        $global:subscriptionTest.Created[1] | Should Be '/subscriptions/current-sub'
        $global:subscriptionTest.Created = $null
        $global:subscriptionTest.Existing = @([PSCustomObject]@{ Scope = '/subscriptions/current-sub' })
        & $scriptPath -ObjectId 'sp-id' | Out-Null
        $global:subscriptionTest.Created | Should BeNullOrEmpty
    }

    It 'does not create an assignment with WhatIf even when changing context' {
        & $scriptPath -SubscriptionId 'target-sub' -ObjectId 'sp-id' -WhatIf | Out-Null
        $global:subscriptionTest.ContextId | Should Be 'target-sub'
        $global:subscriptionTest.Checked[1] | Should Be '/subscriptions/target-sub'
        $global:subscriptionTest.Created | Should BeNullOrEmpty
    }

    It 'uses an explicit principal instead of configured identifiers' {
        $path = Join-Path $TestDrive 'config.json'
        '{"principal":{"objectId":"configured-id"},"role":"Contributor"}' | Set-Content -LiteralPath $path
        $global:subscriptionTest.Principals = @([PSCustomObject]@{ Id = 'resolved-id'; DisplayName = 'Example' })
        & $scriptPath -ConfigPath $path -AppId 'app-id' -Role Reader | Out-Null
        $global:subscriptionTest.Lookup | Should Be 'app-id'
        $global:subscriptionTest.Created | Should Be @('resolved-id', '/subscriptions/current-sub', 'Reader')
    }

    It 'does not create an assignment if reading assignments fails' {
        $global:subscriptionTest.FailRead = $true
        $errorMessage = try { & $scriptPath -ObjectId 'sp-id'; '' } catch { $_.Exception.Message }
        $errorMessage | Should Be 'Read failed'
        $global:subscriptionTest.Created | Should BeNullOrEmpty
    }

    It 'rejects ambiguous display names' {
        $global:subscriptionTest.Principals = @(
            [PSCustomObject]@{ Id = 'first'; DisplayName = 'Example' },
            [PSCustomObject]@{ Id = 'second'; DisplayName = 'Example' }
        )
        $errorMessage = try { & $scriptPath -DisplayName 'Example'; '' } catch { $_.Exception.Message }
        $errorMessage | Should Match 'Multiple service principals'
        $global:subscriptionTest.Created | Should BeNullOrEmpty
    }
}
