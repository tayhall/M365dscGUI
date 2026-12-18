function Split-PEDscConfigText
{
    # Splits the text ConvertTo-PEDscConfig returns into Head (up to and including the "{" after Node localhost),
    # one text per resource block, and Tail (the closing braces). Returns $null when the text does not have that shape.
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$Text
    )

    $lines = @(($Text.TrimStart([char]0xFEFF)) -split "`r?`n")
    $node = -1
    for ($i = 0; $i -lt $lines.Count; $i++)
    {
        if ($lines[$i] -match '^\s{4}Node localhost\s*$') { $node = $i; break }
    }
    if ($node -lt 0 -or $node + 1 -ge $lines.Count -or $lines[$node + 1] -notmatch '^\s{4}\{\s*$') { return $null }
    $closing = -1
    for ($i = $lines.Count - 1; $i -gt $node; $i--)
    {
        if ($lines[$i] -match '^\s{4}\}\s*$') { $closing = $i; break }
    }
    if ($closing -lt 0) { return $null }

    $blocks = [System.Collections.Generic.List[string]]::new()
    $current = $null
    for ($i = $node + 2; $i -lt $closing; $i++)
    {
        if ($null -eq $current)
        {
            if ($lines[$i] -match '^\s{8}\S') { $current = [System.Collections.Generic.List[string]]::new(); $current.Add($lines[$i]) }
            continue
        }
        $current.Add($lines[$i])
        if ($lines[$i] -match '^\s{8}\}\s*$') { $blocks.Add($current -join "`n"); $current = $null }
    }
    if ($null -ne $current) { return $null }

    [pscustomobject]@{
        Head   = ($lines[0..($node + 1)] -join "`n")
        Blocks = $blocks.ToArray()
        Tail   = ($lines[$closing..($lines.Count - 1)] -join "`n").TrimEnd()
    }
}

