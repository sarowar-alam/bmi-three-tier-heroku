<#
.SYNOPSIS
    Provision, deploy, inspect, or tear down the BMI three-tier app on Heroku.

.EXAMPLE
    .\deploy-heroku.ps1 -Action Up -Commit     # create app + Postgres, deploy, verify
    .\deploy-heroku.ps1 -Action Status         # show app, add-ons, dynos, last release, health
    .\deploy-heroku.ps1 -Action Down           # destroy app and database (asks for confirmation)
    .\deploy-heroku.ps1 -Action Down -Force    # destroy without prompting
#>
[CmdletBinding()]
param(
    [ValidateSet('Up', 'Down', 'Status')]
    [string]$Action = 'Up',

    [ValidatePattern('^[a-z][a-z0-9-]{1,28}[a-z0-9]$')]
    [string]$AppName = 'bmi-three-tier',

    [string]$Region = 'us',

    [string]$PostgresPlan = 'essential-0',

    [string]$GitRemote = 'heroku',

    # Commit all pending changes before deploying (Heroku only deploys committed code).
    [switch]$Commit,

    # Skip the confirmation prompt on Down.
    [switch]$Force,

    [switch]$SkipHealthCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot

# ---------------------------------------------------------------- helpers

function Write-Step { param([string]$Message) Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Message) Write-Host "    [OK] $Message" -ForegroundColor Green }
function Write-Warn { param([string]$Message) Write-Host "    [WARN] $Message" -ForegroundColor Yellow }

# Runs a native command, never throws on non-zero exit; returns ExitCode + Output.
function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [switch]$Quiet,
        [switch]$StdoutOnly
    )
    $lines = New-Object System.Collections.Generic.List[string]
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue' # Windows PowerShell 5.1 turns native stderr into terminating errors otherwise
    $global:LASTEXITCODE = 0
    try {
        if ($StdoutOnly) {
            & $Exe @Arguments 2>$null | ForEach-Object { $lines.Add("$_") }
        }
        else {
            & $Exe @Arguments 2>&1 | ForEach-Object {
                $text = "$_"
                $lines.Add($text)
                if (-not $Quiet) { Write-Host "    $text" }
            }
        }
        $exitCode = $global:LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
    [pscustomobject]@{
        ExitCode = $exitCode
        Output   = ($lines -join "`n")
    }
}

# Same as Invoke-Native but throws when the command fails.
function Invoke-NativeChecked {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [string[]]$Arguments = @(),
        [switch]$Quiet
    )
    $result = Invoke-Native -Exe $Exe -Arguments $Arguments -Quiet:$Quiet
    if ($result.ExitCode -ne 0) {
        throw "'$Exe $($Arguments -join ' ')' failed with exit code $($result.ExitCode).`n$($result.Output)"
    }
    $result
}

function Invoke-HerokuCli { param([string[]]$Arguments, [switch]$Quiet) Invoke-NativeChecked -Exe 'heroku' -Arguments $Arguments -Quiet:$Quiet }
function Invoke-GitCli    { param([string[]]$Arguments, [switch]$Quiet) Invoke-NativeChecked -Exe 'git'    -Arguments $Arguments -Quiet:$Quiet }

# Always returns an array (possibly empty); throws if the command or JSON parsing fails.
function Get-HerokuJson {
    param([string[]]$Arguments)
    $result = Invoke-Native -Exe 'heroku' -Arguments $Arguments -StdoutOnly
    if ($result.ExitCode -ne 0) { throw "'heroku $($Arguments -join ' ')' failed with exit code $($result.ExitCode)." }
    try { $parsed = @($result.Output | ConvertFrom-Json) }
    catch { throw "Could not parse JSON from 'heroku $($Arguments -join ' ')': $($_.Exception.Message)" }
    , $parsed
}

function Test-Prerequisites {
    Write-Step 'Checking prerequisites'
    foreach ($tool in 'heroku', 'git') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "'$tool' was not found on PATH. Install it and reopen the terminal."
        }
    }
    Write-Ok "heroku: $((Invoke-HerokuCli -Arguments @('--version') -Quiet).Output.Trim())"
    Write-Ok "git:    $((Invoke-GitCli -Arguments @('--version') -Quiet).Output.Trim())"

    $inRepo = Invoke-Native -Exe 'git' -Arguments @('rev-parse', '--is-inside-work-tree') -Quiet
    if ($inRepo.ExitCode -ne 0) { throw "$RepoRoot is not a git repository." }
}

function Confirm-HerokuLogin {
    Write-Step 'Checking Heroku login'
    $whoami = Invoke-Native -Exe 'heroku' -Arguments @('auth:whoami') -Quiet
    if ($whoami.ExitCode -ne 0) {
        Write-Warn 'Not logged in; starting interactive login.'
        & heroku login
        if ($LASTEXITCODE -ne 0) { throw 'heroku login failed.' }
        $whoami = Invoke-HerokuCli -Arguments @('auth:whoami') -Quiet
    }
    Write-Ok "Logged in as $($whoami.Output.Trim())"
}

