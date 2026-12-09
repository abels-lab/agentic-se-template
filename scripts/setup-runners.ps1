<#
.SYNOPSIS
    One-click bootstrap and start script for self-hosted GitHub Actions agent runners on Windows.

.DESCRIPTION
    Downloads the latest GitHub Actions runner binary once, registers one runner directory
    per role (default: architect, implementer) using a fresh registration token fetched via `gh`,
    and starts each runner cleanly in the background (or as a Windows Service with -Service).

.EXAMPLE
    .\scripts\setup-runners.ps1
    .\scripts\setup-runners.ps1 -Roles @("architect","implementer","deploy-server") -Service
    .\scripts\setup-runners.ps1 -Stop
#>
[CmdletBinding()]
param(
    [string]$Repo = "",
    [string[]]$Roles = @("architect", "implementer"),
    [string]$Dir = "",
    [switch]$Service,
    [switch]$Stop
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-RepoSlug {
    param([string]$ExplicitRepo)
    if (-not [string]::IsNullOrWhiteSpace($ExplicitRepo)) {
        return $ExplicitRepo.Trim()
    }
    $remote = (git remote get-url origin 2>$null | Out-String).Trim()
    if (-not $remote) {
        throw "Could not determine owner/repo from git remote 'origin'. Pass -Repo <owner/repo>."
    }
    $slug = $remote -replace '^git@[^:]+:', '' -replace '^https?://[^/]+/', '' -replace '\.git$', ''
    if ($slug -notmatch '^[^/]+/[^/]+$') {
        throw "Invalid repository slug '$slug'. Pass -Repo <owner/repo>."
    }
    return $slug
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    throw "Required command 'gh' is not installed or not in PATH."
}

$Repo = Resolve-RepoSlug -ExplicitRepo $Repo
$repoName = ($Repo -split '/')[1]
if ([string]::IsNullOrWhiteSpace($Dir)) {
    $Dir = Join-Path $HOME "actions-runners\$repoName"
}
$hostShort = $env:COMPUTERNAME

if ($Stop) {
    foreach ($role in $Roles) {
        $r = $role.Trim()
        if (-not $r) { continue }
        $rdir = Join-Path $Dir $r
        $pidFile = Join-Path $rdir "runner.pid"
        if (Test-Path $pidFile) {
            $pidVal = (Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1).Trim()
            if ($pidVal -match '^\d+$') {
                $proc = Get-Process -Id ([int]$pidVal) -ErrorAction SilentlyContinue
                if ($proc) {
                    Write-Host "==> [$r] Stopping background runner PID $pidVal..."
                    Stop-Process -Id ([int]$pidVal) -Force
                }
            }
            Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
        } elseif ($Service -and (Test-Path $rdir)) {
            $svc = Get-Service -Name "actions.runner.*.$hostShort-$repoName-$r" -ErrorAction SilentlyContinue
            if ($svc) {
                Write-Host "==> [$r] Stopping service $($svc.Name)..."
                Stop-Service -Name $svc.Name
            }
        } else {
            Write-Host "==> [$r] No running runner found at $rdir."
        }
    }
    exit 0
}

gh auth status | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "gh CLI is not authenticated. Run 'gh auth login' first."
}

$arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
$runnerTag = (gh api repos/actions/runner/releases/latest --jq .tag_name).Trim()
if ($LASTEXITCODE -ne 0 -or -not $runnerTag) {
    throw "Failed to fetch latest actions/runner release tag."
}
$runnerVer = $runnerTag.TrimStart('v')
$archiveName = "actions-runner-win-$arch-$runnerVer.zip"
$archiveUrl = "https://github.com/actions/runner/releases/download/$runnerTag/$archiveName"
$cacheDir = Join-Path $Dir ".cache"
$archivePath = Join-Path $cacheDir $archiveName

New-Item -ItemType Directory -Force -Path $Dir, $cacheDir | Out-Null

function Ensure-RunnerArchive {
    if (Test-Path $archivePath) {
        Write-Host "==> Using cached runner archive: $archivePath"
        return
    }
    Write-Host "==> Downloading $archiveUrl..."
    $tmp = "$archivePath.tmp"
    Invoke-WebRequest -Uri $archiveUrl -OutFile $tmp -UseBasicParsing
    Move-Item -Path $tmp -Destination $archivePath -Force
}

