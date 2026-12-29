<#
.SYNOPSIS
    Finds the two export runs of one tenant that a Tenant-Changes run compares: the latest and the one before it, or the ones named.
.DESCRIPTION
    Uses the pipeline's own access token over the Azure DevOps REST API (the same mechanism as New-ExportRetentionLease.ps1) to list the
    completed runs of the tenant's export pipeline. Blank versions mean "the newest successful run that still has its artifact" and "the
    successful run just before the latest". A version is a friendly name (v9, the counter in the run name 'Dev-export-v9') or, for an old
    run whose name has no counter, a numeric run id. With one workload, a Full run tagged as holding it (workload-<prefix>) counts too, and
    Full-v9 names one (then only what both exports hold is compared). "Previous" is looked up, never calculated as the number minus one, because the
    counter also counts failed and cancelled runs.
    Refuses, saying why: a name that does not exist, a run that did not succeed, a run of another pipeline, a run whose artifact retention
    deleted, an "after" that is not newer than the "before", and a tenant with no earlier successful export.
    With -SetVariables it also writes pipeline variables for the next steps: DEFINITION_ID, ARTIFACT_NAME, LATEST_RUN, PREVIOUS_RUN,
    LATEST_NAME, PREVIOUS_NAME. The token is never printed. Run it with SYSTEM_ACCESSTOKEN mapped into the step's environment.
#>
param
(
    [Parameter(Mandatory)]
    [ValidateSet('Dev', 'PreProd', 'Prod')]
    [string]$Tenant,

    # Tenant name to export pipeline (definition) id, for example 'Dev=22;PreProd=21'.
    [Parameter(Mandatory)]
    [ValidatePattern('\A[A-Za-z0-9]+=\d{1,9}(;[A-Za-z0-9]+=\d{1,9})*\z')]
    [string]$TenantMap,

    # Which export series: Full or one workload prefix (AAD, Intune, EXO, Teams, SC). Runs are named <Tenant>-<Workload>-v<counter>.
    [ValidatePattern('\A[A-Za-z0-9]{1,20}\z')]
    [string]$Workload = 'Full',

    # The "after" export: blank or the word latest (the newest), a friendly name such as v9, or a numeric run id. The pipeline fields default to
    # the word latest because Azure DevOps disables the Run button for a text parameter whose default is empty.
    [ValidatePattern('\A((Full-)?v\d{1,6}|\d{1,12}|latest)?\z')]
    [string]$ExportVersion = '',

    # The "before" export, same forms. Blank or the word previous (the field's default): the successful run just before the "after" one.
    [ValidatePattern('\A((Full-)?v\d{1,6}|\d{1,12}|previous|latest)?\z')]
    [string]$PreviousVersion = '',

    # Only the "after" export is wanted (the Compare pipeline looks up one export per tenant): no previous run is looked for or required, and
    # .Previous is $null.
    [switch]$NoPrevious,

    # With -SetVariables and a prefix such as FROM_ the variables are <prefix>DEFINITION_ID, <prefix>ARTIFACT_NAME, <prefix>RUN and <prefix>NAME
    # (the latest run) instead of the six names below. Used with -NoPrevious.
    [ValidatePattern('\A[A-Z][A-Z0-9_]{0,20}\z')]
    [string]$VariablePrefix = '',

    [switch]$SetVariables
)

$ErrorActionPreference = 'Stop'
if ($ExportVersion -ieq 'latest') { $ExportVersion = '' }
if ($PreviousVersion -ieq 'previous' -or $PreviousVersion -ieq 'latest') { $PreviousVersion = '' }

$definitionId = $null
foreach ($pair in $TenantMap -split ';') { $name, $value = $pair -split '=', 2; if ($name -ceq $Tenant) { $definitionId = [int]$value } }
if (-not $definitionId) { throw "The tenant map has no export pipeline id for $Tenant. Create the $Tenant export pipeline in Azure DevOps with the name in the settings (ExportDevPipeline / ExportPreProdPipeline / ExportProdPipeline) and run again." }
$artifactName = "${Tenant}Export"
$what = "$Tenant $Workload"
$seriesPattern = '\A' + [regex]::Escape("$Tenant-$Workload") + '-v\d{1,6}\z'

$collection = ([string]$env:SYSTEM_COLLECTIONURI).TrimEnd('/')
$project = [string]$env:SYSTEM_TEAMPROJECT
if (-not $collection -or -not $project -or -not $env:SYSTEM_ACCESSTOKEN) { throw 'SYSTEM_COLLECTIONURI, SYSTEM_TEAMPROJECT or the access token is not available (map System.AccessToken into the step).' }
$base = "$collection/$([System.Uri]::EscapeDataString($project))/_apis/build/builds"
$headers = @{ Authorization = "Bearer $($env:SYSTEM_ACCESSTOKEN)" }

