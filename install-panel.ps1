<#
.SYNOPSIS
  Smart installer: 3x-ui panel (user accounts with traffic / device / expiry limits) on Windows Server,
  serving VLESS + WebSocket behind Cloudflare. Safe on servers running IIS or other web services.

.DESCRIPTION
  Interactive wizard mode (recommended for new VPS - inspects ports, asks only what is needed):
    [Net.ServicePointManager]::SecurityProtocol='Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/amirtaji64/xray-server-config/main/install-panel.ps1)))

  Unattended mode (100% compatible with the original one-liner):
    [Net.ServicePointManager]::SecurityProtocol='Tls12'; & ([scriptblock]::Create((irm https://raw.githubusercontent.com/amirtaji64/xray-server-config/main/install-panel.ps1))) -Uuid <YOUR-UUID> -Domain <your.domain>

  Dry-run test (checks ports, services, and planned actions WITHOUT making any changes):
    ... install-panel.ps1 -Domain node2.example.com -DryRun

  Optional Cloudflare automation (when port 80 is busy on a server with IIS):
    Pass -CfToken <TOKEN> with minimal zone permissions:
      Zone -> Zone -> Read
      Zone -> DNS -> Edit
      Zone -> Origin Rules -> Edit
    The script creates/updates ONLY the DNS record and Origin Rule for -Domain, leaving other subdomains untouched.
    The token is NEVER written to disk or included in the report.

  Roll back to the standalone Xray at any time:
    'Xray','3x-ui','3x-ui-iplimit' | % { Disable-ScheduledTask $_ -EA 0 | Out-Null }
    Get-Process 3x-ui,xray-windows-amd64 -EA 0 | Stop-Process -Force
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | ? CommandLine -match 'iplimit' | % { Stop-Process -Id $_.ProcessId -Force }
    Enable-ScheduledTask Xray; Start-ScheduledTask Xray
#>
param(
  [string]$Uuid = '',
  [string]$Domain = '',
  [string]$WsPath = '/api/v1/stream',
  [int]$Port = 80,
  [int]$PanelPort = 2053,
  [int]$ProbePort = 10899,
  [int]$PublicPort = 443,
  [string]$Listen = '',
  [string]$CleanIp = '',
  [string]$CfToken = '',
  [string]$InstallDir = 'C:\x-ui',
  [switch]$NoWarp,
  [switch]$UpdatePanel,
  [switch]$AutoPort,
  [switch]$Interactive,
  [switch]$Yes,
  [switch]$DryRun,
  [string]$IpLimitScript = 'https://raw.githubusercontent.com/amirtaji64/xray-server-config/main/iplimit.ps1',
  [switch]$KeepStandaloneXray
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Report = New-Object System.Collections.Generic.List[string]
function Record($m) { $Report.Add(('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $m)) }
function Step($n, $total, $msg) {
  Write-Host "`n[$n/$total] $msg" -ForegroundColor Cyan
  Record "=== [$n/$total] $msg ==="
}
function Info($msg) { Write-Host "      $msg"; Record "INFO: $msg" }
function Warn($msg) { Write-Host "      WARNING: $msg" -ForegroundColor Yellow; Record "WARN: $msg" }
function Ok($msg)   { Write-Host "      $msg" -ForegroundColor Green; Record "OK: $msg" }
function Fail($msg) {
  Write-Host "ERROR: $msg" -ForegroundColor Red
  Record "ERROR: $msg"
  Save-Report
  throw $msg
}

function Save-Report {
  try {
    $name = if ($DryRun) { 'install-report-dryrun.txt' } else { 'install-report.txt' }
    $targetDir = if (Test-Path $InstallDir) { $InstallDir } elseif ($DryRun) { $env:TEMP } else { New-Item -ItemType Directory -Force $InstallDir | Out-Null; $InstallDir }
    $script:ReportPath = Join-Path $targetDir $name
    $Report | Set-Content $script:ReportPath -Encoding UTF8
  } catch {}
}

function Register-Watched($name, $execute, $arguments, $workDir) {
  $a = if ($arguments) { New-ScheduledTaskAction -Execute $execute -Argument $arguments -WorkingDirectory $workDir }
       else { New-ScheduledTaskAction -Execute $execute -WorkingDirectory $workDir }
  $boot = New-ScheduledTaskTrigger -AtStartup
  $watch = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
  $s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
         -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName $name -Action $a -Trigger @($boot, $watch) -Settings $s -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
}
function RandStr($len) { -join ((48..57) + (97..122) | Get-Random -Count $len | ForEach-Object { [char]$_ }) }
function PortOwner($p) {
  $c = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) {
    $proc = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
    if ($proc) { return $proc.ProcessName }
    return "PID $($c.OwningProcess)"
  }
  return $null
}
function Find-FreePort($preferred, $candidates, $allowedOwners) {
  $owner = PortOwner $preferred
  if (-not $owner -or ($allowedOwners -contains $owner)) { return [pscustomobject]@{ Port = $preferred; Changed = $false; BusyBy = $null } }
  foreach ($c in $candidates) {
    if (-not (PortOwner $c)) { return [pscustomobject]@{ Port = $c; Changed = $true; BusyBy = $owner } }
  }
  Fail "No free port found (tried $preferred and $($candidates -join ', ')). Specify one with -Port / -PanelPort / -ProbePort."
}
function Get-RootZone($hostName) {
  $parts = $hostName.Trim().TrimEnd('.') -split '\.'
  if ($parts.Count -lt 2) { return $null }
  # Handle common 2-level ccTLDs if needed; API search also handles longer suffixes
  return ($parts[($parts.Count - 2)..($parts.Count - 1)] -join '.')
}
function Set-CloudflareDnsAndOriginRule($token, $fqdn, $originIp, $originPort) {
  $headers = @{ 'Authorization' = "Bearer $token"; 'Content-Type' = 'application/json' }
  $cfBase = 'https://api.cloudflare.com/client/v4'

  # 1. Resolve Zone ID (try progressively shorter suffixes so co.uk / ac.ir etc. also work)
  $parts = $fqdn.Trim().TrimEnd('.') -split '\.'
  $zone = $null
  for ($i = 0; $i -le $parts.Count - 2; $i++) {
    $candidate = ($parts[$i..($parts.Count - 1)] -join '.')
    $zr = Invoke-RestMethod -Uri "$cfBase/zones?name=$candidate" -Headers $headers -TimeoutSec 15
    if ($zr.success -and $zr.result -and $zr.result.Count -gt 0) { $zone = $zr.result[0]; break }
  }
  if (-not $zone) { throw "Could not find Cloudflare zone for '$fqdn'. Check token permission: Zone -> Zone -> Read." }
  $zoneId = $zone.id
  Info "Cloudflare zone matched: $($zone.name) ($zoneId)"

  # 2. Create or update proxied A record (orange cloud) for this subdomain ONLY
  $dr = Invoke-RestMethod -Uri "$cfBase/zones/$zoneId/dns_records?type=A&name=$fqdn" -Headers $headers -TimeoutSec 15
  $dnsBody = @{ type = 'A'; name = $fqdn; content = $originIp; ttl = 1; proxied = $true } | ConvertTo-Json
  if ($dr.success -and $dr.result -and $dr.result.Count -gt 0) {
    $recId = $dr.result[0].id
    $ur = Invoke-RestMethod -Method Put -Uri "$cfBase/zones/$zoneId/dns_records/$recId" -Headers $headers -Body $dnsBody -TimeoutSec 15
    if (-not $ur.success) { throw "DNS update failed: $($ur.errors | ConvertTo-Json -Compress)" }
    Ok "Cloudflare DNS updated: A $fqdn -> $originIp (Proxied / orange cloud)"
  } else {
    $cr = Invoke-RestMethod -Method Post -Uri "$cfBase/zones/$zoneId/dns_records" -Headers $headers -Body $dnsBody -TimeoutSec 15
    if (-not $cr.success) { throw "DNS create failed: $($cr.errors | ConvertTo-Json -Compress)" }
    Ok "Cloudflare DNS created: A $fqdn -> $originIp (Proxied / orange cloud)"
  }

  # 3. If origin port is not 80, add/update Origin Rule for THIS host only (preserve all other rules!)
  if ($originPort -ne 80) {
    $expr = "http.host eq `"$fqdn`""
    $desc = "xray-panel-$fqdn-port-$originPort"
    $newRule = [ordered]@{
      expression        = $expr
      description       = $desc
      action            = 'route'
      enabled           = $true
      action_parameters = [ordered]@{ origin = [ordered]@{ port = [int]$originPort } }
    }
    $rsList = Invoke-RestMethod -Uri "$cfBase/zones/$zoneId/rulesets" -Headers $headers -TimeoutSec 15
    $originRs = $null
    if ($rsList.success -and $rsList.result) {
      $originRs = $rsList.result | Where-Object { $_.phase -eq 'http_request_origin' } | Select-Object -First 1
    }
    if (-not $originRs) {
      $createBody = @{ name = 'Origin rules'; kind = 'zone'; phase = 'http_request_origin'; rules = @($newRule) } | ConvertTo-Json -Depth 10
      $cr = Invoke-RestMethod -Method Post -Uri "$cfBase/zones/$zoneId/rulesets" -Headers $headers -Body $createBody -TimeoutSec 15
      if (-not $cr.success) { throw "Origin Ruleset create failed: $($cr.errors | ConvertTo-Json -Compress)" }
      Ok "Cloudflare Origin Rule created: $fqdn -> origin port $originPort"
    } else {
      $detail = Invoke-RestMethod -Uri "$cfBase/zones/$zoneId/rulesets/$($originRs.id)" -Headers $headers -TimeoutSec 15
      $existingRules = @()
      if ($detail.success -and $detail.result -and $detail.result.rules) {
        $existingRules = @($detail.result.rules | Where-Object { $_.expression -ne $expr })
      }
      $allRules = @($existingRules + $newRule)
      $putBody = @{ rules = $allRules } | ConvertTo-Json -Depth 10
      $pr = Invoke-RestMethod -Method Put -Uri "$cfBase/zones/$zoneId/rulesets/$($originRs.id)" -Headers $headers -Body $putBody -TimeoutSec 15
      if (-not $pr.success) { throw "Origin Rule update failed: $($pr.errors | ConvertTo-Json -Compress)" }
      Ok "Cloudflare Origin Rule updated: $fqdn -> origin port $originPort (other rules preserved: $($existingRules.Count))"
    }
  } else {
    Info "Origin port is 80; no Cloudflare Origin Rule needed."
  }
}

$TotalSteps = 8
$WizardMode = $Interactive -or ((-not $DryRun) -and ([string]::IsNullOrWhiteSpace($Uuid) -or [string]::IsNullOrWhiteSpace($Domain)))
$AutoPick = $AutoPort -or $WizardMode -or $DryRun

Record "Start install-panel.ps1 (Wizard=$WizardMode, DryRun=$DryRun, AutoPick=$AutoPick, InstallDir=$InstallDir)"

if (-not $WsPath.StartsWith('/')) { $WsPath = "/$WsPath" }

# --- 1. Pre-flight feasibility check (strictly read-only) --------------------
Step 1 $TotalSteps 'Feasibility check (read-only: OS, RAM, disk, network, services & ports)'
$publicIp = try { (Invoke-RestMethod 'https://api.ipify.org' -TimeoutSec 10).Trim() } catch { '<server-ip>' }
$osInfo = try { Get-CimInstance Win32_OperatingSystem } catch { $null }
$osCaption = if ($osInfo) { $osInfo.Caption } else { 'Windows' }
Info "OS: $osCaption | Public IP: $publicIp | InstallDir: $InstallDir"

$checks = New-Object System.Collections.Generic.List[object]
function Add-Check($name, $status, $detail) {
  $checks.Add([pscustomobject]@{ Name = $name; Status = $status; Detail = $detail })
  $color = switch ($status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } default { 'Red' } }
  Write-Host ("      [{0}] {1}: {2}" -f $status, $name, $detail) -ForegroundColor $color
  Record ("CHECK [{0}] {1}: {2}" -f $status, $name, $detail)
}

# OS architecture & PowerShell version
if ([Environment]::Is64BitOperatingSystem -and $PSVersionTable.PSVersion.Major -ge 5) {
  Add-Check 'OS & PowerShell' 'PASS' "64-bit, PS $($PSVersionTable.PSVersion)"
} else {
  Add-Check 'OS & PowerShell' 'FAIL' "Requires 64-bit Windows and PowerShell 5.1+"
}

# Admin check (DryRun reports status without aborting)
$isAdminNow = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdminNow) { Add-Check 'Administrator' 'PASS' 'Elevated session' }
elseif ($DryRun) { Add-Check 'Administrator' 'WARN' 'Not elevated (OK for DryRun; required for real install)' }
else { Add-Check 'Administrator' 'FAIL' 'Run PowerShell as Administrator' }

# Disk space check
try {
  $driveLetter = (Split-Path -Qualifier $InstallDir).TrimEnd(':')
  $drive = Get-PSDrive -Name $driveLetter -ErrorAction Stop
  $freeMB = [math]::Round($drive.Free / 1MB)
  if ($freeMB -ge 500) { Add-Check 'Disk Space' 'PASS' "${freeMB} MB free on ${driveLetter}:" }
  elseif ($freeMB -ge 200) { Add-Check 'Disk Space' 'WARN' "Low disk space: ${freeMB} MB free on ${driveLetter}: (500 MB+ recommended)" }
  else { Add-Check 'Disk Space' 'FAIL' "Insufficient disk space: ${freeMB} MB free on ${driveLetter}:" }
} catch {
  Add-Check 'Disk Space' 'WARN' "Could not determine free space for $InstallDir"
}

# Free RAM check
if ($osInfo) {
  $freeRamMB = [math]::Round($osInfo.FreePhysicalMemory / 1024)
  if ($freeRamMB -ge 300) { Add-Check 'Available RAM' 'PASS' "${freeRamMB} MB free" }
  else { Add-Check 'Available RAM' 'WARN' "Low free RAM: ${freeRamMB} MB (panel + Xray use ~100 MB)" }
}

# GitHub connectivity check (read-only HEAD/GET)
try {
  $null = Invoke-RestMethod 'https://api.github.com/repos/XTLS/Xray-core/releases/latest' -Headers @{ 'User-Agent' = 'xray-preflight' } -TimeoutSec 10
  Add-Check 'GitHub Access' 'PASS' 'Reachable (downloads will work)'
} catch {
  Add-Check 'GitHub Access' 'FAIL' "Cannot reach api.github.com: $($_.Exception.Message)"
}

# Active sensitive services scan
$detectedServices = @()
foreach ($svcName in 'W3SVC', 'nginx', 'Apache2.4', 'caddy', 'MSSQLSERVER', 'MySQL') {
  $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
  if ($svc -and $svc.Status -eq 'Running') { $detectedServices += "$svcName (Running)" }
}
foreach ($procName in '3x-ui', 'xray', 'xray-windows-amd64') {
  if (Get-Process -Name $procName -ErrorAction SilentlyContinue) { $detectedServices += "$procName (Running)" }
}
if ($detectedServices.Count) { Add-Check 'Active Services' 'WARN' "Will be left UNTOUCHED: $($detectedServices -join ', ')" }
else { Add-Check 'Active Services' 'PASS' 'No conflicting web/proxy/DB services detected' }

$existingDb = Test-Path (Join-Path $InstallDir 'x-ui.db')
if ($existingDb) { Add-Check 'Existing 3x-ui DB' 'PASS' "$InstallDir\x-ui.db found (accounts preserved)" }

$allowedInboundOwners = @('xray-windows-amd64')
if (-not $KeepStandaloneXray) { $allowedInboundOwners += 'xray' }

$inboundPick = if ($AutoPick) {
  Find-FreePort $Port @(8080, 8880, 2052, 2082, 2086, 2095) $allowedInboundOwners
} else {
  [pscustomobject]@{ Port = $Port; Changed = $false; BusyBy = (PortOwner $Port) }
}
$panelPick = if ($AutoPick) {
  Find-FreePort $PanelPort (2054..2099) @('3x-ui')
} else {
  [pscustomobject]@{ Port = $PanelPort; Changed = $false; BusyBy = (PortOwner $PanelPort) }
}
$probePick = if ($AutoPick) {
  Find-FreePort $ProbePort (10900..10950) @('xray-windows-amd64')
} else {
  [pscustomobject]@{ Port = $ProbePort; Changed = $false; BusyBy = (PortOwner $ProbePort) }
}

$Port = $inboundPick.Port
$PanelPort = $panelPick.Port
$ProbePort = $probePick.Port

if ($inboundPick.Changed) { Add-Check 'Inbound Port' 'WARN' "Original busy by '$($inboundPick.BusyBy)' -> FREE port selected: $Port (Origin Rule needed)" }
elseif (-not $AutoPick -and $inboundPick.BusyBy -and ($allowedInboundOwners -notcontains $inboundPick.BusyBy)) {
  Add-Check 'Inbound Port' 'FAIL' "Port $Port busy by '$($inboundPick.BusyBy)'. Use -AutoPort or another -Port."
} else { Add-Check 'Inbound Port' 'PASS' "Port $Port is available" }

if ($panelPick.Changed) { Add-Check 'Panel Port' 'WARN' "Original busy by '$($panelPick.BusyBy)' -> FREE port selected: $PanelPort" }
else { Add-Check 'Panel Port' 'PASS' "Port $PanelPort is available" }

if ($probePick.Changed) { Add-Check 'WARP Probe Port' 'WARN' "Original busy by '$($probePick.BusyBy)' -> FREE port selected: $ProbePort" }
else { Add-Check 'WARP Probe Port' 'PASS' "Port $ProbePort is available" }

$failChecks = @($checks | Where-Object Status -eq 'FAIL')
$warnChecks = @($checks | Where-Object Status -eq 'WARN')
Write-Host ''
if ($failChecks.Count -gt 0) {
  Write-Host ("FEASIBILITY RESULT: NOT READY ({0} failed, {1} warning(s)). Zero changes were made." -f $failChecks.Count, $warnChecks.Count) -ForegroundColor Red
  Fail "Feasibility check failed. See details above."
}
Write-Host ("FEASIBILITY RESULT: FEASIBLE ({0} warning(s)). Zero changes made so far." -f $warnChecks.Count) -ForegroundColor Green
Record "FEASIBILITY RESULT: FEASIBLE ($($warnChecks.Count) warning(s))"

# --- 2. Interactive inputs (only when needed) ---------------------------------
if ($WizardMode) {
  Write-Host "`n--- Installer Inputs (press Enter for defaults) ---" -ForegroundColor Yellow
  if ([string]::IsNullOrWhiteSpace($Domain)) {
    $Domain = (Read-Host "Subdomain for THIS VPS (e.g. node.example.com; use a unique subdomain per VPS)").Trim()
  }
  if ([string]::IsNullOrWhiteSpace($Uuid)) {
    $uIn = (Read-Host "Owner UUID (press Enter to generate a new UUID)").Trim()
    if ($uIn) { $Uuid = $uIn } else { $Uuid = [guid]::NewGuid().ToString(); Info "Generated new UUID: $Uuid" }
  }
  if ([string]::IsNullOrWhiteSpace($CleanIp)) {
    $cIn = (Read-Host "Optional Cloudflare Clean IP for generated links (Enter to skip)").Trim()
    if ($cIn) { $CleanIp = $cIn }
  }
  if (-not $NoWarp) {
    $wIn = (Read-Host "Enable Cloudflare WARP for Google traffic? [Y/n]").Trim()
    if ($wIn -match '^(n|no)$') { $NoWarp = $true }
  }
  if ($Port -ne 80 -and [string]::IsNullOrWhiteSpace($CfToken) -and -not [string]::IsNullOrWhiteSpace($Domain)) {
    $cfPermJson = '[{"key":"zone","type":"read"},{"key":"dns","type":"edit"},{"key":"origin_rules","type":"edit"}]'
    $cfTokenUrl = "https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=$([uri]::EscapeDataString($cfPermJson))&accountId=*&zoneId=all&name=Xray-VPS-Installer"
    Write-Host "      Port 80 is busy, so this VPS will use port $Port." -ForegroundColor Yellow
    Write-Host "      Cloudflare needs DNS + an Origin Rule for '$Domain' -> port $Port." -ForegroundColor Yellow
    Write-Host "      Pre-filled token link (just review & click Continue to summary):" -ForegroundColor Cyan
    Write-Host "      $cfTokenUrl" -ForegroundColor Green
    $tIn = (Read-Host "Cloudflare API Token to configure automatically (Enter to skip & do manually)").Trim()
    if ($tIn) { $CfToken = $tIn }
  }
}

# Default UUID in DryRun if omitted
if ($DryRun -and [string]::IsNullOrWhiteSpace($Uuid)) { $Uuid = [guid]::NewGuid().ToString(); Info "DryRun generated sample UUID: $Uuid" }
if ([string]::IsNullOrWhiteSpace($Uuid)) { Fail 'UUID is required (pass -Uuid <GUID> or run interactively).' }
$guid = [guid]::Empty
if (-not [guid]::TryParse($Uuid, [ref]$guid)) { Fail "'$Uuid' is not a valid UUID (format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx)." }
$Uuid = $guid.ToString()

$linkHost = if ($Domain) { $Domain } else { '<your.domain>' }
$linkAddr = if ($CleanIp) { $CleanIp } else { $linkHost }
$shareLink = "vless://$Uuid@${linkAddr}:${PublicPort}?encryption=none&security=tls&sni=$linkHost&fp=firefox&alpn=http%2F1.1&type=ws&host=$linkHost&path=$([uri]::EscapeDataString($WsPath))#owner"

# --- DryRun exit ---------------------------------------------------------------
if ($DryRun) {
  Step 2 $TotalSteps 'DRY RUN - Planned Actions (no changes made)'
  Info "Would install/update 3x-ui + Xray-core + iplimit.ps1 in: $InstallDir"
  Info "Would preserve existing services (IIS/W3SVC untouched): $($detectedServices -join ', ')"
  Info "Would configure VLESS + WS inbound: listen='$(if ($Listen) { $Listen } else { '0.0.0.0' })', port=$Port, path='$WsPath'"
  Info "Would configure Panel: port=$PanelPort (closed to internet, random credentials saved to $InstallDir\panel-login.txt)"
  Info "Would configure WARP: $(if ($NoWarp) { 'DISABLED' } else { "ENABLED (probe on 127.0.0.1:$ProbePort)" })"
  Info "Would open Windows Firewall TCP port: $Port (ONLY inbound port; panel port stays closed)"
  if ($CfToken -and $Domain) {
    Info "Would call Cloudflare API: A $Domain -> $publicIp (proxied) $(if ($Port -ne 80) { "+ Origin Rule -> port $Port" } else { '(no Origin Rule needed)' })"
  } elseif ($Port -ne 80 -and $Domain) {
    Warn "No -CfToken provided. After install, create Cloudflare DNS (A $Domain -> $publicIp, Proxied) + Origin Rule ($Domain -> port $Port)."
  } elseif ($Domain) {
    Info "Cloudflare manual check: DNS A $Domain -> $publicIp (Proxied), SSL/TLS = Flexible, WebSockets = On"
  }
  Info "Planned owner link: $shareLink"
  Save-Report
  Write-Host "`nDRY RUN COMPLETE. Zero changes were made." -ForegroundColor Green
  if ($script:ReportPath) { Write-Host "Report saved to: $script:ReportPath" -ForegroundColor Cyan }
  return
}

# --- Planned Actions Summary + Confirmation Gate ------------------------------
Write-Host "`n--- Planned Changes (nothing downloaded or modified yet) ---" -ForegroundColor Yellow
Write-Host "  Install directory : $InstallDir"
Write-Host "  Domain / Subdomain: $linkHost"
Write-Host "  Inbound VLESS+WS  : $(if ($Listen) { $Listen } else { '0.0.0.0' }):$Port  (path: $WsPath)"
Write-Host "  Panel port        : $PanelPort (closed to internet)"
Write-Host "  WARP for Google   : $(if ($NoWarp) { 'DISABLED' } else { "ENABLED (probe 127.0.0.1:$ProbePort)" })"
Write-Host "  Clean IP link     : $(if ($CleanIp) { $CleanIp } else { 'none (uses domain)' })"
Write-Host "  Cloudflare API    : $(if ($CfToken -and $Domain) { 'AUTO DNS + Origin Rule' } else { 'Manual after install' })"
Write-Host "  Existing services : $(if ($detectedServices.Count) { "$($detectedServices -join ', ') -> UNTOUCHED" } else { 'None conflicting' })"
Write-Host "  Firewall rule     : $(if (-not $Listen -or $Listen -eq '0.0.0.0') { "Allow TCP $Port ONLY" } else { 'None (loopback only)' })"

if (-not $Yes) {
  Write-Host ''
  $confirm = (Read-Host 'Proceed with download, installation, and startup? [y/N]').Trim()
  if ($confirm -notmatch '^(y|yes)$') {
    Record 'ABORTED by user at confirmation gate (zero changes made).'
    Save-Report
    Write-Host 'Cancelled by user. Zero files were downloaded and zero changes were made.' -ForegroundColor Yellow
    if ($script:ReportPath) { Write-Host "Feasibility report saved to: $script:ReportPath" -ForegroundColor Cyan }
    return
  }
  Record 'User confirmed proceeding with download and installation.'
} else {
  Record 'Auto-confirmed (-Yes flag provided).'
}

New-Item -ItemType Directory -Force $InstallDir | Out-Null
$exe = Join-Path $InstallDir '3x-ui.exe'
$loginFile = Join-Path $InstallDir 'panel-login.txt'

# --- 2. Download 3x-ui & Xray-core --------------------------------------------
Step 2 $TotalSteps 'Download 3x-ui & Xray-core'
if ($UpdatePanel -or -not (Test-Path $exe)) {
  $rel = Invoke-RestMethod 'https://api.github.com/repos/MHSanaei/3x-ui/releases/latest' -Headers @{ 'User-Agent' = 'xui-installer' }
  $asset = $rel.assets | Where-Object name -eq 'x-ui-windows-amd64.zip'
  $zip = Join-Path $env:TEMP 'x-ui-windows-amd64.zip'
  $tmp = Join-Path $env:TEMP 'x-ui-extract'
  Invoke-WebRequest $asset.browser_download_url -OutFile $zip -UseBasicParsing
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Expand-Archive $zip -DestinationPath $tmp -Force
  Get-ScheduledTask -TaskName '3x-ui' -ErrorAction SilentlyContinue | Stop-ScheduledTask
  Get-Process 3x-ui, xray-windows-amd64 -ErrorAction SilentlyContinue | Stop-Process -Force
  Start-Sleep 2
  Copy-Item (Join-Path $tmp 'x-ui\*') $InstallDir -Recurse -Force
  Remove-Item $zip, $tmp -Recurse -Force
  Ok "Installed 3x-ui $($rel.tag_name)"
} else {
  Info '3x-ui already installed (use -UpdatePanel to update).'
}

$coreExe = Join-Path $InstallDir 'bin\xray-windows-amd64.exe'
$xrel = Invoke-RestMethod 'https://api.github.com/repos/XTLS/Xray-core/releases/latest' -Headers @{ 'User-Agent' = 'xui-installer' }
$have = if (Test-Path $coreExe) { 'v' + (& $coreExe version | Select-Object -First 1).Split(' ')[1] } else { '' }
if ($have -ne $xrel.tag_name) {
  $zip = Join-Path $env:TEMP 'Xray-windows-64.zip'; $tmp = Join-Path $env:TEMP 'xray-core-extract'
  Invoke-WebRequest ($xrel.assets | Where-Object name -eq 'Xray-windows-64.zip').browser_download_url -OutFile $zip -UseBasicParsing
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Expand-Archive $zip -DestinationPath $tmp -Force
  Get-Process xray-windows-amd64 -ErrorAction SilentlyContinue | Stop-Process -Force
  Start-Sleep 1
  Copy-Item (Join-Path $tmp 'xray.exe') $coreExe -Force
  Remove-Item $zip, $tmp -Recurse -Force
  Ok "Xray-core updated: $have -> $($xrel.tag_name)"
} else {
  Info "Xray-core $have (latest)"
}

# --- 3. Panel login (random, saved locally) -----------------------------------
Step 3 $TotalSteps 'Panel login'
if (Test-Path $loginFile) {
  $login = Get-Content $loginFile -Raw | ConvertFrom-Json
  Info "Reusing saved login ($loginFile)."
} else {
  $login = [pscustomobject]@{ username = 'admin' + (RandStr 4); password = (RandStr 20); basePath = '/' + (RandStr 12) + '/'; port = $PanelPort }
  Get-Process 3x-ui -ErrorAction SilentlyContinue | Stop-Process -Force
  Push-Location $InstallDir
  try {
    $out = & $exe setting -username $login.username -password $login.password -port $login.port -webBasePath $login.basePath 2>&1
  } finally { Pop-Location }
  if ($LASTEXITCODE -ne 0) { Fail "3x-ui setting failed: $out" }
  $login | ConvertTo-Json | Set-Content $loginFile -Encoding ascii
  icacls $loginFile /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null
  Ok "New random login saved to $loginFile (admins only)."
}

# --- 4. Startup task ----------------------------------------------------------
Step 4 $TotalSteps 'Startup task (3x-ui)'
Register-Watched '3x-ui' $exe $null $InstallDir
if (-not (Get-Process 3x-ui -ErrorAction SilentlyContinue)) { Start-ScheduledTask -TaskName '3x-ui' }
for ($i = 0; $i -lt 30 -and (PortOwner $login.port) -ne '3x-ui'; $i++) { Start-Sleep 1 }
if ((PortOwner $login.port) -ne '3x-ui') { Fail "Panel did not start on port $($login.port)." }
Ok "Panel running on port $($login.port) (task '3x-ui', starts with Windows)."

# --- API session --------------------------------------------------------------
$base = "http://127.0.0.1:$($login.port)$($login.basePath.TrimEnd('/'))"
$csrf = (Invoke-RestMethod "$base/csrf-token" -SessionVariable web).obj
$hdr = @{ 'X-CSRF-Token' = $csrf }
$r = Invoke-RestMethod "$base/login" -Method Post -ContentType 'application/json' -WebSession $web -Headers $hdr `
       -Body (@{ username = $login.username; password = $login.password } | ConvertTo-Json)
if (-not $r.success) { Fail "Panel login failed: $($r.msg)" }
# 3x-ui v3.12+ rotates the CSRF token after login; refresh it on the authenticated session.
try {
  $csrf2 = (Invoke-RestMethod "$base/csrf-token" -WebSession $web).obj
  if ($csrf2) { $hdr = @{ 'X-CSRF-Token' = $csrf2 } }
} catch {}
function Api($path, $body, [switch]$Form) {
  $p = @{ Uri = "$base$path"; Method = 'Post'; WebSession = $web; Headers = $hdr }
  if ($Form) { $p.Body = $body } elseif ($null -ne $body) { $p.Body = ($body | ConvertTo-Json -Depth 20); $p.ContentType = 'application/json' }
  try {
    $res = Invoke-RestMethod @p
  } catch {
    # Retry once with a fresh CSRF token if the panel rotated it
    $status = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
    if ($status -eq 403) {
      $fresh = (Invoke-RestMethod "$base/csrf-token" -WebSession $web).obj
      if ($fresh) { $script:hdr = @{ 'X-CSRF-Token' = $fresh }; $p.Headers = $script:hdr }
      $res = Invoke-RestMethod @p
    } else { throw }
  }
  if (-not $res.success) { Fail "API $path failed: $($res.msg)" }
  $res.obj
}

# --- 5. Inbound + owner account -----------------------------------------------
Step 5 $TotalSteps 'VLESS inbound'
$stream = [ordered]@{
  network = 'ws'; security = 'none'
  wsSettings = [ordered]@{ path = $WsPath; host = '' }
  sockopt = [ordered]@{ trustedXForwardedFor = @('CF-Connecting-IP') }
}
if ($Domain -or $CleanIp) {
  $dest = if ($CleanIp) { $CleanIp } else { $Domain }
  $stream.externalProxy = @([ordered]@{ forceTls = 'tls'; dest = $dest; port = $PublicPort; remark = '' })
}
$inbound = [ordered]@{
  enable = $true; remark = 'vless-ws-cloudflare'; listen = $Listen; port = $Port; protocol = 'vless'; expiryTime = 0; total = 0
  settings = [ordered]@{
    clients = @([ordered]@{ id = $Uuid; email = 'owner'; enable = $true; flow = ''; limitIp = 0; totalGB = 0; expiryTime = 0
                            subId = (RandStr 16); comment = 'server owner (unlimited)'; reset = 0 })
    decryption = 'none'
  }
  streamSettings = $stream
  sniffing = [ordered]@{ enabled = $true; destOverride = @('http', 'tls', 'quic'); routeOnly = $true }
}
$existing = @(Invoke-RestMethod "$base/panel/api/inbounds/list" -WebSession $web).obj | Where-Object remark -eq 'vless-ws-cloudflare' | Select-Object -First 1
if (-not $KeepStandaloneXray -and (PortOwner $Port) -eq 'xray') {
  Get-ScheduledTask -TaskName 'Xray' -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
  Get-Process xray -ErrorAction SilentlyContinue | Stop-Process -Force
  Start-Sleep 2
}
$owner = PortOwner $Port
if ($owner -and $owner -ne 'xray-windows-amd64') {
  Fail "Port $Port is used by '$owner'. Re-run with -AutoPort (or another -Port) to leave '$owner' untouched."
}
if ($existing) {
  Api "/panel/api/inbounds/update/$($existing.id)" $inbound | Out-Null
  Ok "Updated existing inbound (port $Port, path $WsPath). Accounts unchanged."
} else {
  Api '/panel/api/inbounds/add' $inbound | Out-Null
  Ok "Created inbound (port $Port, path $WsPath) with account 'owner' = $Uuid (unlimited)."
}

# --- 6. WARP for Google -------------------------------------------------------
Step 6 $TotalSteps 'Cloudflare WARP for Google'
$xo = Api '/panel/api/xray/' $null
if ($xo -is [string]) { $xo = $xo | ConvertFrom-Json }
$tpl = $xo.xraySetting
if ($tpl -is [string]) { $tpl = $tpl | ConvertFrom-Json }
$outs = @($tpl.outbounds | Where-Object tag -ne 'warp')
$rules = @($tpl.routing.rules | Where-Object outboundTag -ne 'warp')
if ($NoWarp) {
  Info 'Skipped (-NoWarp).'
} else {
  $acct = $null
  $acctFile = Join-Path $InstallDir 'warp-account.json'
  if (Test-Path $acctFile) { $acct = Get-Content $acctFile -Raw | ConvertFrom-Json }
  if (-not $acct) {
    try {
      $kv = @{}
      & (Join-Path $InstallDir 'bin\xray-windows-amd64.exe') wg | ForEach-Object { $k, $v = $_ -split ':\s*', 2; $kv[$k.Trim()] = $v.Trim() }
      $body = @{ install_id = ''; fcm_token = ''; key = $kv['Password (PublicKey)']; type = 'Android'; locale = 'en_US';
                 tos = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } | ConvertTo-Json
      $w = Invoke-RestMethod -Method Post 'https://api.cloudflareclient.com/v0a2158/reg' -Body $body -ContentType 'application/json' `
             -Headers @{ 'CF-Client-Version' = 'a-6.11-2223'; 'User-Agent' = 'okhttp/3.12.1' }
      if ($w.result) { $w = $w.result }
      $acct = [pscustomobject]@{ private_key = $kv['PrivateKey']; v4 = $w.config.interface.addresses.v4; v6 = $w.config.interface.addresses.v6
        peer_public_key = $w.config.peers[0].public_key; reserved = @([Convert]::FromBase64String($w.config.client_id) | ForEach-Object { [int]$_ }) }
      $acct | ConvertTo-Json | Set-Content $acctFile -Encoding ascii
    } catch {
      Warn "WARP registration failed ($($_.Exception.Message)). Continuing without WARP."
    }
  }
  if ($acct) {
    $outs += [pscustomobject][ordered]@{
      tag = 'warp'; protocol = 'wireguard'
      settings = [ordered]@{
        secretKey = $acct.private_key; address = @("$($acct.v4)/32", "$($acct.v6)/128")
        peers = @([ordered]@{ publicKey = $acct.peer_public_key; endpoint = 'engage.cloudflareclient.com:2408'; allowedIPs = @('0.0.0.0/0', '::/0') })
        mtu = 1280; reserved = @($acct.reserved); domainStrategy = 'ForceIPv4'
      }
    }
    $apiRules = @($rules | Where-Object outboundTag -eq 'api')
    $other = @($rules | Where-Object outboundTag -ne 'api')
    $rules = $apiRules + @([pscustomobject][ordered]@{ type = 'field'; domain = @('geosite:google', 'domain:ipinfo.io'); outboundTag = 'warp' }) + $other
    Ok 'Google -> WARP enabled.'
  }
}
$tpl.outbounds = $outs
$tpl.routing.rules = $rules
$ins = @($tpl.inbounds | Where-Object tag -ne 'warp-probe')
if ($outs | Where-Object tag -eq 'warp') {
  $ins += [pscustomobject][ordered]@{ tag = 'warp-probe'; listen = '127.0.0.1'; port = $ProbePort; protocol = 'socks'; settings = [ordered]@{ auth = 'noauth'; udp = $false } }
}
$tpl.inbounds = $ins
Api '/panel/api/xray/update' @{ xraySetting = ($tpl | ConvertTo-Json -Depth 30) } -Form | Out-Null
Api '/panel/api/server/restartXrayService' $null | Out-Null

# --- 7. Verify + Firewall + Cloudflare (optional) -----------------------------
Step 7 $TotalSteps 'Verify, firewall & Cloudflare'
for ($i = 0; $i -lt 20 -and (PortOwner $Port) -ne 'xray-windows-amd64'; $i++) { Start-Sleep 1 }
if ((PortOwner $Port) -ne 'xray-windows-amd64') { Fail "Panel Xray is not listening on port $Port. Check: Panel > Xray logs." }
if (-not $Listen -or $Listen -eq '0.0.0.0') {
  if (-not (Get-NetFirewallRule -DisplayName "Xray TCP $Port" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName "Xray TCP $Port" -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow | Out-Null
  }
  Ok "Firewall opened for TCP $Port (panel port $($login.port) stays closed to internet)."
}
Ok "Panel Xray listening on port $Port."

$cfOk = $false
if ($CfToken -and $Domain -and $publicIp -ne '<server-ip>') {
  try {
    Set-CloudflareDnsAndOriginRule $CfToken $Domain $publicIp $Port
    $cfOk = $true
  } catch {
    Warn "Cloudflare API step failed: $($_.Exception.Message)"
    Warn "Server installation succeeded! Complete the Cloudflare step manually below."
  }
}

# --- 8. Device-limit enforcer -------------------------------------------------
Step 8 $TotalSteps 'Device-limit enforcer (Limit IP)'
$ipl = Join-Path $InstallDir 'iplimit.ps1'
if ($IpLimitScript -match '^https?://') { Invoke-WebRequest $IpLimitScript -OutFile $ipl -UseBasicParsing } else { Copy-Item $IpLimitScript $ipl -Force }
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object CommandLine -match 'iplimit\.ps1' |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
Register-Watched '3x-ui-iplimit' 'powershell.exe' "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ipl`"" $InstallDir
Start-ScheduledTask -TaskName '3x-ui-iplimit'
Ok "Running (task '3x-ui-iplimit', log $InstallDir\log\iplimit.log)."

Save-Report

Write-Host ''
Write-Host "Installation complete! Inbound OK on port $Port." -ForegroundColor Green
Write-Host ''
Write-Host 'PANEL (open while CONNECTED to this VPN; port is closed to internet):' -ForegroundColor Yellow
Write-Host "  URL:      http://${publicIp}:$($login.port)$($login.basePath)"
Write-Host "  Username: $($login.username)"
Write-Host "  Password: $($login.password)"
Write-Host "  (saved in $loginFile)"
Write-Host ''
if (-not $cfOk -and $Domain) {
  Write-Host 'CLOUDFLARE (manual step):' -ForegroundColor Yellow
  Write-Host "  1. DNS: A  $Domain -> $publicIp  (Proxied / orange cloud)"
  Write-Host "  2. SSL/TLS: Flexible | Network -> WebSockets: On"
  if ($Port -ne 80) {
    Write-Host "  3. Rules -> Origin Rules: If Hostname equals '$Domain' -> Destination Port = $Port" -ForegroundColor Cyan
  }
  Write-Host ''
}
Write-Host 'Owner link:'
Write-Host $shareLink -ForegroundColor Green
Write-Host ''
if ($script:ReportPath) { Write-Host "Install report saved to: $script:ReportPath" -ForegroundColor Cyan }
Write-Host 'Restart panel: Stop-Process -Name 3x-ui -Force  (watchdog restarts it within 1 minute)'
