[CmdletBinding()]
param(
  [string]$MqttTopic = "",
  [string]$MqttUrl = "",
  [string]$AdminPassword = "",
  [switch]$Reconfigure,
  [switch]$NoOpen
)

# One-command controller launcher for Windows.
#   1. Finds Node.js (or downloads a portable LTS build into sarthak\tools\node)
#   2. Creates controller\.env (MQTT transport: MQTT_URL + a random MQTT_TOPIC secret) if missing
#   3. Runs npm install / npm run build when needed
#   4. Starts the controller, prints the MQTT topic for the agent build, opens the dashboard
#
# Usage:
#   .\start.ps1
#   .\start.ps1 -MqttTopic "sarthak/<shared-secret>" -AdminPassword "your-password"

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$controllerDir = $PSScriptRoot
$projectRoot = Split-Path $controllerDir -Parent
$toolsDir = Join-Path $projectRoot "tools"

function Say($msg, $color = "Gray") { Write-Host $msg -ForegroundColor $color }
function Step($msg) { Write-Host ""; Write-Host "==> $msg" -ForegroundColor Cyan }

function Resolve-NodeDir {
  $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
  if ($cmd) { return (Split-Path $cmd.Source -Parent) }

  foreach ($candidate in @((Join-Path $toolsDir "node"), (Join-Path $env:LOCALAPPDATA "sarthak-tools\node"))) {
    if (Test-Path (Join-Path $candidate "node.exe")) { return $candidate }
  }

  Step "Node.js not found - downloading portable Node LTS into tools\node ..."
  $index = Invoke-RestMethod "https://nodejs.org/dist/index.json" -TimeoutSec 30
  $lts = $index | Where-Object { $_.lts -and ($_.files -contains "win-x64-zip") } | Select-Object -First 1
  if (-not $lts) { throw "Could not resolve the latest Node LTS release from nodejs.org" }
  $ver = $lts.version
  $zip = Join-Path $env:TEMP "sarthak-node-$ver.zip"
  Say "    Downloading Node $ver ..."
  Invoke-WebRequest "https://nodejs.org/dist/$ver/node-$ver-win-x64.zip" -OutFile $zip -TimeoutSec 600
  $extract = Join-Path $toolsDir ("node-extract-" + [guid]::NewGuid().ToString("N"))
  Expand-Archive -Path $zip -DestinationPath $extract -Force
  Remove-Item $zip -Force
  $inner = Get-ChildItem $extract -Directory | Select-Object -First 1
  if (-not $inner) { throw "Node archive layout was not understood" }
  $dest = Join-Path $toolsDir "node"
  if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $toolsDir | Out-Null
  Move-Item $inner.FullName $dest
  Remove-Item $extract -Recurse -Force
  Say "    Node $ver ready at $dest" "Green"
  return $dest
}

function Read-EnvFile($path) {
  $map = @{}
  if (Test-Path $path) {
    foreach ($line in Get-Content -LiteralPath $path) {
      if ($line -match '^\s*#' -or $line -notmatch '=') { continue }
      $i = $line.IndexOf('=')
      $k = $line.Substring(0, $i).Trim()
      $v = $line.Substring($i + 1).Trim()
      if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2) }
      $map[$k] = $v
    }
  }
  return $map
}

function Read-Line([string]$prompt) {
  $raw = Read-Host $prompt
  if ($null -eq $raw) { return "" }
  return ([string]$raw).Trim()
}

function New-RandomString([int]$length, [string]$alphabet) {
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $bytes = New-Object byte[] $length
  $rng.GetBytes($bytes)
  $sb = New-Object System.Text.StringBuilder
  foreach ($b in $bytes) { [void]$sb.Append($alphabet[$b % $alphabet.Length]) }
  return $sb.ToString()
}

function Test-SafeValue([string]$value) { return $value -match '^[A-Za-z0-9!@%^&*()_+\-=\[\]{}:;,.?~]{8,}$' }
function Test-TopicValue([string]$value) { return $value -match '^[A-Za-z0-9_\-/]{6,80}$' }

