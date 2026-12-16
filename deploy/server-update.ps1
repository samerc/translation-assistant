<#
  Translation Assistant: update the live site from GitHub (SRV25).

  Run in PowerShell "as Administrator":

      powershell -NoProfile -ExecutionPolicy Bypass -File C:\inetpub\www\translate\repo\deploy\server-update.ps1
      ... -Rollback     back to the release that was live before the last update (code only)

  What it does, stopping at the first problem (the live site is untouched until step 5):
    1. backs up the database to backups\db (signing in with the weekly server backup's
       MariaDB file, C:\ProgramData\vps-backup\mariadb.cnf; no password anywhere else);
    2. pulls main from GitHub (fast-forward only);
    3. builds the backend and the frontend in repo\ (npm install scripts are not run: this
       runs as Administrator; bcrypt and sharp ship ready-made Windows binaries);
    4. puts the result in a new folder releases\<date>-<commit>\ (own production
       node_modules, web.config files from deploy\iis\);
    5. stops both app pools, points C:\inetpub\www\translate\current at the new
       release, starts them again (the backend runs any new database migration as it starts);
    6. checks /api/health/ready and the home page through IIS on this machine;
    7. keeps the last 3 releases and the last 10 database backups.
  A log of each run is kept in deploy-logs\. Nothing secret is printed or put on a command line.
#>
#Requires -RunAsAdministrator
param(
    [string]$Branch = 'main',
    [switch]$Rollback,
    [string]$Root = 'C:\inetpub\www\translate',
    [string]$HostName = 'translate.fancyshark.com'
)
$ErrorActionPreference = 'Stop'
Import-Module WebAdministration

$Repo = "$Root\repo"; $Releases = "$Root\releases"; $Current = "$Root\current"
$State = "$Root\state"; $DbBackups = "$Root\backups\db"
$Pools = 'TranslationAssistant', 'TranslationAssistantApi'
$WebPool = 'IIS AppPool\TranslationAssistant'
$MyCnf = 'C:\ProgramData\vps-backup\mariadb.cnf'
$Database = 'translation_assistant'
$Stamp = Get-Date -Format 'yyyyMMdd-HHmm'

New-Item -ItemType Directory -Force -Path "$Root\deploy-logs" | Out-Null
Start-Transcript -Path "$Root\deploy-logs\update-$Stamp.log" -Append | Out-Null

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Fail($m) { Say $m Red; Stop-Transcript | Out-Null; exit 1 }
function Run([string]$what, [scriptblock]$cmd) {
    Say "   $what"
    # git and npm write progress and warnings to stderr: judge them by their exit code only.
    $ErrorActionPreference = 'Continue'
    & $cmd
    if ($LASTEXITCODE) { Fail "   FAILED: $what (exit $LASTEXITCODE). The live site was not changed." }
}
# The pools read the release through the link: they need rights on the link itself too.
function Grant-Link {
    & icacls.exe $Current /grant 'IIS AppPool\TranslationAssistant:RX' 'IIS AppPool\TranslationAssistantApi:RX' | Out-Null
    if ($LASTEXITCODE) { Say '   WARNING: could not give the app pools rights on the current release' Yellow }
    & icacls.exe $Current /L /grant 'IIS AppPool\TranslationAssistant:RX' 'IIS AppPool\TranslationAssistantApi:RX' | Out-Null
    $global:LASTEXITCODE = 0
}
function LiveTarget { if (Test-Path $Current) { (Get-Item $Current).Target | Select-Object -First 1 } }

function Switch-To([string]$release) {
    Say "   stopping the app pools"
    foreach ($p in $Pools) { if ((Get-WebAppPoolState $p).Value -ne 'Stopped') { Stop-WebAppPool $p } }
    foreach ($p in $Pools) { $n = 0; while ((Get-WebAppPoolState $p).Value -ne 'Stopped' -and $n++ -lt 60) { Start-Sleep 1 } }
    # Node may need a moment to exit after its pool stops.
    Start-Sleep 2
    if (Test-Path $Current) { (Get-Item $Current).Delete() }    # removes the link only, never the release
    New-Item -ItemType Junction -Path $Current -Target $release | Out-Null
    Grant-Link
    Say "   current -> $release"
    foreach ($p in $Pools) { Start-WebAppPool $p }
    Say "   app pools started"
}

