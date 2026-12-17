<#
  Translation Assistant: one-time server setup on SRV25 (run again any time: it only
  adds what's missing and re-applies the rights).

  Run in PowerShell "as Administrator", after cloning the repo into
  C:\inetpub\www\translate\repo (see docs/OPS.md, "Go-live on the new server"):

      powershell -NoProfile -ExecutionPolicy Bypass -File C:\inetpub\www\translate\repo\deploy\server-setup.ps1

  What it does:
    1. checks Node, Git, IIS's HttpPlatformHandler and URL Rewrite;
    2. locks C:\inetpub\www\translate: SYSTEM and Administrators full, nothing
       for anyone else, then exactly these rights:
         IIS AppPool\TranslationAssistant     read  releases\        change  data\logs\web\
         IIS AppPool\TranslationAssistantApi  read  releases\        change  data\uploads\, data\tmp\, data\logs\api\
                                              read  config\backend.env
    3. two app pools (No Managed Code, always running, no periodic recycle, no overlap);
    4. the IIS site "TranslationAssistant" (http on translate.fancyshark.com) with the
       application /api, both preloaded, pointing at C:\inetpub\www\translate\current
       (a placeholder page until the first update);
    5. lets the site set X-Forwarded-For (the visitor-IP rule in the web.config files);
    6. config\backend.env from a template with a new random JWT_SECRET (never shown).
       You paste DB_PASSWORD into it yourself (Notepad as admin);
    7. the https binding with the *.fancyshark.com Cloudflare Origin Certificate
       (C:\vps-admin\sites\vps_cf_origin.ps1 -UseExisting).
  It never prints a secret and puts none on a command line.
#>
#Requires -RunAsAdministrator
param(
    [string]$Root = 'C:\inetpub\www\translate',
    [string]$HostName = 'translate.fancyshark.com',
    [switch]$SkipCertificate
)
$ErrorActionPreference = 'Stop'
Import-Module WebAdministration

$Site = 'TranslationAssistant'
$WebPool = 'TranslationAssistant'
$ApiPool = 'TranslationAssistantApi'
$Node = 'C:\Program Files\nodejs\node.exe'

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Fail($m) { Write-Host $m -ForegroundColor Red; exit 1 }
# Not named Icacls: PowerShell ignores case, and the function would call itself instead of icacls.exe.
function Set-Rights([string[]]$a) { & icacls.exe @a | Out-Null; if ($LASTEXITCODE) { throw "icacls $($a -join ' ') failed" } }

# --- 1. prerequisites -------------------------------------------------------------
Say '1. Checking the prerequisites' Cyan
if (-not (Test-Path $Node)) { Fail "Node isn't at $Node (the web.config files expect it there)." }
Say "   Node $(& $Node -v)"
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail 'Git is not installed.' }
$modules = (Get-WebConfiguration -Filter 'system.webServer/globalModules/add').name
foreach ($m in 'httpPlatformHandler', 'RewriteModule') {
    if ($modules -notcontains $m) { Fail "IIS module $m is missing (HttpPlatformHandler / URL Rewrite)." }
}
Say '   HttpPlatformHandler and URL Rewrite are installed'
# preloadEnabled (the site starting by itself after a restart) needs Application Initialization.
if ($modules -notcontains 'ApplicationInitializationModule') {
    Say '   installing IIS Application Initialization (Web-AppInit)'
    Install-WindowsFeature Web-AppInit | Out-Null
    $modules = (Get-WebConfiguration -Filter 'system.webServer/globalModules/add').name
    if ($modules -notcontains 'ApplicationInitializationModule') { Fail 'Application Initialization could not be installed.' }
}
Say '   Application Initialization is installed'
if (-not (Test-Path "$Root\repo\.git")) { Fail "Clone the repo first: git clone https://github.com/samerc/translation-assistant $Root\repo" }

# --- 2. folders and the lock --------------------------------------------------------
Say "2. Folders and rights under $Root" Cyan
$folders = 'releases', 'config', 'backups\db', 'state', 'deploy-logs',
           'data\uploads', 'data\tmp', 'data\logs\api', 'data\logs\web'