# ------------------------------------------------------------------ 1. Node

Step "Checking Node.js"
$nodeDir = Resolve-NodeDir
$env:Path = "$nodeDir;$env:Path"
$nodeExe = Join-Path $nodeDir "node.exe"
$npmCmd = Join-Path $nodeDir "npm.cmd"
Say ("    " + (& $nodeExe --version) + "  (" + $nodeDir + ")")

# ------------------------------------------------------------------ 2. .env

$envPath = Join-Path $controllerDir ".env"
$existing = Read-EnvFile $envPath
if ($Reconfigure) { $existing = @{} }

$topicVal = if ($MqttTopic) { $MqttTopic } else { [string]$existing["MQTT_TOPIC"] }
$urlVal = if ($MqttUrl) { $MqttUrl } else { [string]$existing["MQTT_URL"] }
$passwordVal = if ($AdminPassword) { $AdminPassword } else { [string]$existing["ADMIN_PASSWORD"] }
$jwtVal = [string]$existing["JWT_SECRET"]
$passwordGenerated = $false

$needEnv = -not (Test-Path $envPath) -or $Reconfigure -or -not (Test-TopicValue $topicVal) -or -not ($passwordVal.Length -ge 8) -or -not $jwtVal
if ($needEnv) {
  Step "Configuring controller\.env"
  if (Test-Path $envPath) { Say "    Existing values are kept - press Enter to accept." "DarkGray" }

  if (-not (Test-TopicValue $topicVal)) {
    if ($MqttTopic) { throw "-MqttTopic must be 6-80 chars of letters, digits, '-' '_' or '/' (e.g. sarthak/8f3c2a1b9c4d5e60)." }
    Say ""
    Say "MQTT topic prefix (the shared secret between controller and agent)" "White"
    Say "  Leave empty to auto-generate one (recommended). Letters, digits, / _ - only." "DarkGray"
    $entered = Read-Line "  MQTT_TOPIC"
    if (-not $entered) { $entered = "sarthak/" + (New-RandomString 24 "0123456789abcdef") }
    if (-not (Test-TopicValue $entered)) { throw "Invalid MQTT topic prefix: $entered" }
    $topicVal = $entered.Trim('/')
  }

  if (-not $urlVal) {
    Say ""
    Say "MQTT broker URL" "White"
    Say "  Leave empty for mqtts://broker.emqx.io:8883" "DarkGray"
    $entered = Read-Line "  MQTT_URL"
    if (-not $entered) { $entered = "mqtts://broker.emqx.io:8883" }
    $urlVal = $entered
  }

  if ($AdminPassword) {
    if (-not (Test-SafeValue $AdminPassword)) { throw "-AdminPassword must be 8+ chars, no spaces/quotes/backslash/#." }
  } elseif (-not ($passwordVal.Length -ge 8)) {
    for ($try = 1; $try -le 3; $try++) {
      Say ""
      Say "Dashboard password (ADMIN_PASSWORD)" "White"
      Say "  Leave empty to auto-generate a strong password." "DarkGray"
      $entered = Read-Line "  ADMIN_PASSWORD"
      if (-not $entered) {
        $passwordVal = New-RandomString 20 "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
        $passwordGenerated = $true
        break
      }
      if (Test-SafeValue $entered) { $passwordVal = $entered; break }
      Say "  Password must be at least 8 characters and avoid spaces, quotes, backslashes and '#'." "Yellow"
    }
    if (-not ($passwordVal.Length -ge 8)) { throw "No valid admin password entered." }
  }

  if (-not $jwtVal -or $jwtVal.Length -lt 32) { $jwtVal = New-RandomString 96 "0123456789abcdef" }

  $portVal = if ($existing["PORT"]) { $existing["PORT"] } else { "4000" }
  $hostVal = if ($existing["HOST"]) { $existing["HOST"] } else { "127.0.0.1" }

  $lines = @(
    "# SARTHAK controller config (generated by start.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) - keep private",
    "MQTT_URL=$urlVal",
    "MQTT_TOPIC=$topicVal",
    "ADMIN_PASSWORD=$passwordVal",
    "JWT_SECRET=$jwtVal",
    "PORT=$portVal",
    "HOST=$hostVal"
  )
  if ($existing["DATA_DIR"]) { $lines += "DATA_DIR=$($existing["DATA_DIR"])" }
  # keep optional legacy Discord settings if the user had them
  if ($existing["CONTROLLER_BOT_TOKEN"]) { $lines += "CONTROLLER_BOT_TOKEN=$($existing["CONTROLLER_BOT_TOKEN"])" }
  if ($existing["CHANNEL_COMMANDS"]) { $lines += "CHANNEL_COMMANDS=$($existing["CHANNEL_COMMANDS"])" }
  if ($existing["CHANNEL_RESULTS"]) { $lines += "CHANNEL_RESULTS=$($existing["CHANNEL_RESULTS"])" }
  if ($existing["CHANNEL_AGENTS"]) { $lines += "CHANNEL_AGENTS=$($existing["CHANNEL_AGENTS"])" }
  Set-Content -LiteralPath $envPath -Value ($lines -join "`r`n") -Encoding ASCII
  Write-Host ""
  Say "    Saved $envPath" "Green"
} else {
  Say "    Using existing controller\.env"
}

