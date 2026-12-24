function New-PEDriftReportHtml
{
    <#
    .SYNOPSIS
    Writes the drift report as one self-contained HTML file (inline CSS and JavaScript, no network, works from file://).

    .DESCRIPTION
    -Data is the object of Get-PEDriftReportData. It is embedded as JSON in <script type="application/json" id="report-data"> with
    every <, > and & written as a \u escape (and U+2028 / U+2029 too), so no tenant value can close the script block, start a
    comment or inject markup. The resources that match (Data.Identical) are not in that block: they are written as gzip + base64 into
    <script type="application/octet-stream" id="report-identical"> and the page opens them on demand. The page scripts (Data\DriftReport.js and DriftReport.ui.js) and the template are read from the module's Data folder.
    The file is UTF-8 without a BOM, LF line endings, and an existing file is never overwritten. Returns the path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param
    (
        [Parameter(Mandatory)]
        [object]$Data,

        [Parameter(Mandatory)]
        [string]$Path,

        [string]$Title = 'Drift report: PreProd to Dev'
    )

    foreach ($required in 'Meta', 'Totals', 'Items')
    {
        if (-not $Data.PSObject.Properties[$required]) { throw "The report data has no $required (expected the object from Get-PEDriftReportData)." }
    }
    if (Test-Path -LiteralPath $Path) { throw "Drift report ${Path}: already exists; it is not overwritten." }

    $dataFolder = Join-Path $PSScriptRoot '..\Data'
    $template = [System.IO.File]::ReadAllText((Join-Path $dataFolder 'DriftReport.template.html'))
    # The selection logic first, then the screens that use it.
    $script = ('DriftReport.js', 'DriftReport.edit.js', 'DriftReport.ui.js' | ForEach-Object { [System.IO.File]::ReadAllText((Join-Path $dataFolder $_)) }) -join "`n"
    if ($script -match '(?i)</script') { throw 'The report scripts must not contain a closing script tag.' }

    # The identical resources are the bulk of a large report: they go into a second block, gzip-compressed and base64-encoded, that the page
    # opens only when the reader asks for them (the report stays one file). Base64 cannot close the script block or start markup.
    $pack = {
        param ($value, [int]$depth)
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $value -Depth $depth -Compress))
        $memory = [System.IO.MemoryStream]::new()
        $gzip = [System.IO.Compression.GZipStream]::new($memory, [System.IO.Compression.CompressionLevel]::Optimal, $true)
        try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
        [System.Convert]::ToBase64String($memory.ToArray())
    }
    $identicalBlock = ''
    $identical = @()
    if ($Data.PSObject.Properties['Identical']) { $identical = @($Data.Identical) }
    if ($identical.Count -gt 0) { $identicalBlock = & $pack $identical 8 }
    # What the Edit Blueprint screen offers (@{ Meta; Candidates }), packed the same way. Absent: there is no such screen.
    $blueprintBlock = ''
    if ($Data.PSObject.Properties['BlueprintEdit'] -and $Data.BlueprintEdit) { $blueprintBlock = & $pack $Data.BlueprintEdit 24 }
    $pageData = $Data | Select-Object -ExcludeProperty Identical, BlueprintEdit
    $json = ConvertTo-Json -InputObject $pageData -Depth 12 -Compress
    $slashU = [string][char]92 + 'u'
    $json = $json.Replace('<', $slashU + '003c').Replace('>', $slashU + '003e').Replace('&', $slashU + '0026').Replace([string][char]0x2028, $slashU + '2028').Replace([string][char]0x2029, $slashU + '2029')
    $encodedTitle = [System.Net.WebUtility]::HtmlEncode($Title)

    # One pass over the template, so text inside the inserted pieces is never scanned for placeholders.
    $values = @{ TITLE = $encodedTitle; DATA = $json; IDENTICAL = $identicalBlock; BLUEPRINT = $blueprintBlock; SCRIPT = $script.TrimEnd() }
    $html = [regex]::Replace($template, '__PE_(TITLE|DATA|IDENTICAL|BLUEPRINT|SCRIPT)__', { param ($m) $values[$m.Groups[1].Value] })
    $html = $html -replace "`r`n", "`n"

    $folder = Split-Path -Path $Path -Parent
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $html, [System.Text.UTF8Encoding]::new($false))
    (Resolve-Path -LiteralPath $Path).ProviderPath
}
