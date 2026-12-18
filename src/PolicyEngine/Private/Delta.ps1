# Helpers for Export-PEDelta.

# Types for which a delta export may use a DSC Filter, and the OData property that holds the PolicyEngine key. Only
# types whose key is exactly that property (KeyMap Default, DisplayName first, no override) and whose DSC Export()
# passes the filter to a Graph $filter are listed. Every other type is exported whole and filtered afterwards.
# AADGroup: Export() runs Get-MgBetaGroup -Filter $this.Filter (Classes\Part01.psm1, class AADGroup).
$script:PEDeltaFilterProperty = @{
    AADGroup = 'DisplayName'
}

function Find-PEExportFile
{
    # export.ps1 in the folder, or the only *.ps1 there.
    [CmdletBinding()]
    [OutputType([string])]
    param
    (
        [Parameter(Mandatory)]
        [string]$Path
    )

    $exportFile = Join-Path $Path 'export.ps1'
    if (-not (Test-Path -LiteralPath $exportFile -PathType Leaf))
    {
        $candidates = @(Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File -ErrorAction SilentlyContinue)
        if ($candidates.Count -ne 1)
        {
            throw "No export file (export.ps1) found in $Path."
        }
        $exportFile = $candidates[0].FullName
    }
    return $exportFile
}

