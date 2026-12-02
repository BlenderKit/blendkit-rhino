[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[0-9a-f]{40}$')]
    [string]$Commit,

    [Parameter(Mandatory = $true)]
    [ValidateSet('bk_client-macos-arm64', 'bk_client-macos-x86_64')]
    [string]$ArtifactName,

    [Parameter(Mandatory = $true)]
    [string]$Destination,

    [ValidateRange(60, 3600)]
    [int]$TimeoutSeconds = 1800
)

$ErrorActionPreference = 'Stop'
$repository = 'BlenderKit/bk_client'
$apiBase = "https://api.github.com/repos/$repository"
$token = $env:GH_TOKEN
if ([string]::IsNullOrWhiteSpace($token)) {
    $token = $env:GITHUB_TOKEN
}
if ([string]::IsNullOrWhiteSpace($token)) {
    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if ($gh) {
        $token = (& $gh.Source auth token 2>$null | Out-String).Trim()
    }
}
if ([string]::IsNullOrWhiteSpace($token)) {
    throw 'Downloading Actions artifacts requires GH_TOKEN/GITHUB_TOKEN with Actions read/write access, or an authenticated GitHub CLI.'
}

$headers = @{
    'Accept' = 'application/vnd.github+json'
    'Authorization' = "Bearer $token"
    'User-Agent' = 'BlenderKit-Rhino-Packager'
    'X-GitHub-Api-Version' = '2022-11-28'
}
$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
$dispatched = $false
$run = $null

while ($true) {
    $response = Invoke-RestMethod -Method Get -Uri "$apiBase/actions/runs?head_sha=$Commit&per_page=100" -Headers $headers
    $run = $response.workflow_runs |
        Where-Object {
            $_.head_sha -eq $Commit -and
            $_.head_branch -eq 'main' -and
            $_.name -eq 'build' -and
            @('push', 'workflow_dispatch') -contains $_.event
        } |
        Sort-Object created_at -Descending |
        Select-Object -First 1

    if (-not $run) {
        if (-not $dispatched) {
            Write-Host "[client] No build run exists for $Commit; dispatching the main build."
            Invoke-RestMethod -Method Post `
                -Uri "$apiBase/actions/workflows/build.yml/dispatches" `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body (@{ ref = 'main'; inputs = @{ make_release = 'no' } } | ConvertTo-Json -Depth 4) |
                Out-Null
            $dispatched = $true
        }
    } elseif ($run.status -eq 'completed') {
        if ($run.conclusion -ne 'success') {
            throw "Client build run $($run.id) for $Commit completed with '$($run.conclusion)'."
        }
        break
    }

    if ([DateTime]::UtcNow -ge $deadline) {
        throw "Timed out waiting for a successful Client build for commit $Commit."
    }
    Start-Sleep -Seconds 15
}

$artifactsResponse = Invoke-RestMethod -Method Get `
    -Uri "$apiBase/actions/runs/$($run.id)/artifacts?per_page=100" `
    -Headers $headers
$artifact = $artifactsResponse.artifacts |
    Where-Object { $_.name -eq $ArtifactName -and -not $_.expired } |
    Sort-Object created_at -Descending |
    Select-Object -First 1
if (-not $artifact) {
    throw "Successful Client build run $($run.id) has no unexpired '$ArtifactName' artifact."
}

$temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) ("bk-client-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temporaryDirectory | Out-Null
$archivePath = Join-Path $temporaryDirectory 'artifact.zip'
$extractedPath = Join-Path $temporaryDirectory $ArtifactName
try {
    Invoke-WebRequest -Method Get `
        -Uri "$apiBase/actions/artifacts/$($artifact.id)/zip" `
        -Headers $headers `
        -OutFile $archivePath

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        $entries = @($archive.Entries | Where-Object { $_.FullName -ceq $ArtifactName })
        if ($entries.Count -ne 1 -or $entries[0].Length -le 0) {
            throw "Artifact archive does not contain exactly one non-empty '$ArtifactName' file."
        }
        $inputStream = $entries[0].Open()
        $outputStream = [IO.File]::Open($extractedPath, [IO.FileMode]::CreateNew)
        try {
            $inputStream.CopyTo($outputStream)
        } finally {
            $outputStream.Dispose()
            $inputStream.Dispose()
        }
    } finally {
        $archive.Dispose()
    }

    $destinationPath = [IO.Path]::GetFullPath($Destination)
    $destinationDirectory = Split-Path -Parent $destinationPath
    if (-not (Test-Path -LiteralPath $destinationDirectory)) {
        New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
    }
    Copy-Item -LiteralPath $extractedPath -Destination $destinationPath -Force
    Write-Host "[client] Downloaded $ArtifactName for $Commit from successful run $($run.id)."
} finally {
    Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force
}