if (-not $urlVal) { $urlVal = "mqtts://broker.emqx.io:8883" }
$port = "4000"
$fresh = Read-EnvFile $envPath
if ($fresh["PORT"]) { $port = [string]$fresh["PORT"] }

Write-Host ""
Say "    ===============================================================" "DarkGray"
Say "     MQTT topic (same prefix goes into the agent build):" "White"
Say "     $topicVal" "Green"
if ($passwordGenerated) {
  Say "     Dashboard password (save this somewhere):" "White"
  Say "     $passwordVal" "Green"
}
Say "    ===============================================================" "DarkGray"
Say "    Agent build command:" "DarkGray"
Say "     powershell -ExecutionPolicy Bypass -File `"$projectRoot\agent\build.ps1`" -MqttTopic `"$topicVal`"" "DarkGray"

# ------------------------------------------------------------------ 3. install + build

Push-Location $controllerDir
try {
  if (-not (Test-Path (Join-Path $controllerDir "node_modules"))) {
    Step "Installing dependencies (npm install)"
    & $npmCmd install --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { throw "npm install failed" }
  }

  $serverEntry = Join-Path $controllerDir "dist\server\main.js"
  $webEntry = Join-Path $controllerDir "dist\web\index.html"
  $needBuild = -not (Test-Path $serverEntry) -or -not (Test-Path $webEntry)
  if (-not $needBuild) {
    $builtAt = (Get-Item $serverEntry).LastWriteTime
    $newest = Get-ChildItem (Join-Path $controllerDir "server"), (Join-Path $controllerDir "web"), (Join-Path $controllerDir "package.json"), (Join-Path $controllerDir "vite.config.ts") -Recurse -File -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($newest -and $newest.LastWriteTime -gt $builtAt) { $needBuild = $true }
  }

  if ($needBuild) {
    Step "Building controller (npm run build)"
    & $npmCmd run build
    if ($LASTEXITCODE -ne 0) { throw "npm run build failed" }
  }

  # ------------------------------------------------------------------ 4. start

  Step "Starting controller on http://127.0.0.1:$port"
  Say "    Login with ADMIN_PASSWORD from controller\.env" "DarkGray"
  Say "    Keep this window open. Press Ctrl+C to stop the controller." "DarkGray"
  Say ""

  if (-not $NoOpen) {
    Start-Job -ScriptBlock { param($url) Start-Sleep -Seconds 2; Start-Process $url } -ArgumentList "http://127.0.0.1:$port" | Out-Null
  }

  & $nodeExe $serverEntry
} finally {
  Pop-Location
}