# Returns $true / $false; throws on unexpected errors (network, permissions) so we never guess.
function Test-AppExists {
    $result = Invoke-Native -Exe 'heroku' -Arguments @('apps:info', '--app', $AppName) -Quiet
    if ($result.ExitCode -eq 0) { return $true }
    if ($result.Output -match "find that app|not found") { return $false }
    throw "Could not query app '$AppName' (it may belong to another account):`n$($result.Output)"
}

function Test-PostgresAttached {
    $addons = Get-HerokuJson -Arguments @('addons', '--app', $AppName, '--json')
    foreach ($addon in $addons) {
        if ($addon.addon_service.name -eq 'heroku-postgresql') { return $true }
    }
    return $false
}

function Get-AppUrl {
    $info = Get-HerokuJson -Arguments @('apps:info', '--app', $AppName, '--json')
    if ($info.Count -eq 0) { return "https://$AppName.herokuapp.com/" }
    $info[0].app.web_url
}

function Test-FileHasCarriageReturn {
    param([string]$Path)
    [System.IO.File]::ReadAllBytes($Path) -contains 13
}

function Assert-DeployFiles {
    Write-Step 'Validating deploy files'
    foreach ($file in 'package.json', 'Procfile', 'app\backend\src\server.js', 'app\backend\src\migrate.js') {
        if (-not (Test-Path (Join-Path $RepoRoot $file))) { throw "Required file missing: $file" }
    }
    # CRLF in the Procfile can corrupt process type names on Heroku.
    $procfile = Join-Path $RepoRoot 'Procfile'
    if (Test-FileHasCarriageReturn $procfile) {
        $text = [System.IO.File]::ReadAllText($procfile) -replace "`r`n", "`n"
        [System.IO.File]::WriteAllText($procfile, $text)
        Write-Warn 'Procfile had CRLF line endings; converted to LF.'
    }
    Write-Ok 'All required files present'
}

function Sync-GitState {
    Write-Step 'Preparing git state'
    $branch = (Invoke-GitCli -Arguments @('branch', '--show-current') -Quiet).Output.Trim()
    if (-not $branch) { throw 'Detached HEAD; check out a branch first.' }

    $dirty = (Invoke-GitCli -Arguments @('status', '--porcelain') -Quiet).Output.Trim()
    if ($dirty) {
        if (-not $Commit) {
            throw "Uncommitted changes found. Heroku only deploys committed code. Commit them or re-run with -Commit.`n$dirty"
        }
        Invoke-GitCli -Arguments @('add', '-A') -Quiet | Out-Null
        Invoke-GitCli -Arguments @('commit', '-m', 'Deploy to Heroku') -Quiet | Out-Null
        Write-Ok 'Committed pending changes'
    }
    Write-Ok "Branch: $branch"
    $branch
}

# Authenticates with the Heroku CLI token, bypassing stale Windows Credential Manager entries.
function Push-ToHeroku {
    param([Parameter(Mandatory)][string]$Branch)
    $token = (Invoke-Native -Exe 'heroku' -Arguments @('auth:token') -StdoutOnly).Output.Trim()
    if (-not $token) { throw 'Could not obtain a Heroku auth token. Run: heroku login' }
    $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("heroku:$token"))

    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $result = Invoke-Native -Exe 'git' -Arguments @(
            '-c', 'credential.helper=',
            '-c', "http.extraHeader=Authorization: Basic $basic",
            'push', $GitRemote, "${Branch}:main")
    }
    finally {
        Remove-Item Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue
    }
    if ($result.ExitCode -ne 0) { throw "git push to '$GitRemote' failed with exit code $($result.ExitCode)." }
}

function Wait-LatestRelease {
    param([int]$TimeoutSeconds = 180)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $releases = Get-HerokuJson -Arguments @('releases', '--app', $AppName, '--json', '--num', '1')
        if ($releases.Count -gt 0) {
            $release = $releases[0]
            switch ($release.status) {
                'succeeded' { Write-Ok "Release v$($release.version) succeeded: $($release.description)"; return }
                'failed'    { throw "Release v$($release.version) failed ($($release.description)). Run: heroku releases:output $($release.version) -a $AppName" }
            }
        }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    throw "Timed out waiting for the release to finish. Check: heroku releases -a $AppName"
}

function Test-AppHealth {
    param([int]$Attempts = 12, [int]$DelaySeconds = 5)
    $url = (Get-AppUrl).TrimEnd('/') + '/health'
    Write-Host "    Probing $url"
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15
            if ($response.StatusCode -eq 200) { Write-Ok "Health check passed: $($response.Content)"; return $true }
        }
        catch {
            Write-Host "    attempt $i/$Attempts failed: $($_.Exception.Message)"
        }
        Start-Sleep -Seconds $DelaySeconds
    }
    return $false
}

