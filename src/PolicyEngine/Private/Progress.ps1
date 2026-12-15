function Write-PEProgress
{
    # A timestamped line in the log of a long run (a pipeline shows nothing else for as long as a step takes). Silent unless the caller
    # sets PE_PROGRESS=1, so the GUI and the tests are unaffected.
    param ([Parameter(Mandatory)][string]$Message)
    if ($env:PE_PROGRESS -eq '1')
    {
        Write-Host ('[{0:HH:mm:ss}] {1}' -f [datetime]::Now, $Message)
    }
}
