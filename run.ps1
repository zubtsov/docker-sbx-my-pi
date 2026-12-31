# Public MIT one-liner launcher for the composed my-pi bundle (host requires Docker & Chrome only):
#   * ghcr.io/zubtsov/my-pi:latest               (docker.io/sbx/pi + sbx-pi-web + in-sandbox chrome-devtools-mcp CDP wrapper)
#   * Vanilla Windows Chrome                     (visible host Chrome listening on CDP --remote-debugging-port=9222)
#   * ghcr.io/zubtsov/local-speech-server:latest (thin CPU container on :7900; voice models downloaded once into shared named volume)
#   * ghcr.io/zubtsov/pi-web-voice:latest        (thin Alpine Voice Dock reverse-proxy gateway container on :7860)
#
# Run directly from Windows PowerShell (no git clone, Python, uv, or Node.js required on host):
#   irm https://raw.githubusercontent.com/zubtsov/docker-sbx-my-pi/main/run.ps1 | iex
#
param(
    [string]$Sandbox = "my-pi",
    [string]$Workspace = "",
    [int]$UiPort = 7860,
    [int]$SpeechPort = 7900,
    [int]$BrowserPort = 9222,
    [int]$PiWebPort = 30141,
    [double]$JsWaitTimeout = 5.0,
    [double]$JsWaitQuiet = 0.8,
    [string]$SttModel = "tinyasr",
    [string]$TtsEngine = "piper",
    [string]$SpeechImage = "ghcr.io/zubtsov/local-speech-server:latest",
    [string]$VoiceImage = "ghcr.io/zubtsov/pi-web-voice:latest",
    [string]$SpeechVolume = "my-pi-speech-data",
    [string]$VoiceVolume = "my-pi-voice-data",
    [string]$Provider = "",
    [string]$Model = "",
    [string]$ApiKeyEnv = "",
    [string]$MetaApiKeyEnv = "",
    [string]$ProviderHost = "",
    [switch]$NoGpu,
    [switch]$NoOpen
)

$ErrorActionPreference = "Stop"

function Refresh-SessionPath {
    $machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = "$env:Path;$machinePath;$userPath"
}

function Get-SandboxEntry([string]$Name) {
    $raw = (sbx ls --json 2>$null) -join ""
    if (-not $raw -or -not $raw.Trim().StartsWith("[")) { return $null }
    try {
        $items = $raw | ConvertFrom-Json
        foreach ($item in $items) {
            if ($item.name -eq $Name) { return $item }
        }
    } catch {
        return $null
    }
    return $null
}

function ConvertTo-SandboxPath([string]$HostPath) {
    if ($HostPath -match '^([A-Za-z]):[\\/](.*)$') {
        $drive = $matches[1].ToLowerInvariant()
        $rest = ($matches[2] -replace '\\', '/').TrimEnd('/')
        if ($rest) { return "/$drive/$rest" }
        return "/$drive"
    }
    return $HostPath
}

function Get-SbxSecretSummary([string]$SandboxName) {
    $result = [ordered]@{
        ServiceNames  = @()
        CustomSecrets = @()
    }
    $raw = (sbx secret ls --json 2>$null) -join ""
    if (-not $raw -or -not $raw.Trim().StartsWith("{")) {
        return [pscustomobject]$result
    }
    try {
        $parsed = $raw | ConvertFrom-Json
    } catch {
        return [pscustomobject]$result
    }
    if ($parsed.secrets) {
        $result.ServiceNames = @(
            $parsed.secrets |
                Where-Object { ($_.scope -eq "global" -or $_.scope -eq $SandboxName) -and $_.type -eq "service" } |
                ForEach-Object { [string]$_.name } |
                Select-Object -Unique
        )
    }
    if ($parsed.custom_secrets) {
        $result.CustomSecrets = @(
            $parsed.custom_secrets |
                Where-Object { ($_.scope -eq "global" -or $_.scope -eq $SandboxName) -and $_.env -and $_.targets } |
                ForEach-Object {
                    [pscustomobject]@{
                        Env     = [string]$_.env
                        Targets = @($_.targets | ForEach-Object { [string]$_ })
                        Scope   = [string]$_.scope
                    }
                }
        )
    }
    return [pscustomobject]$result
}

function Find-CustomSecretEnv(
    $SecretSummary,
    [string]$ProviderHost,
    [string[]]$PreferredEnvs,
    [string]$SandboxName
) {
    if (-not $ProviderHost) { return "" }
    $secretMatches = @($SecretSummary.CustomSecrets | Where-Object { $_.Targets -contains $ProviderHost })
    if ($secretMatches.Count -eq 0) { return "" }
    $preferred = @($PreferredEnvs)
    $preferredCount = $preferred.Count
    $ranked = $secretMatches |
        Sort-Object @{ Expression = { if ($_.Scope -eq $SandboxName) { 0 } else { 1 } } },
                    @{ Expression = { $idx = [array]::IndexOf($preferred, $_.Env); if ($idx -ge 0) { $idx } else { $preferredCount + 1 } } } |
        Select-Object -First 1
    return [string]$ranked.Env
}

function Test-KitArgument([string]$Reference, [string]$Name) {
    $raw = (sbx kit inspect $Reference --format json 2>$null) -join ""
    if (-not $raw -or -not $raw.Trim().StartsWith("{")) { return $false }
    try {
        $parsed = $raw | ConvertFrom-Json
        if (-not $parsed.args) { return $false }
        return ($parsed.args.PSObject.Properties.Name -contains $Name)
    } catch {
        return $false
    }
}

function Set-PiDefaultProvider(
    [string]$SandboxName,
    [string]$ProviderName,
    [string]$ModelName,
    [string]$ApiKeyEnv,
    [string]$NativeKeyEnv = "",
    [bool]$Force = $false
) {
    $payload = [ordered]@{
        provider     = $ProviderName
        model        = $ModelName
        apiKeyEnv    = $ApiKeyEnv
        nativeKeyEnv = $NativeKeyEnv
        force        = $Force
    } | ConvertTo-Json -Compress
    $payloadB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload))
    $nodeScript = @"
const fs = require("fs");
const os = require("os");
const path = require("path");
const cfg = JSON.parse(Buffer.from("$payloadB64", "base64").toString("utf8"));
const agentDir = path.join(os.homedir(), ".pi", "agent");
fs.mkdirSync(agentDir, { recursive: true });

function readJson(filePath) {
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, "utf8"));
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

let changed = false;
if (cfg.provider && cfg.apiKeyEnv && cfg.apiKeyEnv !== cfg.nativeKeyEnv) {
  const modelsPath = path.join(agentDir, "models.json");
  const models = readJson(modelsPath);
  if (!models["`$schema"]) models["`$schema"] = "https://pi.dev/schemas/models.schema.json";
  if (!models.providers || typeof models.providers !== "object") models.providers = {};
  const providerEntry = models.providers[cfg.provider] && typeof models.providers[cfg.provider] === "object" ? models.providers[cfg.provider] : {};
  if (cfg.force || !providerEntry.apiKey) {
    providerEntry.apiKey = "`$" + cfg.apiKeyEnv;
    models.providers[cfg.provider] = providerEntry;
    fs.writeFileSync(modelsPath, JSON.stringify(models, null, 2) + "\n", "utf8");
    changed = true;
  }
}

if (cfg.provider || cfg.model) {
  const settingsPath = path.join(agentDir, "settings.json");
  const settings = readJson(settingsPath);
  if (!settings["`$schema"]) settings["`$schema"] = "https://pi.dev/schemas/settings.schema.json";
  let settingsChanged = false;
  if (cfg.provider && (cfg.force || !settings.defaultProvider)) {
    settings.defaultProvider = cfg.provider;
    settingsChanged = true;
  }
  if (cfg.model && (cfg.force || !settings.defaultModel)) {
    settings.defaultModel = cfg.model;
    settingsChanged = true;
  }
  if (settingsChanged) {
    fs.writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n", "utf8");
    changed = true;
  }
}

process.stdout.write(changed ? "updated\n" : "unchanged\n");
"@ -replace "`r`n", "`n"
    $scriptB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($nodeScript))
    $out = sbx exec --no-progress $SandboxName bash -lc "echo $scriptB64 | base64 -d | node"
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not configure Pi default provider in sandbox '$SandboxName'."
        return
    }
    if ((($out -join "").Trim()) -eq "updated") {
        $keyNote = if ($ApiKeyEnv) { " (via `$$ApiKeyEnv)" } else { "" }
        Write-Host "Configured Pi default model: $ProviderName/$ModelName$keyNote."
    }
}

function Find-ChromeExecutable {
    foreach ($regPath in @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe"
    )) {
        try {
            $val = (Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop).'(default)'
            if ($val -and (Test-Path -LiteralPath $val)) { return [string]$val }
        } catch {}
    }
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if (-not $base) { continue }
        $candidate = Join-Path $base "Google\Chrome\Application\chrome.exe"
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command chrome.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "Could not find Google Chrome (chrome.exe). Install Chrome on the host first."
}

function Test-CdpEndpoint([int]$Port) {
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 1 -ErrorAction Stop
        return ($resp.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Test-HttpOk([string]$Url, [int]$TimeoutSec = 1) {
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec $TimeoutSec -ErrorAction Stop
        return ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 400)
    } catch {
        return $false
    }
}

function Test-PiWebReachable([int]$HostPort) {
    if ($HostPort -le 0) { return $false }
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$HostPort/" -TimeoutSec 2 -ErrorAction Stop
        return ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 500)
    } catch {
        $webResp = $_.Exception.Response
        if ($webResp -and $webResp.StatusCode) {
            $code = [int]$webResp.StatusCode
            return ($code -ge 200 -and $code -lt 500)
        }
        return $false
    }
}

