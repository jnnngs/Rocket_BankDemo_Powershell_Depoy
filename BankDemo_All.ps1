[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='High')]
param(
    [ValidateSet('vsam','VSAM_Postgres','SQL_Postgres','hacloud')]
    [string]$Demo,
    [ValidateSet('clone','clean','deps','provision','remove','validate')]
    [string]$Action,
    [string]$User,
    [string]$Password
)

Clear-Host

# --- Verify Enterprise Server environment ---
function Check-MFEnvironment {
    $mfsecrets = Get-Command mfsecretsadmin.exe -ErrorAction SilentlyContinue
    $casstart  = Get-Command casstart.exe -ErrorAction SilentlyContinue

    if (-not $mfsecrets -or -not $casstart) {
        Write-Host "ERROR: Enterprise Server tools not found in PATH." -ForegroundColor Red
        Write-Host "WARNING: Please re-launch this script from the 'Enterprise Server Command Prompt' provided by Rocket Software." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "TIP: Start Menu -> Rocket Software -> Enterprise Server -> Enterprise Server Command Prompt"
        exit 1
    }

    Write-Host "Enterprise Server environment detected."
}

Check-MFEnvironment

$repoUrl      = "https://github.com/RocketSoftwareCOBOLandMainframe/BankDemo.git"
$bankDemoRoot = Join-Path $HOME "BankDemo"

# --- Ensure Windows Installer service is running ---
function Ensure-MSIEnabled {
    Write-Host "Checking Windows Installer service..."
    try {
        $svc = Get-Service -Name msiserver -ErrorAction SilentlyContinue
        if ($null -eq $svc) {
            Write-Host "WARNING: Windows Installer service not found." -ForegroundColor Red
        } elseif ($svc.Status -ne "Running") {
            try {
                Start-Service -Name msiserver -ErrorAction Stop
                Write-Host "Windows Installer service started."
            } catch {
                Write-Warning "WARNING: Could not start Windows Installer service. Try running PowerShell as Administrator."
            }
        } else {
            Write-Host "Windows Installer service is already running."
        }
    } catch {
        Write-Warning "WARNING: Unable to verify Windows Installer service: $_"
    }
}

# --- Detect or install Python ---
function Get-PythonExe {
    $python = (Get-Command python.exe -ErrorAction SilentlyContinue)
    if ($python -and ($python.Source -notlike "*AppInstaller*")) { return "python" }
    if (Get-Command py.exe -ErrorAction SilentlyContinue) { return "py -3" }
    $python3 = (Get-Command python3.exe -ErrorAction SilentlyContinue)
    if ($python3 -and ($python3.Source -notlike "*AppInstaller*")) { return "python3" }

    Write-Host "Python 3 not found. Attempting to install with winget..."
    try {
        winget install -e --id Python.Python.3.12
        Write-Host "Python 3.12 installed. Please restart PowerShell and rerun the script."
        exit 0
    } catch {
        Write-Error "Unable to install Python automatically. Please install manually from https://www.python.org/downloads/windows/"
        exit 1
    }
}

# --- Detect or install Git ---
function Ensure-Git {
    if (Get-Command git -ErrorAction SilentlyContinue) {
        Write-Host "Git is already installed."
    } else {
        Write-Host "Git not found. Attempting to install with winget..."
        try {
            winget install -e --id Git.Git
            Write-Host "Git installed. Please restart PowerShell and rerun the script."
            exit 0
        } catch {
            Write-Error "Unable to install Git automatically. Please install from https://git-scm.com/downloads"
            exit 1
        }
    }
}

# --- Install Python dependencies ---
function Install-Dependencies {
    param([string]$scriptDir)
    Write-Host "Installing required Python packages (requests, pyyaml, psutil, psycopg2-binary)..."
    Push-Location $scriptDir
    & $pythonExe -m pip install --upgrade pip
    & $pythonExe -m pip install requests pyyaml psutil psycopg2-binary
    Pop-Location
}

# --- Validate and (optionally) escape password characters ---
function Validate-Password {
    param([string]$Password)

    if ([string]::IsNullOrEmpty($Password)) { throw 'Password cannot be empty.' }
    if ($Password.Length -gt 256) { throw 'Password is too long ( >256 ).' }
    if ($Password -match '[\x00-\x1F]') { throw 'Password contains control (non-printable) characters.' }
    return $Password
}