# ---------------------------------------------------------------- actions

function Invoke-Up {
    Assert-DeployFiles
    Confirm-HerokuLogin

    Write-Step "Ensuring app '$AppName' exists"
    if (Test-AppExists) { Write-Ok 'App already exists' }
    else {
        Invoke-HerokuCli -Arguments @('apps:create', $AppName, '--region', $Region) | Out-Null
        Write-Ok 'App created'
    }

    Write-Step 'Ensuring Heroku Postgres is attached'
    if (Test-PostgresAttached) { Write-Ok 'Postgres already attached' }
    else {
        Invoke-HerokuCli -Arguments @('addons:create', "heroku-postgresql:$PostgresPlan", '--app', $AppName) | Out-Null
        Write-Ok "Postgres ($PostgresPlan) created"
    }
    Invoke-HerokuCli -Arguments @('pg:wait', '--app', $AppName) | Out-Null

    Write-Step 'Setting config vars'
    Invoke-HerokuCli -Arguments @('config:set', 'NODE_ENV=production', '--app', $AppName) -Quiet | Out-Null
    Write-Ok 'NODE_ENV=production'

    $branch = Sync-GitState

    Write-Step 'Configuring git remote'
    Invoke-HerokuCli -Arguments @('git:remote', '--app', $AppName, '--remote', $GitRemote) -Quiet | Out-Null
    Write-Ok "Remote '$GitRemote' -> $AppName"

    Write-Step "Deploying $branch to Heroku (build + release/migrations)"
    Push-ToHeroku -Branch $branch
    Wait-LatestRelease

    Write-Step 'Ensuring web dyno is running'
    Invoke-HerokuCli -Arguments @('ps:scale', 'web=1', '--app', $AppName) | Out-Null

    if (-not $SkipHealthCheck) {
        Write-Step 'Verifying deployment'
        if (-not (Test-AppHealth)) {
            throw "App did not become healthy. Check logs: heroku logs --tail -a $AppName"
        }
    }

    Write-Host "`nDeployed: $(Get-AppUrl)" -ForegroundColor Green
}

function Invoke-Status {
    Confirm-HerokuLogin
    Write-Step "Status of '$AppName'"
    if (-not (Test-AppExists)) { Write-Warn 'App does not exist.'; return }
    Invoke-HerokuCli -Arguments @('apps:info', '--app', $AppName) | Out-Null
    Write-Step 'Add-ons'
    Invoke-HerokuCli -Arguments @('addons', '--app', $AppName) | Out-Null
    Write-Step 'Dynos'
    Invoke-HerokuCli -Arguments @('ps', '--app', $AppName) | Out-Null
    Write-Step 'Latest release'
    Invoke-HerokuCli -Arguments @('releases', '--app', $AppName, '--num', '1') | Out-Null
    Write-Step 'Health'
    if (Test-AppHealth -Attempts 1) { return }
    Write-Warn 'Health endpoint not reachable.'
}

function Invoke-Down {
    Confirm-HerokuLogin
    Write-Step "Tearing down '$AppName'"
    if (-not (Test-AppExists)) {
        Write-Ok 'App does not exist; nothing to destroy.'
    }
    else {
        if (-not $Force) {
            Write-Warn 'This permanently deletes the app, its Postgres database, and all data.'
            $answer = Read-Host "Type the app name ($AppName) to confirm"
            if ($answer -ne $AppName) { throw 'Confirmation did not match; aborting.' }
        }
        Invoke-HerokuCli -Arguments @('apps:destroy', '--app', $AppName, '--confirm', $AppName) | Out-Null
        if (Test-AppExists) { throw "App '$AppName' still exists after destroy." }
        Write-Ok 'App and add-ons destroyed'
    }

    $remoteUrl = Invoke-Native -Exe 'git' -Arguments @('remote', 'get-url', $GitRemote) -Quiet
    if ($remoteUrl.ExitCode -eq 0 -and $remoteUrl.Output -match [regex]::Escape("git.heroku.com/$AppName.git")) {
        Invoke-GitCli -Arguments @('remote', 'remove', $GitRemote) -Quiet | Out-Null
        Write-Ok "Removed git remote '$GitRemote'"
    }
    Write-Host "`nTeardown complete." -ForegroundColor Green
}

# ---------------------------------------------------------------- main

Push-Location $RepoRoot
try {
    Test-Prerequisites
    switch ($Action) {
        'Up'     { Invoke-Up }
        'Status' { Invoke-Status }
        'Down'   { Invoke-Down }
    }
}
catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Pop-Location
}