function Get-DockerContainerInfo([string]$DockerExe, [string]$Name) {
    if (-not $Name) { return $null }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $raw = (& $DockerExe inspect $Name 2>$null) -join ""
        if ($LASTEXITCODE -ne 0 -or -not $raw -or -not $raw.Trim().StartsWith("[")) {
            return $null
        }
        $arr = $raw | ConvertFrom-Json
        if ($arr -and $arr.Count -gt 0) { return $arr[0] }
    } catch {
        return $null
    } finally {
        $ErrorActionPreference = $prev
    }
    return $null
}

function Test-DockerContainerRunning([string]$DockerExe, [string]$Name) {
    $info = Get-DockerContainerInfo -DockerExe $DockerExe -Name $Name
    return [bool]($info -and $info.State -and $info.State.Running)
}

function Get-ContainerPublishedHostPort($ContainerInfo, [string]$PortKey) {
    if (-not $ContainerInfo -or -not $ContainerInfo.NetworkSettings -or -not $ContainerInfo.NetworkSettings.Ports) {
        return 0
    }
    $bindings = $ContainerInfo.NetworkSettings.Ports.$PortKey
    if (-not $bindings) { return 0 }
    foreach ($b in @($bindings)) {
        if ($b -and $b.HostPort) {
            try { return [int]$b.HostPort } catch {}
        }
    }
    return 0
}

function Ensure-ContainerOnNetwork([string]$DockerExe, [string]$Network, [string]$ContainerName, $ContainerInfo) {
    $connected = $false
    if ($ContainerInfo -and $ContainerInfo.NetworkSettings -and $ContainerInfo.NetworkSettings.Networks) {
        $netProp = $ContainerInfo.NetworkSettings.Networks.PSObject.Properties[$Network]
        if ($netProp) { $connected = $true }
    }
    if (-not $connected) {
        $null = Invoke-NativeQuiet -FilePath $DockerExe -Arguments @("network", "connect", $Network, $ContainerName)
    }
}

function Get-ContainerCmdArgValue($ContainerInfo, [string]$FlagName) {
    if (-not $ContainerInfo) { return "" }
    $argList = @()
    if ($ContainerInfo.Args) {
        $argList = @($ContainerInfo.Args | ForEach-Object { [string]$_ })
    } elseif ($ContainerInfo.Config -and $ContainerInfo.Config.Cmd) {
        $argList = @($ContainerInfo.Config.Cmd | ForEach-Object { [string]$_ })
    }
    for ($i = 0; $i -lt $argList.Count; $i++) {
        $item = $argList[$i]
        if ($item -eq $FlagName -and ($i + 1) -lt $argList.Count) {
            return [string]$argList[$i + 1]
        }
        if ($item.StartsWith("$FlagName=")) {
            return $item.Substring($FlagName.Length + 1)
        }
    }
    return ""
}

function Wait-HttpOk([string]$Url, [int]$TimeoutSeconds = 3) {
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSeconds))
    while ((Get-Date) -lt $deadline) {
        if (Test-HttpOk -Url $Url -TimeoutSec 1) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return (Test-HttpOk -Url $Url -TimeoutSec 1)
}

function Get-ChromeUserDataDirFromCmdLine([string]$CmdLine) {
    if (-not $CmdLine) { return "" }
    $patterns = @(
        '(?i)(?:^|\s)"--user-data-dir=([^"]+)"',
        "(?i)(?:^|\s)'--user-data-dir=([^']+)'",
        '(?i)(?:^|\s)--user-data-dir(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|([^\s"'']+))'
    )
    foreach ($pattern in $patterns) {
        $m = [regex]::Match($CmdLine, $pattern)
        if ($m.Success) {
            for ($i = 1; $i -lt $m.Groups.Count; $i++) {
                if ($m.Groups[$i].Success -and $m.Groups[$i].Value) {
                    return $m.Groups[$i].Value.Trim()
                }
            }
        }
    }
    return ""
}

function Stop-HangingChromeForProfile([string]$BrowserDataDir) {
    if (-not $BrowserDataDir) { return }
    $targetDir = [System.IO.Path]::GetFullPath($BrowserDataDir).TrimEnd('\', '/')
    try {
        $chromeProcs = @(Get-CimInstance Win32_Process -Filter "Name = 'chrome.exe'" -ErrorAction Stop)
    } catch {
        return
    }
    $pids = @()
    foreach ($proc in $chromeProcs) {
        $rawDir = Get-ChromeUserDataDirFromCmdLine ([string]$proc.CommandLine)
        if ($rawDir) {
            try { $norm = [System.IO.Path]::GetFullPath($rawDir).TrimEnd('\', '/') } catch { $norm = $rawDir.TrimEnd('\', '/') }
            if ([string]::Equals($norm, $targetDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                $pids += [int]$proc.ProcessId
            }
        }
    }
    if ($pids.Count -eq 0) { return }
    Write-Host "Stopping unresponsive Chrome processes locking '$BrowserDataDir'..."
    foreach ($id in ($pids | Select-Object -Unique)) {
        try { & taskkill.exe /PID "$id" /T /F 2>$null | Out-Null } catch {}
    }
    Start-Sleep -Milliseconds 400
}

function Get-FreeLoopbackPort([int]$PreferredPort = 0) {
    if ($PreferredPort -ge 1 -and $PreferredPort -le 65535) {
        try {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $PreferredPort)
            $listener.Start()
            $listener.Stop()
            return $PreferredPort
        } catch {}
    }
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    } finally {
        $listener.Stop()
    }
}

function Invoke-NativeQuiet {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $FilePath @Arguments *> $null
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Test-HostNvidiaGpu {
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return $false }
    try {
        return ((Invoke-NativeQuiet -FilePath $smi.Source -Arguments @("--query-gpu=name", "--format=csv,noheader")) -eq 0)
    } catch {
        return $false
    }
}

function Resolve-SandboxPiWebBin([string]$SandboxName) {
    $check = 'if command -v pi-web >/dev/null 2>&1; then command -v pi-web; elif [ -x "$HOME/.pi-web-voice-pi-web/node_modules/.bin/pi-web" ]; then echo "$HOME/.pi-web-voice-pi-web/node_modules/.bin/pi-web"; fi'
    $found = ((sbx exec --no-progress $SandboxName bash -lc $check) | Where-Object { $_ -and $_.Trim() } | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and $found) {
        return $found.Trim()
    }
    Write-Host "Installing @agegr/pi-web inside sandbox '$SandboxName' (first run only)..."
    $install = 'mkdir -p "$HOME/.pi-web-voice-pi-web" && npm install --no-audit --no-fund --prefix "$HOME/.pi-web-voice-pi-web" @agegr/pi-web && echo "$HOME/.pi-web-voice-pi-web/node_modules/.bin/pi-web"'
    $out = sbx exec --no-progress $SandboxName bash -lc $install
    if ($LASTEXITCODE -ne 0) {
        throw "Could not install @agegr/pi-web inside sandbox '$SandboxName'."
    }
    $resolved = ($out | Where-Object { $_ -and $_.Trim().EndsWith("/pi-web") } | Select-Object -Last 1)
    if ($resolved) { return $resolved.Trim() }
    return "/home/agent/.pi-web-voice-pi-web/node_modules/.bin/pi-web"
}

function Ensure-SandboxHostBrowserMcp(
    [string]$SandboxName,
    [int]$CdpPort,
    [double]$JsWaitTimeoutSec = 5.0,
    [double]$JsWaitQuietSec = 0.8
) {
    $localMjs = if ($PSScriptRoot) { Join-Path $PSScriptRoot "host-browser-cdp-mcp.mjs" } else { "" }
    $mjsBytes = $null
    if ($localMjs -and (Test-Path -LiteralPath $localMjs)) {
        $mjsBytes = [System.IO.File]::ReadAllBytes($localMjs)
    } else {
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/zubtsov/docker-sbx-my-pi/main/host-browser-cdp-mcp.mjs"
            $mjsBytes = [System.Text.Encoding]::UTF8.GetBytes([string]$resp.Content)
        } catch {
            Write-Warning "Could not fetch host-browser-cdp-mcp.mjs to migrate existing sandbox '$SandboxName'."
            return
        }
    }
    $mjsB64 = [Convert]::ToBase64String($mjsBytes)
    $invCulture = [System.Globalization.CultureInfo]::InvariantCulture
    $jsTimeoutStr = $JsWaitTimeoutSec.ToString("0.###", $invCulture)
    $jsQuietStr = $JsWaitQuietSec.ToString("0.###", $invCulture)
    $nodeScript = @"
const fs = require("fs");
const path = require("path");
const os = require("os");
const home = os.homedir();
const wrapperPath = path.join(home, ".local", "bin", "host-browser-cdp-mcp.mjs");
const mcpPath = path.join(home, ".pi", "agent", "mcp.json");
const agentsPath = path.join(home, ".pi", "agent", "AGENTS.md");
const cdpPort = "$CdpPort";
const jsWaitTimeout = "$jsTimeoutStr";
const jsWaitQuiet = "$jsQuietStr";

let changed = false;
const desiredWrapper = Buffer.from("$mjsB64", "base64");
let existingWrapper = null;
try { existingWrapper = fs.readFileSync(wrapperPath); } catch {}
if (!existingWrapper || !existingWrapper.equals(desiredWrapper)) {
  fs.mkdirSync(path.dirname(wrapperPath), { recursive: true });
  fs.writeFileSync(wrapperPath, desiredWrapper);
  fs.chmodSync(wrapperPath, 0o755);
  changed = true;
}

fs.mkdirSync(path.dirname(mcpPath), { recursive: true });
let data = {};
try { data = JSON.parse(fs.readFileSync(mcpPath, "utf8")); } catch {}
if (!data || typeof data !== "object") data = {};
if (!data.mcpServers || typeof data.mcpServers !== "object") data.mcpServers = {};
const cur = data.mcpServers["host-browser"];
const desiredArgs = [
  wrapperPath,
  "--host-cdp-port", cdpPort,
  "--click-delay-min", "1.0",
  "--click-delay-max", "2.0",
  "--js-wait-timeout", jsWaitTimeout,
  "--js-wait-quiet", jsWaitQuiet
];
const isCurrent = cur && cur.type === "stdio" && cur.command === "node" &&
  Array.isArray(cur.args) &&
  cur.args.length === desiredArgs.length &&
  cur.args.every((v, idx) => v === desiredArgs[idx]);
if (!isCurrent) {
  data.mcpServers["host-browser"] = {
    type: "stdio",
    command: "node",
    args: desiredArgs,
    exposure: "direct"
  };
  fs.writeFileSync(mcpPath, JSON.stringify(data, null, 2) + "\n", "utf8");
  changed = true;
}

if (fs.existsSync(agentsPath)) {
  let agents = fs.readFileSync(agentsPath, "utf8");
  const updated = agents
    .replace(
      "For any web browsing or web research, use the ``host-browser`` MCP tools (Selenium 4.52 + WebDriver BiDi in visible headful Chrome on the host) by default, and especially when direct HTTP calls fail, are blocked, return JavaScript-only content, or need login/CAPTCHA help. Never launch a browser inside the sandbox.",
      "For any web browsing or web research, use the ``host-browser`` MCP tools (official ``chrome-devtools-mcp`` running inside the sandbox and driving a visible vanilla Chrome window on the host over CDP with persistent state and per-origin click pacing) by default, and especially when direct HTTP calls fail, are blocked, return JavaScript-only content, or need login/CAPTCHA help. Never launch a browser inside the sandbox."
    )
    .replace(
      "When a CAPTCHA or other bot-verification challenge appears, never click it yourself: ask a human to complete verification in the visible host Chrome window, call ``browser_wait_for_verification`` to wait for the page to clear, then resume the task.",
      "When a CAPTCHA, Cloudflare, DataDome, or other bot-verification challenge appears, never click it yourself: ask a human to complete verification in the visible host Chrome window, do not close that tab, and continue other work in separate tabs if needed. Once the human confirms verification is complete (or ``wait_for`` / ``take_snapshot`` confirms the challenge cleared), resume where you left off."
    );
  if (updated !== agents) {
    fs.writeFileSync(agentsPath, updated, "utf8");
    changed = true;
  }
}
process.stdout.write(changed ? "migrated\n" : "ok\n");
"@ -replace "`r`n", "`n"
    $sbxExe = (Get-Command sbx).Source
    $safeSandbox = $SandboxName.Replace('"', '\"')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sbxExe
    $psi.Arguments = "exec -i --no-progress `"$safeSandbox`" bash -lc `"node`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $scriptBytes = [System.Text.Encoding]::UTF8.GetBytes($nodeScript)
        $proc.StandardInput.BaseStream.Write($scriptBytes, 0, $scriptBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.BaseStream.Close()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $out = $proc.StandardOutput.ReadToEnd()
        $err = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) {
            Write-Warning "Could not migrate sandbox '$SandboxName' to stdio host-browser CDP MCP (exit $($proc.ExitCode)): $($err.Trim())"
        } elseif ($out.Trim() -eq "migrated") {
            Write-Host "Migrated existing sandbox '$SandboxName' to in-sandbox stdio host-browser CDP MCP (port $CdpPort)."
        }
    } finally {
        $proc.Dispose()
    }
}

