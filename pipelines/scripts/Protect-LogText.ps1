<#
.SYNOPSIS
    Makes text from a tenant or a tool safe to write to a pipeline log: Azure DevOps runs a log line that contains ##vso[...] as a logging
    command (it can set variables, mark the run succeeded, or add a warning), so text that is not ours must not carry it.
.DESCRIPTION
    Breaks the markers ##vso[ and ##[ (any case, with a backslash in the middle, so the text stays readable), removes control characters other
    than tab and new line, and cuts the text to -MaxLength. -SingleLine also turns line breaks into ' | ', for text inside a one-line message
    such as a warning. Use it on anything that comes from a tenant (a resource id, an error message) or from a tool's output, not on text this
    script built itself. The raw text can still be kept in a file; only what goes to the log is changed.
.EXAMPLE
    & (Join-Path $PSScriptRoot 'Protect-LogText.ps1') -Text $_.Error -SingleLine
#>
param
(
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Text,

    [switch]$SingleLine,

    [ValidateRange(1, 1000000)]
    [int]$MaxLength = 4000
)

if ([string]::IsNullOrEmpty($Text)) { return '' }
# Control characters first: removed afterwards they could join pieces of a marker (#, BEL, #vso[) into a live one. The marker is then broken
# by one pass; its replacement puts a backslash inside it, so the result cannot contain a new marker.
$safe = $Text -replace '[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]', ''
$safe = $safe -replace '(?i)##(vso)?\[', { '#\#' + $_.Groups[1].Value + '[' }
if ($SingleLine) { $safe = ($safe -replace '\s*[\r\n]+\s*', ' | ').Trim() }
if ($safe.Length -gt $MaxLength) { $safe = $safe.Substring(0, $MaxLength) + '... (cut)' }
$safe
