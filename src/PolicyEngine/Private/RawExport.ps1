function New-PERawExport
{
    <#
    .SYNOPSIS
    Builds the raw export of an export folder (export.ps1 + export.log) for export.json: DSC's own parse of export.ps1,
    with nothing applied on top.

    .DESCRIPTION
    Records come straight from DSCParser (ConvertTo-DSCObject), as { ResourceType; Properties }. No key is derived, no
    ignore list is applied, no reference is converted, and records of components that failed are kept; the reader uses
    Meta.ExportedTypes and NotChecked to decide what to trust. ResourceName and ResourceInstanceName are DSC's block
    labels, not properties, and are left out of Properties (as Read-PEExport does).

    Meta: TenantId, ExportedAt (the export file's write time, UTC), ModuleVersion (only when given) and ExportedTypes
    (every component export.log reports as Ok, including ones with zero instances; left out when there is no log).
    NotChecked: one { ResourceType; Reason } per component the log reports as Failed or Incomplete.

    export.log is required unless -AllowMissingLog is passed: without it a failed component cannot be told from an
    empty one.
    #>
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$TenantId,

        [string]$ModuleVersion,

        [switch]$AllowMissingLog
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Container))
    {
        throw "Export folder not found: $Path"
    }
    $exportFile = Find-PEExportFile -Path $Path
    $logPath = Join-Path $Path 'export.log'
    $hasLog = Test-Path -LiteralPath $logPath -PathType Leaf
    if (-not $hasLog -and -not $AllowMissingLog)
    {
        throw "No export.log in ${Path}: failed components cannot be told from empty ones. Re-export with tools\Export-M365DscTenant.ps1, or pass -AllowMissingLog."
    }

    $entries = if ($hasLog) { @(Read-PEExportLog -Path $logPath) } else { @() }
    $notChecked = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries)
    {
        if ($entry.Status -in 'Failed', 'Incomplete' -and $seen.Add([string]$entry.ResourceType))
        {
            $notChecked.Add([pscustomobject]@{ ResourceType = [string]$entry.ResourceType; Reason = $entry.Reason })
        }
    }

    Import-Module DSCParser -RequiredVersion 3.1.0.7 -ErrorAction Stop
    $records = @(foreach ($object in @(ConvertTo-DSCObject -Path $exportFile -ErrorAction Stop))
        {
            $properties = [ordered]@{}
            # get_Keys(): a property literally named 'Keys' would shadow the .Keys member on the parsed hashtable.
            foreach ($name in $object.get_Keys())
            {
                if ($name -notin 'ResourceName', 'ResourceInstanceName') { $properties[$name] = $object[$name] }
            }
            [pscustomobject]@{ ResourceType = [string]$object.ResourceName; Properties = $properties }
        })

    $meta = [ordered]@{
        TenantId   = $TenantId
        ExportedAt = (Get-Item -LiteralPath $exportFile).LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    if ($ModuleVersion) { $meta.ModuleVersion = $ModuleVersion }
    if ($hasLog)
    {
        $meta.ExportedTypes = @($entries | Where-Object Status -eq 'Ok' | ForEach-Object { [string]$_.ResourceType } | Sort-Object -Unique -CaseSensitive)
    }

    [pscustomobject]@{
        Meta       = $meta
        NotChecked = @($notChecked)
        Records    = $records
    }
}