function Ensure-SandboxSystemPrompt(
    [string]$SandboxName,
    [string]$BaseDir = $PSScriptRoot
) {
    $localSystemMd = if ($BaseDir) { Join-Path (Join-Path $BaseDir "pi-config") "SYSTEM.md" } else { "" }
    $systemMdText = $null
    if ($localSystemMd -and (Test-Path -LiteralPath $localSystemMd)) {
        $systemMdText = ([System.IO.File]::ReadAllText($localSystemMd, [System.Text.Encoding]::UTF8)) -replace "`r`n", "`n"
    } else {
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/zubtsov/docker-sbx-my-pi/main/pi-config/SYSTEM.md"
            $systemMdText = ([string]$resp.Content) -replace "`r`n", "`n"
        } catch {
            $systemMdText = @'
<rules>
- Use `read`/`edit`/`write` for files, `bash` (`rg`, `fd`) for commands/search, and `codemode` to batch independent tool calls.
</rules>
'@ -replace "`r`n", "`n"
        }
    }
    $compactGuidance = @'
<!-- sbx:guidance start -->
## Sandbox Environment
- Persistent env: append exports to `/etc/sandbox-persistent.sh` (never shell completions); use `bash -lc` if `PATH` looks stale.
- Host commands: always substitute `$SANDBOX_NAME` (never placeholders).
- Network: outbound HTTP 403s come from the sandbox firewall; read the response body and tell the user the required host `sbx policy` action. Reach host localhost services via `host.docker.internal:<port>`.
- Expose services: bind `0.0.0.0` and ask the user to run `sbx port publish $SANDBOX_NAME <port>:<port>`.
- Git & auth: HTTPS Git/GitHub and LLM API auth are proxy-injected (ignore `gh auth status`, never print API sentinels or run `pi auth login`). Commit/push directly from the sandbox; workspace is host-mounted (clone mode only if `/run/sandbox/source` exists).
- Packages & skills: install packages with passwordless `sudo apt-get update && sudo apt-get install -y <pkg>`; skills live in `~/.agents/skills`.
- Web browsing: use `host-browser` MCP (host Chrome CDP), never launch an in-sandbox browser. On CAPTCHA/bot checks, never click them -- keep the tab open, ask the user to verify, and continue other work in new tabs. Reject, minimize or at least accept cookie pop-ups.
<!-- sbx:guidance end -->
'@ -replace "`r`n", "`n"
    $payload = [ordered]@{
        systemMd = $systemMdText
        guidance = $compactGuidance.Trim().Replace(' -- ', " $([char]0x2014) ")
    } | ConvertTo-Json -Compress
    $payloadB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payload))
    $nodeScript = @"
const fs = require("fs");
const path = require("path");
const os = require("os");
const agentDir = path.join(os.homedir(), ".pi", "agent");
fs.mkdirSync(agentDir, { recursive: true });
const cfg = JSON.parse(Buffer.from("$payloadB64", "base64").toString("utf8"));
const changes = [];

// Seed ~/.pi/agent/SYSTEM.md once; never overwrite user edits.
const systemMdPath = path.join(agentDir, "SYSTEM.md");
if (cfg.systemMd && !fs.existsSync(systemMdPath)) {
  fs.writeFileSync(systemMdPath, cfg.systemMd.endsWith("\n") ? cfg.systemMd : cfg.systemMd + "\n", "utf8");
  changes.push("SYSTEM.md");
}

// Compact Docker Sandbox's auto-injected sbx:guidance block in ~/.pi/agent/AGENTS.md in-place
// (preserving markers and any user text outside them).
const agentsPath = path.join(agentDir, "AGENTS.md");
const re = /<!--\s*sbx:guidance start\s*-->[\s\S]*?<!--\s*sbx:guidance end\s*-->/i;
if (fs.existsSync(agentsPath)) {
  const cur = fs.readFileSync(agentsPath, "utf8");
  if (re.test(cur)) {
    const next = cur.replace(re, cfg.guidance);
    if (next !== cur) {
      fs.writeFileSync(agentsPath, next.endsWith("\n") ? next : next + "\n", "utf8");
      changes.push("AGENTS.md");
    }
  }
}

process.stdout.write(changes.join(",") + "\n");
"@ -replace "`r`n", "`n"
    $sbxExe = (Get-Command sbx).Source
    $safeSandbox = $SandboxName.Replace('"', '\"')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sbxExe
    $psi.Arguments = "exec -i --no-progress `"$safeSandbox`" bash -lc `"node`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $scriptBytes = [System.Text.Encoding]::UTF8.GetBytes($nodeScript)
        $proc.StandardInput.BaseStream.Write($scriptBytes, 0, $scriptBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.BaseStream.Close()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $out = $proc.StandardOutput.ReadToEnd()
        $err = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) {
            Write-Warning "Could not sync Pi system prompt files to sandbox '$SandboxName' (exit $($proc.ExitCode)): $($err.Trim())"
        } elseif ($out.Trim()) {
            Write-Host "Updated Pi system prompt files in sandbox '$SandboxName': $($out.Trim())."
        }
    } finally {
        $proc.Dispose()
    }
}

function Ensure-SandboxPiExtensions(
    [string]$SandboxName,
    [string[]]$ExtensionNames = @("compact-system-prompt.js", "native-pdf.js"),
    [string]$BaseDir = $PSScriptRoot
) {
    $files = @()
    foreach ($extName in $ExtensionNames) {
        $localPath = if ($BaseDir) { Join-Path (Join-Path $BaseDir "pi-extensions") $extName } else { "" }
        $bytes = $null
        if ($localPath -and (Test-Path -LiteralPath $localPath)) {
            $text = ([System.IO.File]::ReadAllText($localPath, [System.Text.Encoding]::UTF8)) -replace "`r`n", "`n"
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
        } else {
            try {
                $resp = Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/zubtsov/docker-sbx-my-pi/main/pi-extensions/$extName"
                $text = ([string]$resp.Content) -replace "`r`n", "`n"
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
            } catch {
                Write-Warning "Could not fetch Pi extension '$extName' for sandbox '$SandboxName'."
                continue
            }
        }
        $files += [ordered]@{
            name = $extName
            b64  = [Convert]::ToBase64String($bytes)
        }
    }
    if ($files.Count -eq 0) { return }
    $payloadB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($files | ConvertTo-Json -Compress)))
    $nodeScript = @"