# Escape a string for safe inline JSON construction (not used with ConvertTo-Json, provided for future use)
function Escape-JsonString {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    $Text = $Text -replace '\\','\\\\'
    $Text = $Text -replace '"','\\"'
    $Text = $Text -replace "`r",'\\r'
    $Text = $Text -replace "`n",'\\n'
    $Text = $Text -replace "`t",'\\t'
    return $Text
}

# Ensure ESCWA HTTP headers in the cloned Python scripts include matching Origin and Referer
function Ensure-ESCWAHeaders {
    param([string]$scriptDir)

    try {
        $utilitiesFile = Join-Path $scriptDir "utilities\misc.py"
        if (-not (Test-Path $utilitiesFile)) {
            Write-Host "WARNING: Could not find utilities\\misc.py at $utilitiesFile" -ForegroundColor Yellow
            return
        }

        $content = Get-Content -Path $utilitiesFile -Raw
        $pattern = 'def\s+create_headers\s*\([^)]*\):\s*.*?return\s+headers'
        $replacementLines = @(
            "def create_headers(requested_with, ip_address):",
            "    headers = {",
            "        'accept': 'application/json',",
            "        'X-Requested-With': 'XMLHttpRequest',",
            "        'Content-Type': 'application/json',",
            "        'Origin': 'http://{}:10086'.format(ip_address),",
            "        'Referer': 'http://{}:10086/'.format(ip_address)",
            "    }",
            "",
            "    return headers"
        )
        $replacement = ($replacementLines -join "`r`n")

        $newContent = [regex]::Replace($content, $pattern, $replacement, [System.Text.RegularExpressions.RegexOptions]::Singleline)
        if ($newContent -ne $content) {
            Set-Content -Path $utilitiesFile -Value $newContent -Encoding UTF8
            Write-Host "Updated ESCWA headers in $utilitiesFile" -ForegroundColor Green
        } else {
            Write-Host "ESCWA headers already up to date in $utilitiesFile" -ForegroundColor Cyan
        }
    } catch {
        Write-Host "WARNING: Failed to update ESCWA headers: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# --- Store creds in mfsecrets and update mfsecrets_login.json ---
function Update-Config-Creds {
    param([string]$optionsDir, [string]$user, [string]$password)

    if (-not (Test-Path $optionsDir)) {
        Write-Host "ERROR: Could not find options directory: $optionsDir" -ForegroundColor Red
        return
    }

    # Prepare secrets vault
    $secretsDir = Join-Path $env:TEMP "mfsecrets"
    if (-not (Test-Path $secretsDir)) { New-Item -ItemType Directory -Path $secretsDir | Out-Null }
    $secretsFile = Join-Path $secretsDir "escwa_secrets.json"
    $secretsLocation = "escwa_test"

    # Build JSON for creds (ConvertTo-Json safely escapes quotes)
    $secretsJson = @{ mfUser = $user; mfPassword = $password } | ConvertTo-Json -Depth 3

    # Mask password for debug output
    $maskedDisplay = @{ mfUser = $user; mfPassword = ('*' * [Math]::Min($password.Length,8)) } | ConvertTo-Json -Depth 3
    Write-Host "Debug: Writing (masked) JSON to secrets file:" -ForegroundColor Cyan
    Write-Host $maskedDisplay -ForegroundColor White

    # Write creds into temp secrets JSON (ASCII = no BOM)
    $secretsJson | Set-Content -Path $secretsFile -Encoding ASCII

    # Overwrite vault secret from file
    & mfsecretsadmin.exe write $secretsLocation $secretsFile -file -overwrite
    Write-Host "Credentials stored in secrets vault at location '$secretsLocation'"

    # Debug: read back the vault to confirm
    Write-Host "Debug: Reading back secret from vault..." -ForegroundColor Cyan
    & mfsecretsadmin.exe read $secretsLocation | ForEach-Object { $_ -replace '"mfPassword"\s*:\s*".*?"', '"mfPassword": "***"' }

    # Create mfsecrets_login.json in options dir
    $secretsConfigFile = Join-Path $optionsDir "mfsecrets_login.json"
    # Python expects the key name 'login_location'
    @{ login_location = $secretsLocation } | ConvertTo-Json | Set-Content -Path $secretsConfigFile -Encoding ASCII
    Write-Host "Created/updated $secretsConfigFile with location: $secretsLocation"

    # --- Test ESCWA logon immediately ---
    try {
        $headers = New-Object "System.Collections.Generic.Dictionary[[String],[String]]"
        $headers.Add("accept", "application/json")
        $headers.Add("Content-Type", "application/json")
        $headers.Add("X-Requested-With", "XMLHttpRequest")
        # ESCWA checks that Host and Origin match exactly (incl. port)
        $headers.Add("Origin", "http://localhost:10086")
        # Optional but harmless: set Referer to the same origin
        $headers.Add("Referer", "http://localhost:10086/")

        $resp = Invoke-RestMethod -Uri "http://localhost:10086/logon" `
            -Method Post `
            -Headers $headers `
            -Body $secretsJson

        if ($resp) {
            Write-Host "ESCWA login verified for user $user" -ForegroundColor Green
        } else {
            Write-Host "WARNING: ESCWA login returned no response" -ForegroundColor Yellow
            throw "ESCWA login test failed."
        }
    }
    catch {
        Write-Host "ERROR: ESCWA login failed: $($_.Exception.Message)" -ForegroundColor Red
        throw
    }
}

# Ensure the selected options config file references mfsecrets_login.json
function Ensure-SecretsConfigReference {
    param([string]$configFile, [string]$optionsDir)

    try {
        if (-not (Test-Path $configFile)) { return }
        $json = Get-Content -Raw -Path $configFile | ConvertFrom-Json
        if ($null -eq $json.configuration_files) { return }

        $expected = "mfsecrets_login.json"
        $current = $json.configuration_files.secrets_config
        if ($current -ne $expected) {
            $json.configuration_files.secrets_config = $expected
            $json | ConvertTo-Json -Depth 8 | Set-Content -Path $configFile -Encoding ASCII
            Write-Host "Updated secrets_config in $configFile to $expected" -ForegroundColor Green
        } else {
            Write-Host "secrets_config already points to $expected" -ForegroundColor Cyan
        }
    } catch {
        Write-Host "WARNING: Failed to update secrets_config: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# Add verbose request/response logging to Python ESCWA client
function Ensure-ESCWADebugLogging {
    param([string]$scriptDir)

    try {
        $escwaFile = Join-Path $scriptDir "ESCWA\escwa_session.py"
        if (-not (Test-Path $escwaFile)) {
            Write-Host "WARNING: Could not find ESCWA\\escwa_session.py at $escwaFile" -ForegroundColor Yellow
            return
        }

        $content = Get-Content -Path $escwaFile -Raw

        # Insert logging around HTTP calls if not already present
        $replaced = $false

        $postPattern = 'res = self\._session\.post\(uri, headers=req_headers, json=request_body\)'
        if ($content -notmatch 'HTTP POST .* ->') {
            $content = $content -replace $postPattern, "write_log('HTTP POST {} Origin={} Referer={} XRW={}'.format(uri, req_headers.get('Origin'), req_headers.get('Referer'), req_headers.get('X-Requested-With')))`n            try:`n                _safe = None`n                if isinstance(request_body, dict):`n                    _safe = dict(request_body)`n                    if 'mfPassword' in _safe:`n                        _safe['mfPassword'] = '***'`n                write_log('HTTP POST payload: {}'.format(_safe if _safe is not None else '<non-dict body>'))`n            except Exception as _e:`n                pass`n            res = self._session.post(uri, headers=req_headers, json=request_body)`n            write_log('HTTP POST {} -> {} {}'.format(uri, res.status_code, res.reason))`n            try:`n                _sent = dict(getattr(res, 'request').headers) if getattr(res, 'request') else {}`n                if 'Authorization' in _sent:`n                    _sent['Authorization'] = '***'`n                write_log('HTTP POST sent headers: {}'.format(_sent))`n            except Exception:`n                pass`n            if res.status_code != 200:`n                try:`n                    write_log('HTTP POST response body: {}'.format(res.text))`n                except Exception:`n                    pass"
            $replaced = $true
        }

        $getPattern = 'res = self\._session\.get\(uri, headers=req_headers, params=params\)'
        if ($content -notmatch 'HTTP GET .* ->') {
            $content = $content -replace $getPattern, "write_log('HTTP GET {} Origin={} Referer={}'.format(uri, req_headers.get('Origin'), req_headers.get('Referer')))`n            res = self._session.get(uri, headers=req_headers, params=params)`n            write_log('HTTP GET {} -> {} {}'.format(uri, res.status_code, res.reason))"
            $replaced = $true
        }

        $putPattern = 'res = self\._session\.put\(uri, headers=req_headers, json=request_body\)'
        if ($content -notmatch 'HTTP PUT .* ->') {
            $content = $content -replace $putPattern, "write_log('HTTP PUT {} Origin={} Referer={}'.format(uri, req_headers.get('Origin'), req_headers.get('Referer')))`n            res = self._session.put(uri, headers=req_headers, json=request_body)`n            write_log('HTTP PUT {} -> {} {}'.format(uri, res.status_code, res.reason))"
            $replaced = $true
        }

        $delPattern = 'res = self\._session\.delete\(uri, headers=req_headers\)'
        if ($content -notmatch 'HTTP DELETE .* ->') {
            $content = $content -replace $delPattern, "write_log('HTTP DELETE {} Origin={} Referer={}'.format(uri, req_headers.get('Origin'), req_headers.get('Referer')))`n            res = self._session.delete(uri, headers=req_headers)`n            write_log('HTTP DELETE {} -> {} {}'.format(uri, res.status_code, res.reason))"
            $replaced = $true
        }

        if ($replaced) {
            Set-Content -Path $escwaFile -Value $content -Encoding UTF8
            Write-Host "Enabled verbose ESCWA HTTP logging in $escwaFile" -ForegroundColor Green
        } else {
            Write-Host "ESCWA HTTP logging already present in $escwaFile" -ForegroundColor Cyan
        }
    } catch {
        Write-Host "WARNING: Failed to enable ESCWA debug logging: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# Ensure the selected options config ip_address matches ESCWA host (use 'localhost')
function Ensure-ConfigIpAddress {
    param([string]$configFile)

    try {
        if (-not (Test-Path $configFile)) { return }
        $json = Get-Content -Raw -Path $configFile | ConvertFrom-Json
        $desired = "localhost"
        if ($json.ip_address -ne $desired) {
            $json.ip_address = $desired
            $json | ConvertTo-Json -Depth 8 | Set-Content -Path $configFile -Encoding ASCII
            Write-Host "Updated ip_address in $configFile to $desired" -ForegroundColor Green
        } else {
            Write-Host "ip_address already set to $desired" -ForegroundColor Cyan
        }
    } catch {
        Write-Host "WARNING: Failed to update ip_address: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# --- Helper: Remove clone directory with confirmation ---
function Remove-CloneDirectory {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        Write-Host "WARNING: Folder not found: $Path"
        return
    }
    if ($PSCmdlet.ShouldProcess($Path, "Remove clone directory")) {
        try {
            Remove-Item -Recurse -Force $Path
            Write-Host "Removed $Path"
        } catch {
            Write-Host "ERROR: Failed to remove ${Path}: $($_.Exception.Message)" -ForegroundColor Red
        }
    }
}

# --- Optional: Validate environment & tools without mutating state ---
function Validate-Environment {
    Write-Host "Validating environment..." -ForegroundColor Cyan
    try { Check-MFEnvironment } catch {}
    Ensure-MSIEnabled
    Ensure-Git
    $null = Get-PythonExe

    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Write-Host "winget detected." -ForegroundColor Green
    } else {
        Write-Host "winget not found or blocked. Manual installs may be required." -ForegroundColor Yellow
    }

    # Check ESCWA port/listen
    $escwaOk = $false
    if (Get-Command Test-NetConnection -ErrorAction SilentlyContinue) {
        $tnc = Test-NetConnection -ComputerName localhost -Port 10086 -WarningAction SilentlyContinue
        if ($tnc.TcpTestSucceeded) { $escwaOk = $true }
    }
    if (-not $escwaOk) {
        try {
            $resp = Invoke-WebRequest -Uri "http://localhost:10086/" -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
            if ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 500) { $escwaOk = $true }
        } catch {}
    }
    if ($escwaOk) {
        Write-Host "ESCWA is reachable at http://localhost:10086" -ForegroundColor Green
    } else {
        Write-Host "ESCWA not reachable at http://localhost:10086 (this may be fine before provisioning)" -ForegroundColor Yellow
    }
}

# --- Helper: Prompt for ESCWA credentials and validate ---
function Get-ESCWACredentials {
    try {
        $user     = Read-Host "Enter ESCWA username"
        $password = Read-Host "Enter ESCWA password" -AsSecureString
        $plainPwd = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
        )

        $plainPwd = Validate-Password -Password $plainPwd

        return [PSCustomObject]@{
            User     = $user
            Password = $plainPwd
        }
    }
    catch {
        Write-Host "ERROR: Password validation failed: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }
}

# --- Helper: Ensure Python client + config are aligned ---
function Prepare-ESCWAAndConfig {
    param(
        [Parameter(Mandatory=$true)][string]$ScriptDir,
        [Parameter(Mandatory=$true)][string]$ConfigFile,
        [Parameter(Mandatory=$true)][string]$OptionsDir
    )

    # Ensure the Python ESCWA session sends matching Origin/Referer
    Ensure-ESCWAHeaders -scriptDir $ScriptDir
    # Ensure config references our secrets location file
    Ensure-SecretsConfigReference -configFile $ConfigFile -optionsDir $OptionsDir
    # Ensure config ip_address matches ESCWA host
    Ensure-ConfigIpAddress -configFile $ConfigFile
    # Enable verbose Python HTTP logging
    Ensure-ESCWADebugLogging -scriptDir $ScriptDir
}

# --- Helper: Provision or remove a region (deduplicates submenu items 3/4) ---
function Invoke-RegionAction {
    param(
        [Parameter(Mandatory=$true)][ValidateSet('provision','remove')][string]$Action,
        [Parameter(Mandatory=$true)][string]$ScriptDir,
        [Parameter(Mandatory=$true)][string]$OptionsDir,
        [Parameter(Mandatory=$true)][string]$ConfigFile,
        [Parameter(Mandatory=$true)][string]$ConfigArg
    )

    if (-not (Test-Path $ConfigFile)) {
        Write-Host "ERROR: Config file not found: $ConfigFile" -ForegroundColor Red
        return
    }

    $creds = Get-ESCWACredentials
    if ($null -eq $creds) { Pause; return }

    Update-Config-Creds -optionsDir $OptionsDir -user $creds.User -password $creds.Password

    if ($Action -eq 'provision') {
        Write-Host "Provisioning region with config $ConfigFile..."
    } else {
        Write-Host "Removing region defined in $ConfigFile..."
    }

    Prepare-ESCWAAndConfig -ScriptDir $ScriptDir -ConfigFile $ConfigFile -OptionsDir $OptionsDir

    Push-Location $ScriptDir
    try {
        $env:PYTHONPATH = $ScriptDir
        if ($Action -eq 'remove') {
            & $pythonExe "MF_Provision_Region.py" $ConfigArg remove
        } else {
            & $pythonExe "MF_Provision_Region.py" $ConfigArg
        }
    }
    finally {
        Pop-Location
    }
}

# --- Show main menu ---
function Show-MainMenu {
    Clear-Host
    Write-Host "================ BankDemo Automation Script ================" -ForegroundColor Green
    ""
    Write-Host "Main Menu" -ForegroundColor Green
    ""
    "1: BankDemo VSAM"
    "2: BankDemo VSAM in Postgres (MFDBFH)"
    "3: BankDemo DB2 in Postgres"
    "4: HACloud Session Server"
    "5: Install/Update dependencies for all demos"
    "6: Validate environment"
    "Q: Quit"
    ""
}

# --- Show submenu for a given demo ---
function Show-SubMenu {
    param(
        [string]$Title,
        [string]$ConfigArg,
        [string]$ConfigFileName
    )

    $cloneDir   = $bankDemoRoot
    $scriptDir  = Join-Path $cloneDir "scripts"
    $optionsDir = Join-Path $scriptDir "options"
    $configFile = Join-Path $optionsDir $ConfigFileName

    do {
        Clear-Host
        Write-Host "================ $Title ================" -ForegroundColor Green
        ""
        "1. Clone BankDemo from GitHub"
        "2. Remove local clone folder"
        "3. Provision BankDemo region (requires pre-installed license)"
        "4. Remove BankDemo region"
        "5. Install/Update Python dependencies"
        "6. Update local clone (git pull)"
        "B. Back to main menu"
        "Q. Quit"
        ""
        $choice = Read-Host "Please choose an option"

        switch ($choice.ToUpper()) {
            "1" {
                if (Test-Path $cloneDir) {
                    Write-Host "WARNING: Folder already exists: $cloneDir"
                } else {
                    git clone $repoUrl $bankDemoRoot 2>&1 | ForEach-Object { Write-Host $_ }
                    Write-Host "Cloned BankDemo into $bankDemoRoot"
                }
                Pause
            }
            "2" {
                Remove-CloneDirectory -Path $cloneDir
                Pause
            }
            "3" { Invoke-RegionAction -Action provision -ScriptDir $scriptDir -OptionsDir $optionsDir -ConfigFile $configFile -ConfigArg $ConfigArg; Pause }
            "4" { Invoke-RegionAction -Action remove    -ScriptDir $scriptDir -OptionsDir $optionsDir -ConfigFile $configFile -ConfigArg $ConfigArg; Pause }
            "5" {
                Install-Dependencies $scriptDir
                Write-Host "Dependencies installed/updated."
                Pause
            }
            "6" {
                if (Test-Path $cloneDir) {
                    Push-Location $cloneDir
                    try {
                        git pull 2>&1 | ForEach-Object { Write-Host $_ }
                        Write-Host "Updated local clone at $cloneDir"
                    } catch {
                        Write-Host "ERROR: git pull failed: $($_.Exception.Message)" -ForegroundColor Red
                    } finally {
                        Pop-Location
                    }
                } else {
                    Write-Host "WARNING: Folder not found: $cloneDir"
                }
                Pause
            }
            "B" { return }
            "Q" { exit }
            default { Write-Host "Invalid choice"; Pause }
        }
    } while ($true)
}

# --- Run pre-checks ---
Ensure-MSIEnabled
$pythonExe = Get-PythonExe
Ensure-Git

# --- Non-interactive mode (skip menus if provided) ---
# Allow validation without specifying a demo
if ($PSBoundParameters.ContainsKey('Action') -and $Action -eq 'validate') {
    Validate-Environment
    return
}

if ($PSBoundParameters.ContainsKey('Demo') -and $PSBoundParameters.ContainsKey('Action')) {
    $cfgMap = @{
        'vsam'          = @{ Arg='vsam';           File='vsam.json' }
        'VSAM_Postgres' = @{ Arg='VSAM_Postgres';  File='VSAM_Postgres.json' }
        'SQL_Postgres'  = @{ Arg='SQL_Postgres';   File='SQL_Postgres.json' }
        'hacloud'       = @{ Arg='hacloud';        File='hacloud.json' }
    }
    $meta = $cfgMap[$Demo]
    if (-not $meta) { throw "Unknown demo: $Demo" }

    $cloneDir   = $bankDemoRoot
    $scriptDir  = Join-Path $cloneDir "scripts"
    $optionsDir = Join-Path $scriptDir "options"
    $configFile = Join-Path $optionsDir $($meta.File)

    switch ($Action) {
        'clone' {
            if (Test-Path $cloneDir) {
                Write-Host "Folder already exists: $cloneDir"
            } else {
                git clone $repoUrl $bankDemoRoot 2>&1 | ForEach-Object { Write-Host $_ }
                Write-Host "Cloned BankDemo into $bankDemoRoot"
            }
        }
        'clean' {
            Remove-CloneDirectory -Path $cloneDir
        }
        'deps' {
            Install-Dependencies $scriptDir
        }
        'provision' {
            if ($User -and $Password) {
                Update-Config-Creds -optionsDir $optionsDir -user $User -password (Validate-Password -Password $Password)
            }
            Invoke-RegionAction -Action provision -ScriptDir $scriptDir -OptionsDir $optionsDir -ConfigFile $configFile -ConfigArg $($meta.Arg)
        }
        'remove' {
            if ($User -and $Password) {
                Update-Config-Creds -optionsDir $optionsDir -user $User -password (Validate-Password -Password $Password)
            }
            Invoke-RegionAction -Action remove -ScriptDir $scriptDir -OptionsDir $optionsDir -ConfigFile $configFile -ConfigArg $($meta.Arg)
        }
        'validate' {
            Validate-Environment
        }
    }
    return
}

# --- Main loop ---
do {
    Show-MainMenu
    $mainChoice = Read-Host "Please choose an option"
    switch ($mainChoice.ToUpper()) {
        "1" { Show-SubMenu "BankDemo VSAM" "vsam" "vsam.json" }
        "2" { Show-SubMenu "BankDemo VSAM in Postgres (MFDBFH)" "VSAM_Postgres" "VSAM_Postgres.json" }
        "3" { Show-SubMenu "BankDemo DB2 in Postgres" "SQL_Postgres" "SQL_Postgres.json" }
        "4" { Show-SubMenu "HACloud Session Server" "hacloud" "hacloud.json" }
        "5" {
            $scriptDir = Join-Path $bankDemoRoot "scripts"
            Install-Dependencies $scriptDir
            Write-Host "Dependencies installed/updated for all demos."
            Pause
        }
        "6" {
            Validate-Environment
            Pause
        }
        "Q" { exit }
        default { Write-Host "Invalid choice"; Pause }
    }
} while ($true)