function Invoke-Ado
{
    # One GET. A refusal of the token gets a message that says what to grant; a 404 returns $null.
    param ([string]$Uri)
    try { Invoke-RestMethod -Method Get -Uri $Uri -Headers $headers -ResponseHeadersVariable responseHeaders }
    catch
    {
        $text = [string]$_.Exception.Message
        if ($text -match '\b404\b') { return $null }
        if ($text -match '\b(401|403)\b') { throw "Azure DevOps refused the pipeline's access token when reading the runs of the $Tenant export pipeline. Give the project's build service identity the View builds permission on that pipeline. ($($text -replace '\s+', ' '))" }
        throw
    }
    $script:LastHeaders = $responseHeaders
}

# All completed runs of the export pipeline, newest first, up to ten pages of a hundred.
$builds = [System.Collections.Generic.List[object]]::new()
$token = ''
for ($page = 0; $page -lt 10; $page++)
{
    $uri = "$base`?definitions=$definitionId&statusFilter=completed&queryOrder=queueTimeDescending&`$top=100&api-version=7.1"
    if ($token) { $uri += "&continuationToken=$token" }
    $script:LastHeaders = $null
    $response = Invoke-Ado $uri
    if ($response) { foreach ($build in @($response.value)) { $builds.Add($build) } }
    $token = ''
    if ($script:LastHeaders -and $script:LastHeaders['x-ms-continuationtoken']) { $token = [string]@($script:LastHeaders['x-ms-continuationtoken'])[0] }
    if (-not $token) { break }
}
$builds = @($builds | Sort-Object { -[int]$_.id })
$fullPattern = '\A' + [regex]::Escape("$Tenant-Full") + '-v\d{1,6}\z'
function Get-WorkloadTag { param ($Build) @($Build.tags | Where-Object { [string]$_ -like 'workload-*' }) }
# The chosen workloads series (<Tenant>-<Workload>-v<counter>) and, for one workload, the Full runs tagged as holding it are the candidates
# for a default. A v-name is of the chosen series; Full-v9 names a Full run.
$seriesBuilds = @($builds | Where-Object { [string]$_.buildNumber -cmatch $seriesPattern })
$candidates = @($builds | Where-Object {
        [string]$_.buildNumber -cmatch $seriesPattern -or
        ($Workload -cne 'Full' -and [string]$_.buildNumber -cmatch $fullPattern -and (Get-WorkloadTag $_) -contains "workload-$Workload") })

function Test-Artifact
{
    param ([int]$RunId)
    return [bool](Invoke-Ado "$base/$RunId/artifacts?artifactName=$artifactName&api-version=7.1")
}

function Get-RunLabel
{
    # How a run is called in messages, labels, variables and the run name: 'v9' (the counter at the end of its name) or 'run <id>' for an old
    # run without one. A run name is text a person or a step could have set (any step can print ##vso[build.updatebuildnumber]), and it ends up
    # inside Azure DevOps logging commands: only plain characters go through (no brackets, percent signs, semicolons or #), so a run whose
    # name has others is refused here, before anything prints it. Every message uses this, never the raw name.
    param ($Build)
    $name = [string]$Build.buildNumber
    if ($name -cnotmatch '\A[\w .()-]{1,40}\z')
    {
        throw "The run name of export run id $($Build.id) has characters or a length this pipeline will not pass on (letters, digits, space, dot, hyphen and round brackets, up to 40). It is set by the export pipeline's name: line."
    }
    if ($Workload -cne 'Full' -and $name -cmatch $fullPattern) { return $name -creplace "\A$Tenant-", '' }
    if ($name -cmatch '(?:\A|-)(v\d{1,6})\z') { return $Matches[1] }
    return "run $($Build.id)"
}