const fs = require("fs");
const path = require("path");
const os = require("os");
const extDir = path.join(os.homedir(), ".pi", "agent", "extensions");
fs.mkdirSync(extDir, { recursive: true });
const raw = JSON.parse(Buffer.from("$payloadB64", "base64").toString("utf8"));
const items = Array.isArray(raw) ? raw : [raw];
const updated = [];
for (const item of items) {
  const target = path.join(extDir, path.basename(item.name));
  const desired = Buffer.from(item.b64, "base64");
  let existing = null;
  try { existing = fs.readFileSync(target); } catch {}
  if (!existing || !existing.equals(desired)) {
    fs.writeFileSync(target, desired);
    updated.push(item.name);
  }
}
process.stdout.write(updated.join(",") + "\n");
"@ -replace "`r`n", "`n"
    $sbxExe = (Get-Command sbx).Source
    $safeSandbox = $SandboxName.Replace('"', '\"')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sbxExe
    $psi.Arguments = "exec -i --no-progress `"$safeSandbox`" bash -lc `"node`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $scriptBytes = [System.Text.Encoding]::UTF8.GetBytes($nodeScript)
        $proc.StandardInput.BaseStream.Write($scriptBytes, 0, $scriptBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.BaseStream.Close()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $out = $proc.StandardOutput.ReadToEnd()
        $err = $errTask.GetAwaiter().GetResult()
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) {
            Write-Warning "Could not sync Pi extensions to sandbox '$SandboxName' (exit $($proc.ExitCode)): $($err.Trim())"
        } elseif ($out.Trim()) {
            Write-Host "Synced Pi extensions to sandbox '$SandboxName': $($out.Trim())."
        }
    } finally {
        $proc.Dispose()
    }
}

function Get-HostPowerShellExe {
    $currentPath = $null
    try {
        $currentPath = (Get-Process -Id $PID -ErrorAction Stop).Path
    } catch {}
    if ($currentPath) {
        $leaf = [System.IO.Path]::GetFileName($currentPath)
        if ($leaf -ieq "powershell.exe" -or $leaf -ieq "pwsh.exe") {
            return $currentPath
        }
    }
    $psCmd = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($psCmd) { return $psCmd.Source }
    $pwshCmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($pwshCmd) { return $pwshCmd.Source }
    return "powershell.exe"
}

function Save-SessionState {
    param(
        [string]$StateFile,
        [System.Collections.IDictionary]$State
    )
    $tmpFile = "$StateFile.tmp"
    $json = $State | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($tmpFile, $json, [System.Text.Encoding]::UTF8)
    Move-Item -LiteralPath $tmpFile -Destination $StateFile -Force
}

function Format-Win32Arg([string]$Arg) {
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = [regex]::Replace($Arg, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Start-BackgroundHostProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @()
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($ArgumentList | ForEach-Object { Format-Win32Arg ([string]$_) }) -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    try { $proc.StandardInput.Close() } catch {}
    $null = $proc.Handle
    return $proc
}

function Get-ListeningPidsForPort([int]$Port) {
    if ($Port -le 0) { return @() }
    try {
        $conns = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)
        $pids = @($conns | ForEach-Object { [int]$_.OwningProcess } | Where-Object { $_ -gt 0 } | Select-Object -Unique)
        if ($pids.Count -gt 0) { return $pids }
    } catch {}
    $found = New-Object System.Collections.Generic.List[int]
    try {
        $lines = & netstat.exe -ano -p TCP 2>$null
        foreach ($line in $lines) {
            if ($line -match "^\s*TCP\s+\S+:$Port\s+\S+\s+LISTENING\s+(\d+)\s*$") {
                $procId = [int]$matches[1]
                if ($procId -gt 0 -and -not $found.Contains($procId)) {
                    $null = $found.Add($procId)
                }
            }
        }
    } catch {}
    return @($found)
}

