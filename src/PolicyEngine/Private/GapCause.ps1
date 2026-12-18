# Gaps: what the comparison could not look at, and why (docs\design-noise-and-coverage.md). A gap is not drift.

function Get-PEGapCause
{
    # One cause for a type the comparison did not compare, from the finding's Kind and Hint and from how many records the type has
    # in the two exports. Returns [pscustomobject]@{ Id; Label }.
    #   ByDesign      Excluded: left out on purpose (Data\ExcludedTypes.psd1)
    #   NotLicensed   a licence or feature message
    #   AccessDenied  Forbidden, accessDenied, Unauthorized
    #   Empty         the export log says nothing (DSC prints nothing for zero objects) and neither export holds a record of the type
    #   NotRead       the export log is unclear but the type has records, so data may not have been read
    #   DscError      anything else: DSC or the module failed
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$Kind,

        [AllowNull()]
        [AllowEmptyString()]
        [string]$Hint,

        [int]$RecordCount = 0
    )

    $label = @{
        ByDesign = 'By design'; NotLicensed = 'Not licensed'; AccessDenied = 'Access denied'; Empty = 'Empty (unconfirmed)'
        NotRead = 'Not read'; DscError = 'DSC or module error'
    }
    $id = if ($Kind -eq 'Excluded') { 'ByDesign' }
    elseif ($Hint -match 'licen[sc]e|is not enabled for the tenant|Entra ID Governance') { 'NotLicensed' }
    elseif ($Hint -match 'Forbidden|accessDenied|Access is denied|Access denied|Unauthorized|Authorization_RequestDenied') { 'AccessDenied' }
    elseif ($Hint -match 'export log incomplete|no completion mark|not in export log|another component') { if ($RecordCount -eq 0) { 'Empty' } else { 'NotRead' } }
    elseif ($Hint -match 'not read by the check') { 'NotRead' }
    else { 'DscError' }
    [pscustomobject]@{ Id = $id; Label = $label[$id] }
}
