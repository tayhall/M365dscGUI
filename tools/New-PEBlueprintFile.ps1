<#
.SYNOPSIS
    Writes Blueprint.json from a tenant's export: the items that match -Include, with what they need and tenant values as tokens.
.DESCRIPTION
    Offline: it reads an export folder and the tenant's config, and signs in to nothing. The file is changed by pull request.
.EXAMPLE
    pwsh -NoProfile -File tools\New-PEBlueprintFile.ps1 -ExportPath .\DevExport -Tenant Dev -Include 'AADConditionalAccessPolicy|*','AADGroup|Global*' -OutputPath blueprint\Blueprint.json
#>
param
(
    [Parameter(Mandatory)] [string]$ExportPath,
    [Parameter(Mandatory)] [ValidateSet('Dev', 'PreProd', 'Prod')] [string]$Tenant,
    # '<ResourceType>|<key>' wildcards.
    [Parameter(Mandatory)] [string[]]$Include,
    [Parameter(Mandatory)] [string]$OutputPath,
    [string[]]$MustBeEmpty = @(),
    [string]$ConfigPath = (Join-Path $PSScriptRoot '..\pipelines\config')
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\src\PolicyEngine\PolicyEngine.psd1') -Force -WarningAction SilentlyContinue

# -File passes a list as one string: split it.
$Include = @($Include | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$config = & (Join-Path $PSScriptRoot '..\pipelines\scripts\Get-PipelineConfig.ps1') -Environment $Tenant -Require TenantDomain -ConfigPath $ConfigPath
$map = Get-PETokenMap -Config $config
$state = New-PEStateFromExport -Path (Resolve-Path -LiteralPath $ExportPath).ProviderPath -TenantId $config.TenantDomain -WarningAction SilentlyContinue
$chosen = @(Select-PEBlueprintRecord -Record $state.Records -Include $Include)
$records = @($chosen | ForEach-Object { ConvertTo-PEToken -Record $_ -Map $map })
$savedBy = if ($env:BUILD_REQUESTEDFOR) { $env:BUILD_REQUESTEDFOR } else { [Environment]::UserName }
Save-PEBlueprintFile -Path $OutputPath -Record $records -MustBeEmpty $MustBeEmpty -SourceTenant $Tenant -SavedBy $savedBy
"Blueprint written: $($records.Count) item(s) from $Tenant to $OutputPath"
$records | Group-Object ResourceType | Sort-Object Name | ForEach-Object { "  $($_.Count) $($_.Name)" }