function Resolve-Version
{
    # A named run: friendly name or numeric id -> the build, after checking it is a successful run of this pipeline with its artifact.
    param ([string]$Version)
    if ($Version -cmatch '\A(Full-)?v\d{1,6}\z')
    {
        $named = if ($Version -clike 'Full-*') { @($builds | Where-Object { [string]$_.buildNumber -ceq "$Tenant-$Version" }) }
        else { @($seriesBuilds | Where-Object { [string]$_.buildNumber -cmatch "-$Version\z" }) }
        $found = $named | Select-Object -First 1
        if (-not $found) { throw "There is no completed run named $Version of the $what exports (run names look like $Tenant-$Workload-v9)." }
    }
    else
    {
        $found = @($builds | Where-Object { [string]$_.id -eq $Version }) | Select-Object -First 1
        if (-not $found)
        {
            $found = Invoke-Ado "$base/$Version`?api-version=7.1"
            if (-not $found) { throw "There is no run $Version in this project." }
            if ([int]$found.definition.id -ne $definitionId) { throw "Run $Version belongs to another pipeline than the $Tenant export pipeline." }
        }
        # A run of another workload series is refused (an old run with no series name, such as the legacy export-vN, is still allowed).
        if ([string]$found.buildNumber -cmatch "\A$([regex]::Escape($Tenant))-([A-Za-z0-9]+)-v\d{1,6}\z" -and $Matches[1] -cne $Workload -and $Matches[1] -cne 'export' -and $Matches[1] -cne 'Full')
        {
            throw "Run $Version is a $($Matches[1]) export, not $Workload. Pick a run of the $what exports."
        }
    }
    # A Full run with no tags was made before runs were tagged: taken when named, as only what both exports hold is compared.
    $tags = Get-WorkloadTag $found
    if ($Workload -cne 'Full' -and [string]$found.buildNumber -cmatch $fullPattern -and $tags.Count -and $tags -notcontains "workload-$Workload")
    {
        throw "Run $Version is a Full export that does not hold $Workload. Pick another run."
    }
    if ([string]$found.result -ne 'succeeded') { throw "Run $(Get-RunLabel $found) (id $($found.id)) of the $what export did not succeed (result: $($found.result))." }
    if (-not (Test-Artifact ([int]$found.id))) { throw "Run $(Get-RunLabel $found) (id $($found.id)) of the $what export no longer has its artifact $artifactName (retention deleted it). Pick another run." }
    return $found
}

# Successful runs that still have their artifact, newest first, checked one at a time and only as far as needed.
function Get-Candidate
{
    param ([int]$BelowId = [int]::MaxValue, [int]$Skip = 0)
    $count = 0
    foreach ($build in $candidates | Where-Object { [string]$_.result -eq 'succeeded' -and [int]$_.id -lt $BelowId })
    {
        if (-not (Test-Artifact ([int]$build.id))) { continue }
        if ($count -ge $Skip) { return $build }
        $count++
    }
    return $null
}

$latest = if ($ExportVersion) { Resolve-Version $ExportVersion } else { Get-Candidate }
if (-not $latest) { throw "There is no successful export of $what with its artifact still available; take a fresh export first." }

if ($NoPrevious) { $previous = $null }
elseif ($PreviousVersion)
{
    $previous = Resolve-Version $PreviousVersion
    if ([int]$previous.id -eq [int]$latest.id) { throw "The previous and the latest export are the same run ($(Get-RunLabel $latest), id $($latest.id)); pick two different exports." }
    if ([int]$previous.id -gt [int]$latest.id) { throw "The previous export ($(Get-RunLabel $previous)) must be older than the latest ($(Get-RunLabel $latest)), but it is newer. Swap them." }
}
else
{
    $previous = Get-Candidate -BelowId ([int]$latest.id)
    if (-not $previous) { throw "There is no earlier successful export of $what; take a fresh export first (the latest is $(Get-RunLabel $latest), id $($latest.id))." }
}

$result = [pscustomobject]@{
    DefinitionId = [string]$definitionId
    ArtifactName = $artifactName
    Latest       = [pscustomobject]@{ RunId = [string]$latest.id; Name = Get-RunLabel $latest }
    Previous     = if ($previous) { [pscustomobject]@{ RunId = [string]$previous.id; Name = Get-RunLabel $previous } } else { $null }
}
if ($NoPrevious) { Write-Host "$what export: $($result.Latest.Name) (run $($result.Latest.RunId))" }
else { Write-Host "$what changes: previous $($result.Previous.Name) (run $($result.Previous.RunId)) -> latest $($result.Latest.Name) (run $($result.Latest.RunId))" }
if ($SetVariables)
{
    $variables = if ($VariablePrefix) { [ordered]@{
        "${VariablePrefix}DEFINITION_ID" = $result.DefinitionId
        "${VariablePrefix}ARTIFACT_NAME" = $result.ArtifactName
        "${VariablePrefix}RUN"           = $result.Latest.RunId
        "${VariablePrefix}NAME"          = $result.Latest.Name
    } } else { [ordered]@{
        DEFINITION_ID = $result.DefinitionId
        ARTIFACT_NAME = $result.ArtifactName
        LATEST_RUN    = $result.Latest.RunId
        PREVIOUS_RUN  = $result.Previous.RunId
        LATEST_NAME   = $result.Latest.Name
        PREVIOUS_NAME = $result.Previous.Name
    } }
    foreach ($key in $variables.Keys) { Write-Host "##vso[task.setvariable variable=$key]$($variables[$key])" }
}
$result
