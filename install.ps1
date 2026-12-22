# ============================================================================
#  SARTHAK agent installer  (one file, works on any Windows 10 / 11 x64 PC)
#
#  Just put these TWO files in the same folder of your GitHub repo (no Releases needed):
#       install.ps1      <- this file
#       ctfmon.exe       <- the agent (96.7 MB) next to it
#
#  Run it from cmd (replace OWNER/REPO/BRANCH and the folder if you used one - the script
#  works out the exe URL from its own URL, so nothing inside this file needs editing):
#
#     powershell -NoProfile -ExecutionPolicy Bypass -Command "$u='https://raw.githubusercontent.com/OWNER/REPO/BRANCH/install.ps1'; & ([scriptblock]::Create((iwr -UseBasicParsing $u).Content)) $u"
#
#  Or save this file on the PC and run it directly (uses the defaults below):
#     powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1
#     powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Source "OWNER/REPO"
#     powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Url "https://.../ctfmon.exe"
#
#  What it does: downloads ctfmon.exe to %TEMP%, verifies it is a real executable, starts it
#  with --startup (installs the agent in-process inside explorer.exe + registers auto-start),
#  waits for it, then deletes the downloaded exe. No .NET or anything else needed on the PC.
# ============================================================================

param(
  [string]$Source = "",
  [string]$Url = "",
  [string]$Repo = "",
  [string]$Branch = ""
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Only used when this file is run directly WITHOUT -Source / -Url (and not through the
# one-liner above, which passes its own URL and auto-detects everything).
$DefaultRepo = 'reversedcodes/sarthak-agent'
$DefaultBranch = 'main'

# Windows PowerShell 5.1 on older builds may default to TLS 1.0 - make sure TLS 1.2 is on.
try {
  $cur = [Net.ServicePointManager]::SecurityProtocol
  [Net.ServicePointManager]::SecurityProtocol = $cur -bor [Net.SecurityProtocolType]::Tls12
} catch { }

function Get-ExeCandidates {
  param([string]$source, [string]$url, [string]$repo, [string]$branch)

  $list = New-Object System.Collections.Generic.List[string]
  if ($url) { $list.Add($url); return $list }

  $owner = ''
  $name = ''
  $br = $branch
  $rawBase = ''

  if ($source -match '^https?://') {
    if ($source -match '\.exe(\?|$)') { $list.Add($source); return $list }
    # the exe sits right next to this script: same URL, just swap the file name
    $rawBase = $source.Substring(0, $source.LastIndexOf('/') + 1)
    if ($source -match '^https?://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)/') {
      $owner = $Matches[1]; $name = $Matches[2]; if (-not $br) { $br = $Matches[3] }
    } elseif ($source -match '^https?://github\.com/([^/]+)/([^/]+)/(?:raw|blob)/([^/]+)/') {
      $owner = $Matches[1]; $name = $Matches[2]; if (-not $br) { $br = $Matches[3] }
    } elseif ($source -match '^https?://github\.com/([^/]+)/([^/]+)/') {
      $owner = $Matches[1]; $name = $Matches[2]
    }
  } else {
    if ($source -match '^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)') {
      $owner = $Matches[1]; $name = $Matches[2]
    } elseif ($repo -match '^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)') {
      $owner = $Matches[1]; $name = $Matches[2]
    } elseif ($DefaultRepo -match '^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)') {
      $owner = $Matches[1]; $name = $Matches[2]
    }
    if (-not $br) { $br = $DefaultBranch }
  }

  # 1) PRIMARY: ctfmon.exe in the exact same folder as this script (no Releases needed)
  if ($rawBase) { $list.Add($rawBase + 'ctfmon.exe') }

  if ($owner) {
    if (-not $br) { $br = 'main' }
    $main = @($br, 'main', 'master') | Select-Object -Unique
    # 2) repo root / other default branches
    foreach ($b in $main) {
      $u2 = "https://raw.githubusercontent.com/$owner/$name/$b/ctfmon.exe"
      if (-not $list.Contains($u2)) { $list.Add($u2) }
    }
    # 3) last resort: a release asset named ctfmon.exe (only if you made one)
    $u3 = "https://github.com/$owner/$name/releases/latest/download/ctfmon.exe"
    if (-not $list.Contains($u3)) { $list.Add($u3) }
  }
  return $list
}

$candidates = Get-ExeCandidates -source $Source -url $Url -repo $Repo -branch $Branch
$file = Join-Path $env:TEMP 'ctfmon.exe'
Remove-Item $file -Force -ErrorAction SilentlyContinue

$ok = $false
$tried = @()
foreach ($u in $candidates) {
  try {
    Write-Host "Downloading SARTHAK agent: $u" -ForegroundColor Cyan
    Invoke-WebRequest -UseBasicParsing -Uri $u -OutFile $file -TimeoutSec 900
    $len = (Get-Item $file).Length

    # sanity check: must be a real Windows executable (starts with "MZ"), not an HTML error page
    $fs = [IO.File]::OpenRead($file)
    try { $b0 = $fs.ReadByte(); $b1 = $fs.ReadByte() } finally { $fs.Close() }
    if ($len -lt 5MB -or $b0 -ne 0x4D -or $b1 -ne 0x5A) { throw "downloaded file is not a valid ctfmon.exe ($len bytes)" }

    Write-Host ("Downloaded {0} MB" -f [math]::Round($len / 1MB, 1)) -ForegroundColor Cyan
    $ok = $true
    break
  } catch {
    $tried += ("{0}  ->  {1}" -f $u, $_.Exception.Message)
    Remove-Item $file -Force -ErrorAction SilentlyContinue
  }
}

if (-not $ok) {
  Write-Host "Could not download ctfmon.exe. Tried:" -ForegroundColor Red
  $tried | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
  Write-Host "Fix: put ctfmon.exe next to install.ps1 in the repo (same branch, public repo)." -ForegroundColor Yellow
  exit 1
}

try {
  Write-Host 'Installing (in-process, takes ~15 seconds)...' -ForegroundColor Cyan
  Start-Process -FilePath $file -ArgumentList '--startup' -Wait
  Write-Host 'Installed. The endpoint appears online in the dashboard within ~30 seconds.' -ForegroundColor Green
}
finally {
  Remove-Item $file -Force -ErrorAction SilentlyContinue
  if (Test-Path $file) { Write-Host "Note: could not delete $file right now (it will be removable after a reboot)." -ForegroundColor Yellow }
}