Write-Host "==> Repository: $Repo"
Write-Host "==> Base directory: $Dir"
Write-Host "==> Roles: $($Roles -join ', ')"

foreach ($role in $Roles) {
    $r = $role.Trim()
    if (-not $r) { continue }
    $rdir = Join-Path $Dir $r
    $rname = "$hostShort-$repoName-$r"
    $runnerMarker = Join-Path $rdir ".runner"
    $configCmd = Join-Path $rdir "config.cmd"
    $runCmd = Join-Path $rdir "run.cmd"
    $pidFile = Join-Path $rdir "runner.pid"
    $logFile = Join-Path $rdir "runner.log"
    $errFile = Join-Path $rdir "runner.err.log"

    if (-not (Test-Path $runnerMarker)) {
        Ensure-RunnerArchive
        New-Item -ItemType Directory -Force -Path $rdir | Out-Null
        if (-not (Test-Path $configCmd)) {
            Write-Host "==> [$r] Extracting runner into $rdir..."
            Expand-Archive -Path $archivePath -DestinationPath $rdir -Force
        }

        Write-Host "==> [$r] Requesting registration token for $Repo..."
        $regToken = (gh api -X POST "repos/$Repo/actions/runners/registration-token" --jq .token).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $regToken) {
            throw "Failed to retrieve registration token for $Repo."
        }

        Write-Host "==> [$r] Configuring runner '$rname' (labels: self-hosted,$r)..."
        $cfgArgs = @(
            "--unattended",
            "--replace",
            "--url", "https://github.com/$Repo",
            "--token", $regToken,
            "--name", $rname,
            "--labels", "self-hosted,$r"
        )
        if ($Service) {
            $cfgArgs += "--runasservice"
        }

        Push-Location $rdir
        try {
            & $configCmd @cfgArgs
            if ($LASTEXITCODE -ne 0) {
                throw "config.cmd failed for role '$r' (exit code $LASTEXITCODE)."
            }
        } finally {
            Pop-Location
        }
    } else {
        Write-Host "==> [$r] Already configured at $rdir (reusing existing registration)."
    }

    if ($Service) {
        $svc = Get-Service -Name "actions.runner.*.$rname" -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne "Running") {
            Write-Host "==> [$r] Starting Windows service $($svc.Name)..."
            Start-Service -Name $svc.Name
        } elseif ($svc) {
            Write-Host "==> [$r] Windows service $($svc.Name) is already running."
        } else {
            Write-Host "==> [$r] Configured with --runasservice; check Windows Services if not running."
        }
    } else {
        $alreadyRunning = $false
        if (Test-Path $pidFile) {
            $pidVal = (Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1).Trim()
            if ($pidVal -match '^\d+$' -and (Get-Process -Id ([int]$pidVal) -ErrorAction SilentlyContinue)) {
                Write-Host "==> [$r] Already running (PID $pidVal)."
                $alreadyRunning = $true
            }
        }
        if (-not $alreadyRunning) {
            Write-Host "==> [$r] Starting background runner..."
            $proc = Start-Process -FilePath "cmd.exe" `
                -ArgumentList "/c", "`"$runCmd`"" `
                -WorkingDirectory $rdir `
                -WindowStyle Hidden `
                -RedirectStandardOutput $logFile `
                -RedirectStandardError $errFile `
                -PassThru
            Set-Content -Path $pidFile -Value $proc.Id -Encoding Ascii
            Write-Host "==> [$r] Started PID $($proc.Id) (log: $logFile)"
        }
    }
}

Write-Host ""
Write-Host "==> Runner summary ($Repo):"
foreach ($role in $Roles) {
    $r = $role.Trim()
    if (-not $r) { continue }
    $rdir = Join-Path $Dir $r
    if ($Service) {
        Write-Host "  - ${r}: Windows Service ($rdir)"
    } else {
        $pidFile = Join-Path $rdir "runner.pid"
        $pidVal = if (Test-Path $pidFile) { (Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1).Trim() } else { "none" }
        Write-Host "  - ${r}: PID $pidVal | log: $(Join-Path $rdir 'runner.log')"
    }
}