function Check-Site {
    Say '   waiting for the site (the first start can take a minute or two: migrations, Defender)'
    $deadline = (Get-Date).AddMinutes(4)
    $api = ''; $page = ''
    while ((Get-Date) -lt $deadline) {
        $api = & curl.exe -s -k -o NUL -m 60 -w '%{http_code}' --resolve "${HostName}:443:127.0.0.1" "https://$HostName/api/health/ready"
        if ($api -eq '200') { break }
        Start-Sleep 5
    }
    if ($api -eq '200') {
        $page = & curl.exe -s -k -o NUL -m 120 -w '%{http_code}' --resolve "${HostName}:443:127.0.0.1" "https://$HostName/login"
    }
    if ($api -eq '200' -and $page -eq '200') { Say "   /api/health/ready 200, /login 200" Green; return $true }
    Say "   /api/health/ready $api, /login $page" Red
    foreach ($part in 'api', 'web') {
        $log = Get-ChildItem "$Root\data\logs\$part" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($log) { Say "   --- last lines of $($log.FullName)"; Get-Content $log.FullName -Tail 25 | ForEach-Object { Say "   $_" } }
    }
    return $false
}

# --- rollback -------------------------------------------------------------------------------
if ($Rollback) {
    $prev = if (Test-Path "$State\previous.txt") { (Get-Content "$State\previous.txt" -Raw).Trim() }
    if (-not $prev -or -not (Test-Path $prev)) { Fail 'No previous release to go back to.' }
    $live = LiveTarget
    Say "Rolling back to $prev" Cyan
    Say '   (code only: a database migration of the newer release stays; restore backups\db if needed)' Yellow
    Switch-To $prev
    Set-Content "$State\previous.txt" $live
    if (Check-Site) { Say 'Rolled back.' Green } else { Say 'The site does not answer after the rollback: see the log lines above.' Red }
    Stop-Transcript | Out-Null; exit 0
}

if (-not (Test-Path "$Repo\.git")) { Fail "No repo at $Repo (run deploy\server-setup.ps1 first)." }
if (-not (Test-Path "$Root\config\backend.env")) { Fail "No $Root\config\backend.env (run deploy\server-setup.ps1 first)." }