foreach ($f in $folders) { New-Item -ItemType Directory -Force -Path "$Root\$f" | Out-Null }
# SYSTEM and Administrators only (by SID), for the whole tree; nothing for Users.
Set-Rights @($Root, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
Set-Rights @($Root, '/reset', '/T', '/C', '/Q')      # children: inherit the lock only
Say '   locked: SYSTEM and Administrators full, nothing for anyone else'

# --- 3. app pools ----------------------------------------------------------------------
Say '3. App pools' Cyan
foreach ($p in $WebPool, $ApiPool) {
    if (-not (Test-Path "IIS:\AppPools\$p")) { New-WebAppPool -Name $p | Out-Null; Say "   created $p" }
    $path = "IIS:\AppPools\$p"
    Set-ItemProperty $path -Name managedRuntimeVersion -Value ''
    Set-ItemProperty $path -Name startMode -Value 'AlwaysRunning'
    Set-ItemProperty $path -Name autoStart -Value $true
    Set-ItemProperty $path -Name processModel.identityType -Value 'ApplicationPoolIdentity'
    Set-ItemProperty $path -Name processModel.loadUserProfile -Value $true
    Set-ItemProperty $path -Name processModel.idleTimeout -Value ([TimeSpan]::Zero)
    Set-ItemProperty $path -Name recycling.periodicRestart.time -Value ([TimeSpan]::Zero)
    # One process at a time: the backend's daily jobs (08:00 reminders, 03:30/03:45/04:15 clean-ups) must not run twice.
    Set-ItemProperty $path -Name recycling.disallowOverlappingRotation -Value $true
    Say "   $p : No Managed Code, always running, no idle stop, no periodic recycle"
}
$web = "IIS AppPool\$WebPool"; $api = "IIS AppPool\$ApiPool"
Set-Rights @("$Root\releases", '/grant', "${web}:(OI)(CI)RX", "${api}:(OI)(CI)RX")
Set-Rights @("$Root\data\logs\web", '/grant', "${web}:(OI)(CI)M")
foreach ($d in 'data\uploads', 'data\tmp', 'data\logs\api') { Set-Rights @("$Root\$d", '/grant', "${api}:(OI)(CI)M") }
# Next.js writes its page cache inside its own build (.next): change rights there, per release.
Get-ChildItem "$Root\releases" -Directory | ForEach-Object {
    $next = Join-Path $_.FullName 'frontend\.next'
    if (Test-Path $next) { Set-Rights @($next, '/grant', "${web}:(OI)(CI)M") }
}
Say "   $WebPool : read releases, change data\logs\web"
Say "   $ApiPool : read releases, change data\uploads, data\tmp, data\logs\api"

# --- 6 (before the site, so the API can start). config\backend.env ---------------------
Say '4. Settings file' Cyan
$envFile = "$Root\config\backend.env"
if (-not (Test-Path $envFile)) {
    $bytes = New-Object byte[] 48
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $jwt = [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    @"
# Translation Assistant backend settings. Only Administrators and the API's app pool
# can read this file. Never copy it off the server or into git.
NODE_ENV=production
DB_HOST=127.0.0.1
DB_PORT=3306
DB_USERNAME=translation_user
# Paste the database password from Bitwarden after the = sign:
DB_PASSWORD=
DB_DATABASE=translation_assistant
# Never let the app change the schema on its own: migrations run on start-up.
DB_SYNCHRONIZE=false
# New for this server (made by server-setup.ps1): everyone signs in again.
JWT_SECRET=$jwt
CORS_ORIGIN=https://$HostName
APP_BASE_URL=https://$HostName
# The visitor's IP from CF-Connecting-IP, only for connections from Cloudflare.
TRUST_CLOUDFLARE=true
# Uploads (data\uploads) and temporary exports (data\tmp).
DATA_DIR=$Root\data
# Optional: SENTRY_DSN=, TURNSTILE_SITE_KEY=, TURNSTILE_SECRET_KEY=
"@ | Set-Content -Path $envFile -Encoding ascii
    $jwt = $null
    Say "   created $envFile with a new JWT_SECRET (not shown)" Green
    Say '   -> open it in Notepad as Administrator and paste DB_PASSWORD (from Bitwarden).' Yellow
} else {
    Say "   $envFile is already there (left as it is)"
}
Set-Rights @($envFile, '/inheritance:r', '/grant:r', '*S-1-5-18:F', '*S-1-5-32-544:F', "${api}:R")
Say "   rights: SYSTEM and Administrators full, $ApiPool read"

$buildEnv = "$Root\config\frontend-build.env"
if (-not (Test-Path $buildEnv)) {
    @"
# Frontend build settings (not secret; baked into the pages at build time).
# Read by server-update.ps1. NEXT_PUBLIC_API_URL is set by the script itself.
# NEXT_PUBLIC_LEGAL_OPERATOR=
# NEXT_PUBLIC_LEGAL_CONTACT=
# NEXT_PUBLIC_SENTRY_DSN=
"@ | Set-Content -Path $buildEnv -Encoding ascii
}

# --- placeholder until the first update ------------------------------------------------------
$current = "$Root\current"
if (-not (Test-Path $current)) {
    $ph = "$Root\releases\0-placeholder"
    foreach ($part in 'frontend', 'backend') {
        New-Item -ItemType Directory -Force -Path "$ph\$part" | Out-Null
        '<!doctype html><title>Translation Assistant</title><p>Being set up.</p>' | Set-Content "$ph\$part\index.html" -Encoding ascii
        '<?xml version="1.0" encoding="utf-8"?><configuration><system.webServer><defaultDocument enabled="true"><files><clear /><add value="index.html" /></files></defaultDocument></system.webServer></configuration>' |
            Set-Content "$ph\$part\web.config" -Encoding ascii
    }
    New-Item -ItemType Junction -Path $current -Target $ph | Out-Null
    Say "   $current -> placeholder (until the first update)"
}
# The pools read the live release through this link: rights on the release it points
# to, and on the link itself (/L; not fatal if Windows refuses it for a junction).
Set-Rights @($current, '/grant', "${web}:RX", "${api}:RX")
& icacls.exe $current /L /grant "${web}:RX" "${api}:RX" | Out-Null
if ($LASTEXITCODE) { Say '   note: rights on the link itself not set (the release has them)' Yellow }

# --- 4. the IIS site ---------------------------------------------------------------------
Say '5. IIS site' Cyan
if (-not (Get-Website -Name $Site)) {
    New-Website -Name $Site -PhysicalPath "$current\frontend" -ApplicationPool $WebPool -HostHeader $HostName -Port 80 | Out-Null
    Say "   created $Site (http $HostName)"
}
if (-not (Get-WebApplication -Site $Site -Name 'api')) {
    New-WebApplication -Site $Site -Name 'api' -PhysicalPath "$current\backend" -ApplicationPool $ApiPool | Out-Null
    Say '   created the application /api'
}
Set-ItemProperty "IIS:\Sites\$Site" -Name physicalPath -Value "$current\frontend"
Set-ItemProperty "IIS:\Sites\$Site" -Name applicationPool -Value $WebPool
Set-ItemProperty "IIS:\Sites\$Site" -Name serverAutoStart -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Filter "system.applicationHost/sites/site[@name='$Site']/application[@path='/']" -Name preloadEnabled -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Filter "system.applicationHost/sites/site[@name='$Site']/application[@path='/api']" -Name preloadEnabled -Value $true
Set-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Filter "system.applicationHost/sites/site[@name='$Site']/application[@path='/api']" -Name applicationPool -Value $ApiPool
$blank = Get-WebBinding -Name $Site | Where-Object { $_.bindingInformation -match ':$' }
if ($blank) { Say "   WARNING: a binding without a host name answers the bare IP: $($blank.bindingInformation)" Yellow }
Say "   $Site and /api: preloaded, starting with IIS"

# --- 5. allow the visitor-IP rule ---------------------------------------------------------------
$allowed = Get-WebConfiguration -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $Site -Filter 'system.webServer/rewrite/allowedServerVariables/add' | ForEach-Object { $_.name }
if ($allowed -notcontains 'HTTP_X_FORWARDED_FOR') {
    Add-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $Site -Filter 'system.webServer/rewrite/allowedServerVariables' -Name '.' -Value @{ name = 'HTTP_X_FORWARDED_FOR' }
}
Say '   URL Rewrite may set X-Forwarded-For on this site'

# --- 7. certificate ------------------------------------------------------------------------------
Say '6. Certificate' Cyan
$https = Get-WebBinding -Name $Site -Protocol https -ErrorAction SilentlyContinue
if ($https) { Say '   an https binding is already there' }
elseif ($SkipCertificate) { Say '   skipped (-SkipCertificate)' Yellow }
elseif (Test-Path 'C:\vps-admin\sites\vps_cf_origin.ps1') {
    & 'C:\vps-admin\sites\vps_cf_origin.ps1' -Site $Site -Hosts $HostName -UseExisting
} else { Say '   C:\vps-admin\sites\vps_cf_origin.ps1 not found: add the https binding with it later.' Yellow }

Say ''
Say 'Done. Next:' Green
Say "  1. Paste DB_PASSWORD into $envFile (Notepad as Administrator)."
Say "  2. Run the first update: powershell -NoProfile -ExecutionPolicy Bypass -File $Root\repo\deploy\server-update.ps1"
