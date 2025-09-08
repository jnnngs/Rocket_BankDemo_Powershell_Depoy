Clear-Host

# --- Verify Enterprise Server environment ---
function Check-MFEnvironment {
    $mfsecrets = Get-Command mfsecretsadmin.exe -ErrorAction SilentlyContinue
    $casstart  = Get-Command casstart.exe -ErrorAction SilentlyContinue

    if (-not $mfsecrets -or -not $casstart) {
        Write-Host "❌ Enterprise Server tools not found in PATH." -ForegroundColor Red
        Write-Host "⚠️ Please re-launch this script from the 'Enterprise Server Command Prompt' provided by Rocket Software." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "TIP: Start Menu → Rocket Software → Enterprise Server → Enterprise Server Command Prompt"
        exit 1
    }

    Write-Host "✅ Enterprise Server environment detected."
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
            Write-Host "⚠️ Windows Installer service not found." -ForegroundColor Red
        } elseif ($svc.Status -ne "Running") {
            try {
                Start-Service -Name msiserver -ErrorAction Stop
                Write-Host "✅ Windows Installer service started."
            } catch {
                Write-Warning "⚠️ Could not start Windows Installer service. Try running PowerShell as Administrator."
            }
        } else {
            Write-Host "✅ Windows Installer service is already running."
        }
    } catch {
        Write-Warning "⚠️ Unable to verify Windows Installer service: $_"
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
        Write-Host "✅ Python 3.12 installed. Please restart PowerShell and rerun the script."
        exit 0
    } catch {
        Write-Error "❌ Unable to install Python automatically. Please install manually from https://www.python.org/downloads/windows/"
        exit 1
    }
}

# --- Detect or install Git ---
function Ensure-Git {
    if (Get-Command git -ErrorAction SilentlyContinue) {
        Write-Host "✅ Git is already installed."
    } else {
        Write-Host "Git not found. Attempting to install with winget..."
        try {
            winget install -e --id Git.Git
            Write-Host "✅ Git installed. Please restart PowerShell and rerun the script."
            exit 0
        } catch {
            Write-Error "❌ Unable to install Git automatically. Please install from https://git-scm.com/downloads"
            exit 1
        }
    }
}

# --- Install Python dependencies ---
function Install-Dependencies {
    param([string]$scriptDir)
    Write-Host "📦 Installing required Python packages (requests, pyyaml, psutil, psycopg2-binary)..."
    Push-Location $scriptDir
    & $pythonExe -m pip install --upgrade pip
    & $pythonExe -m pip install requests pyyaml psutil psycopg2-binary
    Pop-Location
}

# --- Store creds in mfsecrets and update mfsecrets_login.json ---
function Update-Config-Creds {
    param([string]$optionsDir, [string]$user, [string]$password)

    if (-not (Test-Path $optionsDir)) {
        Write-Host "⚠️ Could not find options directory: $optionsDir" -ForegroundColor Red
        return
    }

    # Prepare secrets vault
    $secretsDir = Join-Path $env:TEMP "mfsecrets"
    if (-not (Test-Path $secretsDir)) { New-Item -ItemType Directory -Path $secretsDir | Out-Null }
    $secretsFile = Join-Path $secretsDir "escwa_secrets.json"
    $secretsLocation = "escwa_test"

    # Build JSON for creds
    $secretsJson = @{ mfUser = $user; mfPassword = $password } | ConvertTo-Json -Depth 3

    Write-Host "🔎 Debug: Writing the following JSON to secrets file:" -ForegroundColor Cyan
    Write-Host $secretsJson -ForegroundColor White

    # Write creds into temp secrets JSON (ASCII = no BOM)
    $secretsJson | Set-Content -Path $secretsFile -Encoding ASCII

    # Overwrite vault secret from file
    & mfsecretsadmin.exe write $secretsLocation $secretsFile -file -overwrite
    Write-Host "🔐 Credentials stored in secrets vault at location '$secretsLocation'"

    # Debug: read back the vault to confirm
    Write-Host "📖 Debug: Reading back secret from vault..." -ForegroundColor Cyan
    & mfsecretsadmin.exe read $secretsLocation

    # Create mfsecrets_login.json in options dir
    $secretsConfigFile = Join-Path $optionsDir "mfsecrets_login.json"
    @{ location = $secretsLocation } | ConvertTo-Json | Set-Content -Path $secretsConfigFile -Encoding ASCII
    Write-Host "✅ Created/updated $secretsConfigFile with location: $secretsLocation"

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
            Write-Host "✅ ESCWA login verified for user $user" -ForegroundColor Green
        } else {
            Write-Host "⚠️ ESCWA login returned no response" -ForegroundColor Yellow
            throw "ESCWA login test failed."
        }
    }
    catch {
        Write-Host "❌ ESCWA login failed: $($_.Exception.Message)" -ForegroundColor Red
        throw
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
        "B. Back to main menu"
        "Q. Quit"
        ""
        $choice = Read-Host "Please choose an option"

        switch ($choice.ToUpper()) {
            "1" {
                if (Test-Path $cloneDir) {
                    Write-Host "⚠️ Folder already exists: $cloneDir"
                } else {
                    git clone $repoUrl $bankDemoRoot 2>&1 | ForEach-Object { Write-Host $_ }
                    Write-Host "✅ Cloned BankDemo into $bankDemoRoot"
                }
                Pause
            }
            "2" {
                if (Test-Path $cloneDir) {
                    Remove-Item -Recurse -Force $cloneDir
                    Write-Host "🗑️ Removed $cloneDir"
                } else {
                    Write-Host "⚠️ Folder not found: $cloneDir"
                }
                Pause
            }
            "3" {
                if (Test-Path $configFile) {
                    $user     = Read-Host "Enter ESCWA username"
                    $password = Read-Host "Enter ESCWA password" -AsSecureString
                    $plainPwd = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
                        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
                    )

                    Update-Config-Creds -optionsDir $optionsDir -user $user -password $plainPwd

                    Write-Host "🚀 Provisioning region with config $configFile..."
                    Push-Location $scriptDir
                    $env:PYTHONPATH = $scriptDir
                    & $pythonExe "MF_Provision_Region.py" $ConfigArg
                    Pop-Location
                } else {
                    Write-Host "⚠️ Config file not found: $configFile" -ForegroundColor Red
                }
                Pause
            }
            "4" {
                if (Test-Path $configFile) {
                    $user     = Read-Host "Enter ESCWA username"
                    $password = Read-Host "Enter ESCWA password" -AsSecureString
                    $plainPwd = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
                        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($password)
                    )

                    Update-Config-Creds -optionsDir $optionsDir -user $user -password $plainPwd

                    Write-Host "🛑 Removing region defined in $configFile..."
                    Push-Location $scriptDir
                    $env:PYTHONPATH = $scriptDir
                    & $pythonExe "MF_Provision_Region.py" $ConfigArg remove
                    Pop-Location
                } else {
                    Write-Host "⚠️ Config file not found: $configFile"
                }
                Pause
            }
            "5" {
                Install-Dependencies $scriptDir
                Write-Host "✅ Dependencies installed/updated."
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
            Write-Host "✅ Dependencies installed/updated for all demos."
            Pause
        }
        "Q" { exit }
        default { Write-Host "Invalid choice"; Pause }
    }
} while ($true)