function Get-CleanupScriptText {
    return @'
param(
    [Parameter(Mandatory = $true)][string]$StateFile,
    [int]$WatchPid = 0,
    [int]$GraceSeconds = 2
)

$ErrorActionPreference = "Continue"

function Refresh-CleanupPath {
    try {
        $machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
        $userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
        $parts = @($env:Path, $machinePath, $userPath) | Where-Object { $_ }
        if ($parts.Count -gt 0) {
            $env:Path = ($parts -join ";")
        }
    } catch {}
}

function Normalize-FsPath([string]$PathValue) {
    if (-not $PathValue) { return "" }
    try {
        return [System.IO.Path]::GetFullPath($PathValue).TrimEnd('\', '/')
    } catch {
        return $PathValue.TrimEnd('\', '/')
    }
}

function Get-UserDataDirFromCmdLine([string]$CmdLine) {
    if (-not $CmdLine) { return "" }
    $patterns = @(
        '(?i)(?:^|\s)"--user-data-dir=([^"]+)"',
        "(?i)(?:^|\s)'--user-data-dir=([^']+)'",
        '(?i)(?:^|\s)--user-data-dir(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|([^\s"'']+))'
    )
    foreach ($pattern in $patterns) {
        $m = [regex]::Match($CmdLine, $pattern)
        if ($m.Success) {
            for ($i = 1; $i -lt $m.Groups.Count; $i++) {
                if ($m.Groups[$i].Success -and $m.Groups[$i].Value) {
                    return $m.Groups[$i].Value.Trim()
                }
            }
        }
    }
    return ""
}

function Test-ProcessAlive([int]$ProcId) {
    if ($ProcId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ProcId -ErrorAction Stop
        return (-not $p.HasExited)
    } catch {
        return $false
    }
}

function Wait-PidsExit([int[]]$Pids, [int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $TimeoutSeconds))
    while ((Get-Date) -lt $deadline) {
        $alive = @($Pids | Where-Object { Test-ProcessAlive -ProcId $_ })
        if ($alive.Count -eq 0) { return @() }
        Start-Sleep -Milliseconds 150
    }
    return @($Pids | Where-Object { Test-ProcessAlive -ProcId $_ })
}

function Stop-ProcessTree([int]$ProcId, [switch]$Force) {
    if ($ProcId -le 0) { return }
    $taskkillArgs = @("/PID", "$ProcId")
    if ($Force) {
        $taskkillArgs += @("/T", "/F")
    }
    try {
        & taskkill.exe @taskkillArgs 2>$null | Out-Null
    } catch {}
}

function Get-ListeningPidsForPort([int]$Port) {
    if ($Port -le 0) { return @() }
    try {
        $conns = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)
        $pids = @($conns | ForEach-Object { [int]$_.OwningProcess } | Where-Object { $_ -gt 0 } | Select-Object -Unique)
        if ($pids.Count -gt 0) { return $pids }
    } catch {}
    $found = New-Object System.Collections.Generic.List[int]
    try {
        $lines = & netstat.exe -ano -p TCP 2>$null
        foreach ($line in $lines) {
            if ($line -match "^\s*TCP\s+\S+:$Port\s+\S+\s+LISTENING\s+(\d+)\s*$") {
                $procId = [int]$matches[1]
                if ($procId -gt 0 -and -not $found.Contains($procId)) {
                    $null = $found.Add($procId)
                }
            }
        }
    } catch {}
    return @($found)
}

function Stop-ManagedChromeProcesses {
    param(
        [string[]]$BrowserDataDirs = @(),
        [int]$BrowserPort = 0,
        [int]$BrowserPid = 0
    )
    $targetDirs = @(
        $BrowserDataDirs |
            ForEach-Object { Normalize-FsPath ([string]$_) } |
            Where-Object { $_ } |
            Select-Object -Unique
    )
    $portRegex = if ($BrowserPort -gt 0) { "(?i)(?:^|\s)[""']?--remote-debugging-port=$BrowserPort(?:[""']|\s|$)" } else { "" }

    for ($pass = 1; $pass -le 2; $pass++) {
        try {
            $chromeProcs = @(Get-CimInstance Win32_Process -Filter "Name = 'chrome.exe'" -ErrorAction Stop)
        } catch {
            return
        }
        if ($chromeProcs.Count -eq 0) { return }

        $byPid = @{}
        foreach ($proc in $chromeProcs) {
            $byPid[[int]$proc.ProcessId] = $proc
        }

        $portPids = @{}
        if ($BrowserPort -gt 0) {
            foreach ($lp in (Get-ListeningPidsForPort -Port $BrowserPort)) {
                $portPids[$lp] = $true
            }
        }

        $matched = @{}
        foreach ($proc in $chromeProcs) {
            $procId = [int]$proc.ProcessId
            $cmdLine = [string]$proc.CommandLine
            $isMatch = $false
            if ($BrowserPid -gt 0 -and $procId -eq $BrowserPid) {
                $isMatch = $true
            }
            if (-not $isMatch -and $portPids.ContainsKey($procId)) {
                $isMatch = $true
            }
            if (-not $isMatch -and $portRegex -and $cmdLine -and ($cmdLine -match $portRegex)) {
                $isMatch = $true
            }
            if (-not $isMatch -and $targetDirs.Count -gt 0) {
                $rawDir = Get-UserDataDirFromCmdLine $cmdLine
                if ($rawDir) {
                    $normDir = Normalize-FsPath $rawDir
                    foreach ($td in $targetDirs) {
                        if ([string]::Equals($normDir, $td, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $isMatch = $true
                            break
                        }
                    }
                }
            }
            if ($isMatch) {
                $matched[$procId] = [int]$proc.ParentProcessId
            }
        }

        if ($matched.Count -eq 0) { return }

        # Walk up to root chrome.exe processes so closing catches the whole browser tree.
        $changed = $true
        while ($changed) {
            $changed = $false
            foreach ($procId in @($matched.Keys)) {
                $parentId = $matched[$procId]
                if ($byPid.ContainsKey($parentId) -and -not $matched.ContainsKey($parentId)) {
                    $matched[$parentId] = [int]$byPid[$parentId].ParentProcessId
                    $changed = $true
                }
            }
        }

        # Walk down to include all descendant chrome.exe processes (renderers, GPU, crashpad).
        $changed = $true
        while ($changed) {
            $changed = $false
            foreach ($proc in $chromeProcs) {
                $procId = [int]$proc.ProcessId
                $parentId = [int]$proc.ParentProcessId
                if (-not $matched.ContainsKey($procId) -and $matched.ContainsKey($parentId)) {
                    $matched[$procId] = $parentId
                    $changed = $true
                }
            }
        }

        $allIds = @($matched.Keys | Sort-Object)
        $rootIds = @($allIds | Where-Object { -not $matched.ContainsKey($matched[$_]) })
        if ($rootIds.Count -eq 0) { $rootIds = $allIds }

        if ($pass -eq 1) {
            foreach ($id in $rootIds) {
                Stop-ProcessTree -ProcId $id
            }
            $remaining = Wait-PidsExit -Pids $allIds -TimeoutSeconds 2
        } else {
            $remaining = $allIds
        }

        foreach ($id in $remaining) {
            Stop-ProcessTree -ProcId $id -Force
        }
        $stillAlive = Wait-PidsExit -Pids $remaining -TimeoutSeconds 2
        if ($stillAlive.Count -eq 0 -and ($BrowserPort -le 0 -or (Get-ListeningPidsForPort -Port $BrowserPort).Count -eq 0)) {
            return
        }
        Start-Sleep -Milliseconds 250
    }
}

function Stop-VoiceContainers($State) {
    $dockerExe = if ($State.dockerPath -and (Test-Path -LiteralPath ([string]$State.dockerPath))) { [string]$State.dockerPath } else { "docker" }
    $names = @()
    if ($State.containers) {
        $names = @($State.containers | ForEach-Object { [string]$_ } | Where-Object { $_ } | Select-Object -Unique)
    }
    if ($names.Count -eq 0) { return }
    foreach ($name in $names) {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                & $dockerExe rm -f $name 2>$null | Out-Null
            } catch {}
            $exists = ""
            try {
                $exists = ((& $dockerExe ps -aq --filter "name=^/$name$" 2>$null) -join "").Trim()
            } catch {}
            if (-not $exists) { break }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Get-CleanupSandboxEntry([string]$SbxExe, [string]$SandboxName) {
    try {
        $raw = (& $SbxExe ls --json 2>$null) -join ""
        if ($raw -and $raw.Trim().StartsWith("[")) {
            $items = $raw | ConvertFrom-Json
            foreach ($item in $items) {
                if ($item.name -eq $SandboxName) {
                    return $item
                }
            }
        }
    } catch {}
    return $null
}

$isWatchdog = ($WatchPid -gt 0)
if ($isWatchdog) {
    try {
        $parent = Get-Process -Id $WatchPid -ErrorAction Stop
        $null = $parent.WaitForExit()
    } catch {
        while (Test-ProcessAlive -ProcId $WatchPid) {
            Start-Sleep -Milliseconds 200
        }
    }
    Start-Sleep -Milliseconds 150
}

Refresh-CleanupPath

if (-not (Test-Path -LiteralPath $StateFile)) {
    exit 0
}

try {
    $state = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    exit 0
}

$doneFile = [string]$state.doneFile
$runDir = [string]$state.runDir
$runId = [string]$state.runId
$mutexName = "Local\my-pi-cleanup-$runId"
$mutex = $null
$hasLock = $false

try {
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    try {
        $hasLock = $mutex.WaitOne(60000)
    } catch [System.Threading.AbandonedMutexException] {
        $hasLock = $true
    }
    if (-not $hasLock) { exit 0 }

    if ($doneFile -and (Test-Path -LiteralPath $doneFile)) {
        exit 0
    }

    if (-not (Test-Path -LiteralPath $StateFile)) {
        exit 0
    }
    $state = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $sandboxName = [string]$state.sandbox
    $piWebPort = [int]$state.piWebPort
    $piWebHostPort = if ($state.piWebHostPort) { [int]$state.piWebHostPort } else { 0 }
    $browserPort = if ($state.browserPort) { [int]$state.browserPort } else { 0 }
    $browserPid = if ($state.browserPid) { [int]$state.browserPid } else { 0 }
    $browserDataDirs = @()
    if ($state.browserDataDir) { $browserDataDirs += [string]$state.browserDataDir }
    if ($state.browserDataDirs) {
        $browserDataDirs += @($state.browserDataDirs | ForEach-Object { [string]$_ } | Where-Object { $_ })
    }
    $sbxExe = if ($state.sbxPath -and (Test-Path -LiteralPath ([string]$state.sbxPath))) { [string]$state.sbxPath } else { "sbx" }
    $childPids = @()
    if ($state.childPids) {
        $childPids = @($state.childPids | ForEach-Object { [int]$_ } | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    }

    if (-not $isWatchdog) {
        Write-Host "Stopping voice containers, Chrome, and sandbox '$sandboxName'..."
    }

    # 1. Stop voice Docker containers first so foreground docker clients exit immediately.
    Stop-VoiceContainers -State $state

    # 2. Terminate tracked host child processes (sbx exec pi-web, docker logs/run).
    if ($childPids.Count -gt 0) {
        $remaining = Wait-PidsExit -Pids $childPids -TimeoutSeconds ([Math]::Min([Math]::Max(0, $GraceSeconds), 1))
        foreach ($id in $remaining) {
            Stop-ProcessTree -ProcId $id -Force
        }
    }

    # 3. Close managed Chrome browser (by PID, CDP port, and user-data-dir).
    Stop-ManagedChromeProcesses -BrowserDataDirs $browserDataDirs -BrowserPort $browserPort -BrowserPid $browserPid

    # 4. Unpublish pi-web ports and stop the Docker Sandbox with retry verification.
    if ($sandboxName) {
        $entry = Get-CleanupSandboxEntry -SbxExe $sbxExe -SandboxName $sandboxName
        $portSpecs = New-Object System.Collections.Generic.List[string]
        if ($entry -and $piWebPort -gt 0 -and $entry.ports) {
            foreach ($p in $entry.ports) {
                if ([int]$p.sandbox_port -eq $piWebPort) {
                    $proto = if ($p.protocol) { [string]$p.protocol } else { "tcp4" }
                    $spec = "$($p.host_port):$($p.sandbox_port)/$proto"
                    if (-not $portSpecs.Contains($spec)) { $null = $portSpecs.Add($spec) }
                }
            }
        }
        if ($piWebHostPort -gt 0 -and $piWebPort -gt 0) {
            $fallbackSpec = "${piWebHostPort}:${piWebPort}/tcp4"
            if (-not $portSpecs.Contains($fallbackSpec)) { $null = $portSpecs.Add($fallbackSpec) }
        }
        foreach ($spec in $portSpecs) {
            try {
                & $sbxExe port unpublish $sandboxName $spec 2>$null | Out-Null
            } catch {}
        }

        $shouldStop = ($null -eq $entry) -or ($entry.status -ine "stopped")
        if ($shouldStop) {
            for ($attempt = 1; $attempt -le 3; $attempt++) {
                try {
                    & $sbxExe stop $sandboxName 2>$null | Out-Null
                } catch {}
                $after = Get-CleanupSandboxEntry -SbxExe $sbxExe -SandboxName $sandboxName
                if (-not $after -or $after.status -ieq "stopped") { break }
                Start-Sleep -Seconds 1
            }
            if (-not $isWatchdog) {
                Write-Host "Stopped sandbox '$sandboxName'."
            }
        }
    }

    if ($doneFile) {
        try {
            [System.IO.File]::WriteAllText($doneFile, "done", [System.Text.Encoding]::UTF8)
        } catch {}
    }
} finally {
    if ($hasLock -and $mutex) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) {
        $mutex.Dispose()
    }
    if ($isWatchdog -and $runDir -and (Test-Path -LiteralPath $runDir)) {
        try {
            Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue
        } catch {}
    }
}
'@
}

function Start-DetachedCleanup {
    param(
        [Parameter(Mandatory = $true)][string]$CleanupScript,
        [Parameter(Mandatory = $true)][string]$StateFile,
        [int]$WatchPid = 0
    )
    $psExe = Get-HostPowerShellExe
    $argStr = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$CleanupScript`" -StateFile `"$StateFile`" -WatchPid $WatchPid"
    $cmdLine = "`"$psExe`" $argStr"

    # Spawn via WMI (WmiPrvSE.exe) so the watchdog lives completely outside the CLI's
    # console process group, ConPTY, and Windows Terminal Job Object and survives window close.
    try {
        $startup = New-CimInstance -ClassName Win32_ProcessStartup -Property @{ ShowWindow = [uint16]0 } -ClientOnly -ErrorAction Stop
        $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine               = $cmdLine
            ProcessStartupInformation = $startup
        } -ErrorAction Stop
        if ($res.ReturnValue -eq 0 -and $res.ProcessId) {
            return [int]$res.ProcessId
        }
    } catch {}

    try {
        $proc = Start-Process -FilePath $psExe -ArgumentList $argStr -WindowStyle Hidden -PassThru -ErrorAction Stop
        if ($proc -and $proc.Id) { return [int]$proc.Id }
    } catch {}

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = $argStr
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    return [int]$proc.Id
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    throw "Docker CLI ('docker') was not found on PATH. Install Docker Desktop first."
}
if ((Invoke-NativeQuiet -FilePath "docker" -Arguments @("info")) -ne 0) {
    throw "Docker daemon is not responding. Start Docker Desktop and retry."
}
if (-not (Get-Command sbx -ErrorAction SilentlyContinue)) {
    Write-Host "Installing Docker Sandboxes CLI (Docker.sbx) via winget..."
    winget install -h Docker.sbx --accept-package-agreements --accept-source-agreements
    Refresh-SessionPath
}

# Allow ghcr.io/zubtsov/ kits in sbx settings.
$kitPrefix = "ghcr.io/zubtsov/"
$rawSources = (sbx settings get kit.allowedSources 2>$null) -join ""
$sources = if ($rawSources -and $rawSources.Trim().StartsWith("[")) { @($rawSources | ConvertFrom-Json) } else { @("docker.io/", "dhi.io/") }
if (($sources -notcontains "*") -and ($sources -notcontains $kitPrefix)) {
    $sources += $kitPrefix
    $escaped = (($sources | ConvertTo-Json -Compress)).Replace('"', '\"')
    sbx settings set kit.allowedSources $escaped | Out-Null
}

# Resolve default LLM provider from explicit flags or existing sbx secrets.
$providerPresets = @{
    meta       = @{ Model = "muse-ember-1.1"; Host = "api.meta.ai"; NativeKeyEnv = "META_API_KEY"; KeyEnvs = @("META_API_KEY", "MODEL_API_KEY") }
    deepseek   = @{ Model = "deepseek-flash"; Host = "api.deepseek.com"; NativeKeyEnv = "DEEPSEEK_API_KEY"; KeyEnvs = @("DEEPSEEK_API_KEY") }
    anthropic  = @{ Model = ""; Host = "api.anthropic.com"; NativeKeyEnv = "ANTHROPIC_API_KEY"; KeyEnvs = @("ANTHROPIC_API_KEY") }
    openai     = @{ Model = ""; Host = "api.openai.com"; NativeKeyEnv = "OPENAI_API_KEY"; KeyEnvs = @("OPENAI_API_KEY") }
    google     = @{ Model = ""; Host = "generativelanguage.googleapis.com"; NativeKeyEnv = "GEMINI_API_KEY"; KeyEnvs = @("GEMINI_API_KEY") }
    openrouter = @{ Model = ""; Host = "openrouter.ai"; NativeKeyEnv = "OPENROUTER_API_KEY"; KeyEnvs = @("OPENROUTER_API_KEY") }
    groq       = @{ Model = ""; Host = "api.groq.com"; NativeKeyEnv = "GROQ_API_KEY"; KeyEnvs = @("GROQ_API_KEY") }
    xai        = @{ Model = ""; Host = "api.x.ai"; NativeKeyEnv = "XAI_API_KEY"; KeyEnvs = @("XAI_API_KEY") }
}
$secretSummary = Get-SbxSecretSummary -SandboxName $Sandbox
$hasAnthropicSecret = $secretSummary.ServiceNames -contains "anthropic"
$hasOtherLlmSecret = @($secretSummary.ServiceNames | Where-Object { $_ -in @("openai", "google", "openrouter", "groq", "mistral", "nebius", "xai") }).Count -gt 0
$requestedApiKeyEnv = if ($ApiKeyEnv) { $ApiKeyEnv } elseif ($MetaApiKeyEnv) { $MetaApiKeyEnv } else { "" }
$explicitProviderConfig = [bool]($Provider -or $Model -or $requestedApiKeyEnv -or $ProviderHost)
$resolvedProvider = $Provider
$resolvedModel = $Model
$resolvedProviderHost = $ProviderHost
$resolvedApiKeyEnv = $requestedApiKeyEnv

if (-not $resolvedProvider) {
    if ($requestedApiKeyEnv -or $resolvedProviderHost) {
        $resolvedProvider = "meta"
    } elseif (-not $hasAnthropicSecret) {
        foreach ($candidate in @("meta", "deepseek", "anthropic", "openai", "google", "openrouter", "groq", "xai")) {
            $candidatePreset = $providerPresets[$candidate]
            $foundEnv = Find-CustomSecretEnv -SecretSummary $secretSummary -ProviderHost $candidatePreset.Host -PreferredEnvs $candidatePreset.KeyEnvs -SandboxName $Sandbox
            if ($foundEnv) {
                $resolvedProvider = $candidate
                break
            }
        }
    }
}

$resolvedPreset = if ($resolvedProvider -and $providerPresets.ContainsKey($resolvedProvider)) { $providerPresets[$resolvedProvider] } else { $null }
if ($resolvedPreset) {
    if (-not $resolvedModel) { $resolvedModel = [string]$resolvedPreset.Model }
    if (-not $resolvedProviderHost) { $resolvedProviderHost = [string]$resolvedPreset.Host }
}
if ($resolvedProvider -and $resolvedProviderHost -and -not $resolvedApiKeyEnv) {
    $preferredKeyEnvs = if ($resolvedPreset) { @($resolvedPreset.KeyEnvs) } else { @() }
    $resolvedApiKeyEnv = Find-CustomSecretEnv -SecretSummary $secretSummary -ProviderHost $resolvedProviderHost -PreferredEnvs $preferredKeyEnvs -SandboxName $Sandbox
}

# Create sandbox from ghcr.io/zubtsov/my-pi:latest if not present.
$kitRef = "ghcr.io/zubtsov/my-pi:latest"
$targetWs = if ($Workspace) { (Resolve-Path $Workspace).Path } else { (Get-Location).Path }
$sandboxEntry = Get-SandboxEntry -Name $Sandbox
if (-not $sandboxEntry) {
    Write-Host "Creating sandbox '$Sandbox' from $kitRef ($targetWs)..."
    $createArgs = @("create", "--no-progress")
    # Avoid interactive Anthropic credential prompt when using another provider or no anthropic secret is stored.
    if (-not $hasAnthropicSecret -or ($resolvedProvider -and $resolvedProvider -ne "anthropic")) {
        $createArgs += "--no-input"
    }
    $invCulture = [System.Globalization.CultureInfo]::InvariantCulture
    $createArgs += @(
        "--name", $Sandbox,
        "--kit-arg", "host_browser_port=$BrowserPort",
        "--kit-arg", "js_wait_timeout=$($JsWaitTimeout.ToString('0.###', $invCulture))",
        "--kit-arg", "js_wait_quiet=$($JsWaitQuiet.ToString('0.###', $invCulture))"
    )
    if ($resolvedProviderHost -and (Test-KitArgument -Reference $kitRef -Name "model_provider_host")) {
        $createArgs += @("--kit-arg", "model_provider_host=$resolvedProviderHost")
    }
    $createArgs += @($kitRef, $targetWs)
    & sbx @createArgs
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    sbx policy allow network --sandbox $Sandbox --protocol tcp,udp "**" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not add wildcard outbound network policy for sandbox '$Sandbox' (exit code $LASTEXITCODE)."
    }
    $sandboxEntry = Get-SandboxEntry -Name $Sandbox
} elseif ($sandboxEntry.workspaces -and $sandboxEntry.workspaces.Count -gt 0) {
    $mountedWs = [string]$sandboxEntry.workspaces[0]
    if (-not [string]::Equals($mountedWs.TrimEnd('\', '/'), $targetWs.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "Note: existing sandbox '$Sandbox' is mounted to '$mountedWs' (not '$targetWs')."
    }
}

# sbx normalizes host.docker.internal:<port> to localhost:<port> during policy checks,
# so ensure localhost:$BrowserPort, registry.npmjs.org and the provider host are allowed even for pre-existing sandboxes.
$policyTargets = @("localhost:$BrowserPort", "registry.npmjs.org")
if ($resolvedProviderHost) { $policyTargets += $resolvedProviderHost }
foreach ($policyTarget in $policyTargets) {
    if ((Invoke-NativeQuiet -FilePath "sbx" -Arguments @("policy", "check", "network", "--sandbox", $Sandbox, $policyTarget)) -ne 0) {
        sbx policy allow network --sandbox $Sandbox $policyTarget | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Could not allow '$policyTarget' for sandbox '$Sandbox' (exit code $LASTEXITCODE)."
        } else {
            Write-Host "Allowed '$policyTarget' in sbx policy for sandbox '$Sandbox'."
        }
    }
}

Ensure-SandboxHostBrowserMcp -SandboxName $Sandbox -CdpPort $BrowserPort -JsWaitTimeoutSec $JsWaitTimeout -JsWaitQuietSec $JsWaitQuiet
Ensure-SandboxSystemPrompt -SandboxName $Sandbox
Ensure-SandboxPiExtensions -SandboxName $Sandbox

$dockerExe = (Get-Command docker).Source
$sbxExe = (Get-Command sbx).Source
$chromeExe = Find-ChromeExecutable

$safeSlug = ($Sandbox.ToLowerInvariant() -replace '[^a-z0-9_.-]', '-')
$voiceNet = "my-pi-voice"
$speechContainer = "my-pi-speech-$safeSlug"
$voiceContainer = "my-pi-voice-$safeSlug"
$speechVolume = if ($SpeechVolume) { $SpeechVolume } else { "my-pi-speech-data" }
$voiceVolume = if ($VoiceVolume) { $VoiceVolume } else { "my-pi-voice-data" }

$browserDataDir = (Join-Path $targetWs ".host-browser").TrimEnd('\', '/')
$runId = [guid]::NewGuid().ToString("N")
$runDir = Join-Path (Join-Path $env:TEMP "docker-sbx-my-pi") $runId
New-Item -ItemType Directory -Path $runDir -Force | Out-Null
$cleanupScript = Join-Path $runDir "cleanup.ps1"
$stateFile = Join-Path $runDir "state.json"
$doneFile = Join-Path $runDir "done"
[System.IO.File]::WriteAllText($cleanupScript, (Get-CleanupScriptText), [System.Text.Encoding]::UTF8)

$sessionState = [ordered]@{
    runId           = $runId
    runDir          = $runDir
    doneFile        = $doneFile
    sandbox         = $Sandbox
    piWebPort       = $PiWebPort
    piWebHostPort   = 0
    browserPort     = $BrowserPort
    browserPid      = 0
    speechPort      = $SpeechPort
    uiPort          = $UiPort
    browserDataDir  = $browserDataDir
    browserDataDirs = @($browserDataDir)
    sbxPath         = $sbxExe
    dockerPath      = $dockerExe
    containers      = @($speechContainer, $voiceContainer)
    childPids       = @()
}
Save-SessionState -StateFile $stateFile -State $sessionState
$watchdogPid = Start-DetachedCleanup -CleanupScript $cleanupScript -StateFile $stateFile -WatchPid $PID

$children = @()
$treatCtrlCAsInput = $false
try {
    if ($resolvedProvider) {
        if ($resolvedProviderHost -and $resolvedApiKeyEnv) {
            $resolvedNativeKeyEnv = if ($resolvedPreset) { [string]$resolvedPreset.NativeKeyEnv } else { "" }
            Set-PiDefaultProvider -SandboxName $Sandbox -ProviderName $resolvedProvider -ModelName $resolvedModel -ApiKeyEnv $resolvedApiKeyEnv -NativeKeyEnv $resolvedNativeKeyEnv -Force $explicitProviderConfig
        } else {
            $suggestHost = if ($resolvedProviderHost) { $resolvedProviderHost } else { "api.example.com" }
            $suggestEnv = if ($resolvedApiKeyEnv) { $resolvedApiKeyEnv } else { "MODEL_API_KEY" }
            if (-not $resolvedApiKeyEnv -and $resolvedPreset) {
                $presetKeyEnvs = @($resolvedPreset.KeyEnvs)
                if ($presetKeyEnvs.Count -gt 0) { $suggestEnv = [string]$presetKeyEnvs[0] }
            }
            Write-Host "Note: No custom secret found for provider '$resolvedProvider' ($suggestHost). Add your token with:"
            Write-Host "  'YOUR_TOKEN' | sbx secret set-custom --host $suggestHost --env $suggestEnv --header Authorization --value-stdin"
        }
    } elseif (-not $hasAnthropicSecret -and -not $hasOtherLlmSecret) {
        Write-Host "Note: No LLM provider secret found in sbx. To use Meta Muse Ember 1.1, run:"
        Write-Host "  'YOUR_TOKEN' | sbx secret set-custom --host api.meta.ai --env META_API_KEY --header Authorization --value-stdin"
    }

    $sandboxCwd = if ($sandboxEntry -and $sandboxEntry.effective_working_dir) {
        [string]$sandboxEntry.effective_working_dir
    } else {
        ConvertTo-SandboxPath -HostPath $targetWs
    }
    $uiUrl = "http://127.0.0.1:$UiPort"
    if ($sandboxCwd) {
        $uiUrl = "$uiUrl/?cwd=$([uri]::EscapeDataString($sandboxCwd))"
    }

    # Ensure Docker bridge network and shared model/state named volumes exist.
    if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("network", "inspect", $voiceNet)) -ne 0) {
        if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("network", "create", $voiceNet)) -ne 0) {
            throw "Could not create Docker network '$voiceNet'."
        }
    }
    foreach ($vol in @($speechVolume, $voiceVolume)) {
        if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("volume", "inspect", $vol)) -ne 0) {
            if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("volume", "create", $vol)) -ne 0) {
                throw "Could not create Docker volume '$vol'."
            }
        }
    }

    # 1. Attach to existing host Chrome CDP or start vanilla host Chrome with CDP.
    if (Test-CdpEndpoint -Port $BrowserPort) {
        Write-Host "Attaching to running host Chrome CDP on http://127.0.0.1:$BrowserPort."
        $cdpPids = @(Get-ListeningPidsForPort -Port $BrowserPort)
        if ($cdpPids.Count -gt 0) {
            $sessionState.browserPid = [int]$cdpPids[0]
            try {
                foreach ($cdpPid in $cdpPids) {
                    $cProc = Get-CimInstance Win32_Process -Filter "ProcessId = $cdpPid" -ErrorAction SilentlyContinue
                    if ($cProc -and $cProc.Name -ieq "chrome.exe") {
                        $discoveredDir = Get-ChromeUserDataDirFromCmdLine ([string]$cProc.CommandLine)
                        if ($discoveredDir) {
                            $dirs = @($sessionState.browserDataDirs) + @($discoveredDir)
                            $sessionState.browserDataDirs = @($dirs | Where-Object { $_ } | Select-Object -Unique)
                        }
                    }
                }
            } catch {}
            Save-SessionState -StateFile $stateFile -State $sessionState
        }
    } else {
        Stop-HangingChromeForProfile -BrowserDataDir $browserDataDir
        New-Item -ItemType Directory -Path $browserDataDir -Force | Out-Null
        foreach ($lockName in @("DevToolsActivePort", "SingletonLock", "SingletonCookie", "SingletonSocket", "lockfile")) {
            $lockPath = Join-Path $browserDataDir $lockName
            if (Test-Path -LiteralPath $lockPath) {
                Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
            }
        }
        Write-Host "Starting vanilla host Chrome with CDP on http://127.0.0.1:$BrowserPort (state: $browserDataDir) ..."
        $chromeProc = Start-Process -FilePath $chromeExe -ArgumentList @(
            "--user-data-dir=`"$browserDataDir`"",
            "--remote-debugging-port=$BrowserPort",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-search-engine-choice-screen",
            "--disable-background-mode",
            "--start-maximized",
            "about:blank"
        ) -PassThru
        if ($chromeProc -and $chromeProc.Id) {
            $sessionState.browserPid = [int]$chromeProc.Id
            Save-SessionState -StateFile $stateFile -State $sessionState
        }
        $cdpDeadline = (Get-Date).AddSeconds(8)
        while (-not (Test-CdpEndpoint -Port $BrowserPort) -and (Get-Date) -lt $cdpDeadline) {
            Start-Sleep -Milliseconds 200
        }
        $cdpPids = @(Get-ListeningPidsForPort -Port $BrowserPort)
        if ($cdpPids.Count -gt 0) {
            $sessionState.browserPid = [int]$cdpPids[0]
            Save-SessionState -StateFile $stateFile -State $sessionState
        }
    }

    # 2. Attach to already-running @agegr/pi-web inside the sandbox if reachable, else start and publish fresh.
    $piWebHostPort = 0
    $sandboxEntry = Get-SandboxEntry -Name $Sandbox
    if ($sandboxEntry -and $sandboxEntry.status -ieq "running" -and $sandboxEntry.ports) {
        $existingPorts = @($sandboxEntry.ports | Where-Object { [int]$_.sandbox_port -eq $PiWebPort })
        foreach ($ep in $existingPorts) {
            $candidatePort = [int]$ep.host_port
            if ($candidatePort -gt 0 -and (Test-PiWebReachable -HostPort $candidatePort)) {
                $piWebHostPort = $candidatePort
                Write-Host "Attaching to running pi-web in sandbox '$Sandbox' (127.0.0.1:$piWebHostPort -> sandbox:$PiWebPort)."
                $sessionState.piWebHostPort = [int]$piWebHostPort
                Save-SessionState -StateFile $stateFile -State $sessionState
                break
            }
        }
    }

    if ($piWebHostPort -le 0) {
        # Clear any stale published mappings for $PiWebPort before re-publishing.
        if ($sandboxEntry -and $sandboxEntry.ports) {
            $staleSpecs = @(
                $sandboxEntry.ports |
                    Where-Object { [int]$_.sandbox_port -eq $PiWebPort } |
                    ForEach-Object {
                        $proto = if ($_.protocol) { [string]$_.protocol } else { "tcp4" }
                        "$($_.host_port):$($_.sandbox_port)/$proto"
                    } |
                    Select-Object -Unique
            )
            foreach ($spec in $staleSpecs) {
                $null = Invoke-NativeQuiet -FilePath $sbxExe -Arguments @("port", "unpublish", $Sandbox, $spec)
            }
        }

        $piWebBin = Resolve-SandboxPiWebBin -SandboxName $Sandbox
        $null = Invoke-NativeQuiet -FilePath $sbxExe -Arguments @("exec", "--no-progress", $Sandbox, $piWebBin, "stop", "--port", "$PiWebPort")
        $piWebHostPort = Get-FreeLoopbackPort -PreferredPort $PiWebPort
        Write-Host "Starting pi-web inside sandbox '$Sandbox' (127.0.0.1:$piWebHostPort -> sandbox:$PiWebPort)..."
        $piWebProc = Start-BackgroundHostProcess -FilePath $sbxExe -ArgumentList @(
            "exec", "--no-progress", $Sandbox,
            "env",
            "PI_WEB_HOSTNAME=0.0.0.0",
            "PORT=$PiWebPort",
            "PI_WEB_NO_OPEN=1",
            "PI_WEB_SKIP_VERSION_CHECK=1",
            "PI_WEB_ALLOWED_HOSTS=127.0.0.1,localhost,host.docker.internal",
            "PI_WEB_APP_NAME=Pi Web Voice",
            $piWebBin, "--port", "$PiWebPort", "--hostname", "0.0.0.0", "--no-open"
        )
        $children += $piWebProc
        $sessionState.piWebHostPort = [int]$piWebHostPort
        $sessionState.childPids = @($children | ForEach-Object { [int]$_.Id })
        Save-SessionState -StateFile $stateFile -State $sessionState

        & $sbxExe port publish $Sandbox "${piWebHostPort}:${PiWebPort}/tcp4" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "Could not publish sandbox port ${piWebHostPort}:${PiWebPort}/tcp4 for '$Sandbox'."
        }
    }

    # 3. Attach to running local-speech-server container if healthy, else start fresh.
    $tinyAsrAliases = @("tinyasr", "tiny-asr", "telegram-tinyasr", "telegram/tinyasr", "telegrammessenger/tinyasr")
    $isTinyAsr = $tinyAsrAliases -contains $SttModel.Trim().ToLowerInvariant()
    $effectiveSpeechImage = $SpeechImage
    if (-not $isTinyAsr -and $effectiveSpeechImage -eq "ghcr.io/zubtsov/local-speech-server:latest") {
        $effectiveSpeechImage = "ghcr.io/zubtsov/local-speech-server:whisper-cuda"
        Write-Host "STT model '$SttModel' requires faster-whisper; using image '$effectiveSpeechImage' (sharing volume '$speechVolume')."
    }
    $wantsGpu = (-not $isTinyAsr) -or ($effectiveSpeechImage -match "cuda")

    $speechAttached = $false
    $speechInfo = Get-DockerContainerInfo -DockerExe $dockerExe -Name $speechContainer
    if ($speechInfo -and $speechInfo.State -and $speechInfo.State.Running) {
        $existingSpeechPort = Get-ContainerPublishedHostPort -ContainerInfo $speechInfo -PortKey "7900/tcp"
        if ($existingSpeechPort -eq $SpeechPort -and (Wait-HttpOk -Url "http://127.0.0.1:$SpeechPort/healthz" -TimeoutSeconds 2)) {
            Ensure-ContainerOnNetwork -DockerExe $dockerExe -Network $voiceNet -ContainerName $speechContainer -ContainerInfo $speechInfo
            Write-Host "Attaching to running local-speech-server container '$speechContainer' on http://127.0.0.1:$SpeechPort."
            $speechAttached = $true
        }
    }
    if (-not $speechAttached) {
        if ($speechInfo) {
            $null = Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("rm", "-f", $speechContainer)
        }
        $useGpu = $wantsGpu -and (-not $NoGpu) -and (Test-HostNvidiaGpu)
        $speechBaseArgs = @(
            "run", "-d", "--rm",
            "--name", $speechContainer,
            "--network", $voiceNet,
            "-p", "127.0.0.1:${SpeechPort}:7900",
            "-v", "${speechVolume}:/data"
        )
        $speechTailArgs = @(
            $effectiveSpeechImage,
            "--stt-model", $SttModel,
            "--tts-engine", $TtsEngine
        )
        $speechStarted = $false
        if ($useGpu) {
            Write-Host "Starting local-speech-server container on http://127.0.0.1:$SpeechPort with host GPU (STT=$SttModel, TTS=$TtsEngine, volume=$speechVolume)..."
            if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments ($speechBaseArgs + @("--gpus", "all") + $speechTailArgs)) -eq 0) {
                $speechStarted = $true
            } else {
                Write-Warning "GPU passthrough failed; retrying local-speech-server container on CPU."
                $null = Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("rm", "-f", $speechContainer)
            }
        }
        if (-not $speechStarted) {
            Write-Host "Starting local-speech-server container on http://127.0.0.1:$SpeechPort on CPU (STT=$SttModel, TTS=$TtsEngine, volume=$speechVolume)..."
            if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments ($speechBaseArgs + $speechTailArgs)) -ne 0) {
                throw "Could not start local-speech-server container ($effectiveSpeechImage)."
            }
        }
    }

    # 4. Attach to running pi-web-voice gateway container if matching and healthy, else start fresh.
    $expectedPiWebUrl = "http://host.docker.internal:$piWebHostPort"
    $expectedSpeechUrl = "http://${speechContainer}:7900"
    $voiceAttached = $false
    $voiceInfo = Get-DockerContainerInfo -DockerExe $dockerExe -Name $voiceContainer
    if ($voiceInfo -and $voiceInfo.State -and $voiceInfo.State.Running) {
        $existingUiPort = Get-ContainerPublishedHostPort -ContainerInfo $voiceInfo -PortKey "7860/tcp"
        $existingPiWebUrl = Get-ContainerCmdArgValue -ContainerInfo $voiceInfo -FlagName "--pi-web-url"
        $existingSpeechUrl = Get-ContainerCmdArgValue -ContainerInfo $voiceInfo -FlagName "--speech-server-url"
        if (
            $existingUiPort -eq $UiPort -and
            $existingPiWebUrl -eq $expectedPiWebUrl -and
            $existingSpeechUrl -eq $expectedSpeechUrl -and
            (Wait-HttpOk -Url "http://127.0.0.1:$UiPort/healthz" -TimeoutSeconds 2)
        ) {
            Ensure-ContainerOnNetwork -DockerExe $dockerExe -Network $voiceNet -ContainerName $voiceContainer -ContainerInfo $voiceInfo
            Write-Host "Attaching to running pi-web-voice container '$voiceContainer' on $uiUrl (Ctrl+C or close window to stop)..."
            $voiceAttached = $true
        }
    }
    if (-not $voiceAttached) {
        if ($voiceInfo) {
            $null = Invoke-NativeQuiet -FilePath $dockerExe -Arguments @("rm", "-f", $voiceContainer)
        }
        Write-Host "Starting pi-web-voice container for sandbox '$Sandbox' on $uiUrl (Ctrl+C or close window to stop)..."
        $voiceRunArgs = @(
            "run", "-d", "--rm",
            "--name", $voiceContainer,
            "--network", $voiceNet,
            "--add-host=host.docker.internal:host-gateway",
            "-p", "127.0.0.1:${UiPort}:7860",
            "-v", "${voiceVolume}:/data",
            $VoiceImage,
            "--pi-web-url", $expectedPiWebUrl,
            "--sandbox-label", $Sandbox,
            "--speech-server-url", $expectedSpeechUrl,
            "--stt-model", $SttModel,
            "--tts-engine", $TtsEngine
        )
        if ((Invoke-NativeQuiet -FilePath $dockerExe -Arguments $voiceRunArgs) -ne 0) {
            throw "Could not start pi-web-voice container ($VoiceImage)."
        }
    }

    $logArgs = if ($voiceAttached) { @("logs", "-f", "--tail", "25", $voiceContainer) } else { @("logs", "-f", $voiceContainer) }
    $voiceLogProc = Start-BackgroundHostProcess -FilePath $dockerExe -ArgumentList $logArgs
    $children += $voiceLogProc
    $sessionState.childPids = @($children | ForEach-Object { [int]$_.Id })
    Save-SessionState -StateFile $stateFile -State $sessionState

    if (-not $NoOpen) {
        $healthDeadline = (Get-Date).AddSeconds(60)
        while (-not $voiceLogProc.HasExited -and (Get-Date) -lt $healthDeadline) {
            if (Test-HttpOk -Url "http://127.0.0.1:$UiPort/healthz" -TimeoutSec 1) { break }
            Start-Sleep -Milliseconds 300
        }
        if (Test-DockerContainerRunning -DockerExe $dockerExe -Name $voiceContainer) {
            Start-Process $uiUrl
        }
    }

    try {
        if (-not [Console]::IsInputRedirected) {
            [Console]::TreatControlCAsInput = $true
            $treatCtrlCAsInput = $true
        }
    } catch {
        $treatCtrlCAsInput = $false
    }

    $stopRequested = $false
    while (-not $stopRequested) {
        if ($voiceLogProc.HasExited) {
            if (-not (Test-DockerContainerRunning -DockerExe $dockerExe -Name $voiceContainer)) {
                break
            }
            $voiceLogProc = Start-BackgroundHostProcess -FilePath $dockerExe -ArgumentList @("logs", "-f", "--tail", "0", $voiceContainer)
            $children += $voiceLogProc
            $sessionState.childPids = @($children | ForEach-Object { [int]$_.Id })
            Save-SessionState -StateFile $stateFile -State $sessionState
        }
        if ($treatCtrlCAsInput) {
            try {
                while ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    if (($key.Modifiers -band [ConsoleModifiers]::Control) -and $key.Key -eq [ConsoleKey]::C) {
                        $stopRequested = $true
                        break
                    }
                }
            } catch {
                $treatCtrlCAsInput = $false
            }
        }
        if (-not $stopRequested) {
            Start-Sleep -Milliseconds 150
        }
    }
} finally {
    if ($treatCtrlCAsInput) {
        try { [Console]::TreatControlCAsInput = $false } catch {}
    }
    $cleanupCompleted = $false
    try {
        if ((Test-Path -LiteralPath $cleanupScript) -and (Test-Path -LiteralPath $stateFile)) {
            & $cleanupScript -StateFile $stateFile -GraceSeconds 2
        }
    } catch {}
    if ($doneFile -and (Test-Path -LiteralPath $doneFile)) {
        $cleanupCompleted = $true
    }
    if ($cleanupCompleted) {
        if ($watchdogPid -gt 0) {
            Stop-Process -Id $watchdogPid -Force -ErrorAction SilentlyContinue
        }
        if ($runDir -and (Test-Path -LiteralPath $runDir)) {
            Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    } elseif ((Test-Path -LiteralPath $cleanupScript) -and (Test-Path -LiteralPath $stateFile)) {
        # Inline cleanup did not finish (e.g., interrupted by double Ctrl+C); run detached cleanup now.
        try {
            $null = Start-DetachedCleanup -CleanupScript $cleanupScript -StateFile $stateFile -WatchPid 0
        } catch {}
    }
}