# --- 1. database backup ----------------------------------------------------------------------
Say '1. Database backup' Cyan
if (-not (Test-Path $MyCnf)) { Fail "No $MyCnf (vps_backup.ps1 -Setup makes it). Not updating without a backup." }
$svc = Get-CimInstance Win32_Service | Where-Object { $_.PathName -match 'mysqld|mariadbd' -and $_.State -eq 'Running' } | Select-Object -First 1
if (-not $svc) { Fail 'MariaDB is not running.' }
$bin = Split-Path ((($svc.PathName -replace '^"([^"]+)".*', '$1') -replace '^(\S+?\.exe).*', '$1'))
$dump = @("$bin\mariadb-dump.exe", "$bin\mysqldump.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $dump) { Fail "No mariadb-dump in $bin." }
New-Item -ItemType Directory -Force -Path $DbBackups | Out-Null
$sql = "$DbBackups\$Database-$Stamp.sql"
Run "dumping $Database" { & $dump "--defaults-extra-file=$MyCnf" -P 3306 --single-transaction --routines --triggers --events --databases $Database "--result-file=$sql" }
Compress-Archive -Path $sql -DestinationPath "$sql.zip" -Force
Remove-Item $sql -Force
Say "   $sql.zip ($([math]::Round((Get-Item "$sql.zip").Length / 1KB)) KB)" Green
Get-ChildItem $DbBackups -Filter '*.sql.zip' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 10 | Remove-Item -Force

# --- 2. pull ----------------------------------------------------------------------------------------
Say "2. GitHub ($Branch)" Cyan
Push-Location $Repo
try {
    $dirty = git status --porcelain
    if ($dirty) { Fail "   $Repo has local changes; not updating:`n$dirty" }
    Run 'git fetch' { git fetch --quiet origin }
    Run "git checkout $Branch" { git checkout --quiet $Branch }
    Run 'git pull (fast-forward only)' { git pull --quiet --ff-only origin $Branch }
    $sha = (git rev-parse --short HEAD).Trim()
    Say "   at ${sha}: $((git log -1 --format=%s).Trim())" Green
} finally { Pop-Location }

# --- 3. build -------------------------------------------------------------------------------------
Say '3. Build' Cyan
$env:NEXT_TELEMETRY_DISABLED = '1'
$env:NEXT_PUBLIC_API_URL = "https://$HostName/api"
$buildEnv = "$Root\config\frontend-build.env"
if (Test-Path $buildEnv) {
    foreach ($line in Get-Content $buildEnv) {
        if ($line -match '^\s*(NEXT_PUBLIC_[A-Z0-9_]+)\s*=\s*(.*)$' -and $Matches[2]) {
            Set-Item -Path "env:$($Matches[1])" -Value $Matches[2]; Say "   $($Matches[1]) set from frontend-build.env"
        }
    }
}
Push-Location "$Repo\backend"
try {
    Run 'backend: npm ci' { npm ci --ignore-scripts --no-audit --no-fund --loglevel=error }
    Run 'backend: build' { npm run build --silent }
} finally { Pop-Location }
Push-Location "$Repo\frontend"
try {
    Run 'frontend: npm ci' { npm ci --ignore-scripts --no-audit --no-fund --loglevel=error }
    Run 'frontend: build' { npm run build }
} finally { Pop-Location }

# --- 4. the new release ----------------------------------------------------------------------------
$release = "$Releases\$Stamp-$sha"
Say "4. Release $release" Cyan
if (Test-Path $release) { Remove-Item $release -Recurse -Force }
New-Item -ItemType Directory -Force -Path "$release\backend", "$release\frontend" | Out-Null
function Copy-Tree($from, $to) {
    & robocopy $from $to /E /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { Fail "   copy failed: $from -> $to (robocopy $LASTEXITCODE)" }
    $global:LASTEXITCODE = 0
}
Copy-Tree "$Repo\backend\dist" "$release\backend\dist"
Copy-Item "$Repo\backend\package.json", "$Repo\backend\package-lock.json" "$release\backend\"
Push-Location "$release\backend"
try { Run 'backend: production dependencies' { npm ci --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error } } finally { Pop-Location }
Copy-Item "$Repo\deploy\iis\web.api.config" "$release\backend\web.config"
Copy-Tree "$Repo\frontend\.next\standalone\frontend" "$release\frontend"
Copy-Tree "$Repo\frontend\.next\static" "$release\frontend\.next\static"
if (Test-Path "$Repo\frontend\public") { Copy-Tree "$Repo\frontend\public" "$release\frontend\public" }
Copy-Item "$Repo\deploy\iis\web.frontend.config" "$release\frontend\web.config"
if (-not (Test-Path "$release\frontend\server.js") -or -not (Test-Path "$release\backend\dist\src\main.js")) { Fail '   the release is incomplete (server.js / main.js missing).' }
# Next.js writes its page cache inside .next: the frontend's pool may change that folder only.
& icacls.exe "$release\frontend\.next" /grant "${WebPool}:(OI)(CI)M" | Out-Null
if ($LASTEXITCODE) { Fail '   could not give the frontend pool rights on .next' }
Set-Content "$release\RELEASE.txt" "$sha $Stamp $Branch"
Say '   ready' Green

# --- 5. switch ---------------------------------------------------------------------------------------
Say '5. Switching the live site' Cyan
$previous = LiveTarget
Switch-To $release
New-Item -ItemType Directory -Force -Path $State | Out-Null
if ($previous -and $previous -notmatch '0-placeholder') { Set-Content "$State\previous.txt" $previous }

# --- 6. check ------------------------------------------------------------------------------------------
Say '6. Check' Cyan
$ok = Check-Site

# --- 7. clean up ------------------------------------------------------------------------------------
$keep = @($release, $previous) | Where-Object { $_ }
Get-ChildItem $Releases -Directory | Where-Object { $_.Name -notmatch '0-placeholder' -and $keep -notcontains $_.FullName } |
    Sort-Object Name -Descending | Select-Object -Skip 1 | Remove-Item -Recurse -Force

if ($ok) { Say "Updated to $sha." Green }
else {
    Say 'The site does not answer correctly after the update (log lines above).' Red
    if ($previous -and $previous -notmatch '0-placeholder') { Say "To go back: ...\server-update.ps1 -Rollback   (database backup: $sql.zip)" Yellow }
}
Stop-Transcript | Out-Null
if (-not $ok) { exit 1 }
