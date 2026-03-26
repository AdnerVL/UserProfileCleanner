# Remote-CleanProfiles.ps1
# Usage: .\Remote-CleanProfiles.ps1 -ComputerName PCB
# Uses PsExec64 to run PowerShell commands on the remote PC. No files copied. No WinRM.

param(
    [Parameter(Mandatory = $true)]
    [string]$ComputerName,

    [Parameter(Mandatory = $false)]
    [string]$PsExecPath = ".\PsExec64.exe",

    [Parameter(Mandatory = $false)]
    [int]$InactiveDays = 30
)

# --- Validate PsExec64 exists ---
if (-not (Test-Path $PsExecPath)) {
    Write-Host "Error: PsExec64.exe not found at '$PsExecPath'" -ForegroundColor Red
    exit 1
}

# --- Test remote connectivity ---
Write-Host "Testing connection to $ComputerName..." -ForegroundColor Cyan
if (-not (Test-Connection -ComputerName $ComputerName -Count 2 -Quiet)) {
    Write-Host "Error: Cannot reach $ComputerName" -ForegroundColor Red
    exit 1
}
Write-Host "Connection OK.`n" -ForegroundColor Green

# ============================================================================
# Helper: Run a PowerShell scriptblock on the remote PC via PsExec64
#         Encodes as Base64 so no files are copied, no escaping nightmares.
#         Returns stdout lines as a string array.
# ============================================================================
function Invoke-RemotePsExec {
    param(
        [string]$Computer,
        [string]$PsExec,
        [string]$ScriptBlock
    )

    # Encode the script as Base64 for -EncodedCommand
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($ScriptBlock)
    $encoded = [Convert]::ToBase64String($bytes)

    $tempOut = Join-Path $env:TEMP "psexec_stdout_$([guid]::NewGuid().ToString('N')).txt"
    $tempErr = Join-Path $env:TEMP "psexec_stderr_$([guid]::NewGuid().ToString('N')).txt"

    try {
        $proc = Start-Process -FilePath $PsExec -ArgumentList @(
            "\\$Computer",
            "-s",                   # Run as SYSTEM on remote
            "-accepteula",
            "-nobanner",
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-EncodedCommand", $encoded
        ) -Wait -PassThru -NoNewWindow `
          -RedirectStandardOutput $tempOut `
          -RedirectStandardError $tempErr

        $stdout = @()
        if (Test-Path $tempOut) {
            $stdout = Get-Content $tempOut
        }

        $stderr = ""
        if (Test-Path $tempErr) {
            $stderr = Get-Content $tempErr -Raw
        }

        return @{
            ExitCode = $proc.ExitCode
            Output   = $stdout
            Error    = $stderr
        }
    } finally {
        Remove-Item $tempOut -Force -ErrorAction SilentlyContinue
        Remove-Item $tempErr -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================================
# PHASE 1: SCAN — Run discovery on remote PC, get CSV-like output back
# ============================================================================

Write-Host "Scanning for inactive numeric users on $ComputerName via PsExec..." -ForegroundColor Cyan

$scanScript = @"
`$cutoff = (Get-Date).AddDays(-$InactiveDays)
`$currentUser = `$env:USERNAME
`$pattern = '^\d{4}[a-zA-Z]?$'

Get-ChildItem "C:\Users" -Directory | Where-Object {
    `$_.Name -match `$pattern -and
    `$_.Name -ne `$currentUser -and
    `$_.Name -notin @('Public','Default','All Users','Default User')
} | ForEach-Object {
    `$userPath = `$_.FullName
    `$username = `$_.Name
    `$mostRecent = `$null

    `$recentPath = "`$userPath\AppData\Roaming\Microsoft\Windows\Recent"
    if (Test-Path `$recentPath) {
        `$r = Get-ChildItem `$recentPath -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (`$r) { `$mostRecent = `$r.LastWriteTime }
    }

    `$tempPath = "`$userPath\AppData\Local\Temp"
    if (Test-Path `$tempPath) {
        `$t = Get-ChildItem `$tempPath -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (`$t -and (`$t.LastWriteTime -gt `$mostRecent)) { `$mostRecent = `$t.LastWriteTime }
    }

    `$explorerPath = "`$userPath\AppData\Local\Microsoft\Windows\Explorer"
    if (Test-Path `$explorerPath) {
        `$e = Get-ChildItem `$explorerPath -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (`$e -and (`$e.LastWriteTime -gt `$mostRecent)) { `$mostRecent = `$e.LastWriteTime }
    }

    if (`$mostRecent -and `$mostRecent -lt `$cutoff) {
        `$days = [math]::Round(((Get-Date) - `$mostRecent).TotalDays, 0)
        Write-Output "PROFILE|`$username|`$userPath|`$(`$mostRecent.ToString('yyyy-MM-dd HH:mm:ss'))|`$days"
    }
}
"@

$scanResult = Invoke-RemotePsExec -Computer $ComputerName -PsExec $PsExecPath -ScriptBlock $scanScript

if ($scanResult.ExitCode -ne 0) {
    Write-Host "Warning: PsExec scan exited with code $($scanResult.ExitCode)" -ForegroundColor Yellow
    if ($scanResult.Error) { Write-Host $scanResult.Error -ForegroundColor Yellow }
}

# Parse pipe-delimited output lines
$inactiveProfiles = @()
foreach ($line in $scanResult.Output) {
    if ($line -match '^PROFILE\|') {
        $parts = $line.Split('|')
        $inactiveProfiles += [PSCustomObject]@{
            Username     = $parts[1]
            ProfilePath  = $parts[2]
            LastActive   = $parts[3]
            DaysInactive = [int]$parts[4]
        }
    }
}

# ============================================================================
# PHASE 2: DISPLAY & CONFIRM (locally on PC A)
# ============================================================================

if ($inactiveProfiles.Count -eq 0) {
    Write-Host "`nNo inactive numeric users found on $ComputerName (${InactiveDays}+ days)." -ForegroundColor Green
    exit
}

Write-Host "`nFound $($inactiveProfiles.Count) inactive numeric user profiles on ${ComputerName}:" -ForegroundColor Yellow
$inactiveProfiles | Sort-Object DaysInactive -Descending |
    Format-Table Username, LastActive, DaysInactive -AutoSize

$confirm = Read-Host "`nDelete these profiles on ${ComputerName}? Removes folders AND registry entries (yes/no)"
if ($confirm -ne 'yes') {
    Write-Host "Operation cancelled." -ForegroundColor Red
    exit
}

# ============================================================================
# PHASE 3: DELETE — Build deletion command with the confirmed list, run via PsExec
# ============================================================================

# Build a PowerShell hashtable literal of the profiles to delete
$profileArrayItems = ($inactiveProfiles | ForEach-Object {
    "@{Username='$($_.Username)';ProfilePath='$($_.ProfilePath)'}"
}) -join ","

$deleteScript = @"
`$profiles = @($profileArrayItems)
foreach (`$p in `$profiles) {
    try {
        `$cim = Get-CimInstance Win32_UserProfile | Where-Object {
            `$_.LocalPath -eq `$p.ProfilePath -and -not `$_.Special -and -not `$_.Loaded
        }
        if (`$cim) {
            Remove-CimInstance -InputObject `$cim -ErrorAction Stop
            Write-Output "OK|`$(`$p.Username)|CIM"
        } elseif (Test-Path `$p.ProfilePath) {
            Remove-Item -Path `$p.ProfilePath -Recurse -Force -ErrorAction Stop
            Write-Output "OK|`$(`$p.Username)|FolderOnly"
        } else {
            Write-Output "OK|`$(`$p.Username)|AlreadyGone"
        }
    } catch {
        Write-Output "FAIL|`$(`$p.Username)|`$(`$_.Exception.Message)"
    }
}
"@

Write-Host "`nDeleting profiles on $ComputerName via PsExec..." -ForegroundColor Cyan

$deleteResult = Invoke-RemotePsExec -Computer $ComputerName -PsExec $PsExecPath -ScriptBlock $deleteScript

# ============================================================================
# PHASE 4: PARSE RESULTS & DISPLAY SUMMARY
# ============================================================================

$deleted = @()
$failed  = @()

foreach ($line in $deleteResult.Output) {
    if ($line -match '^OK\|') {
        $parts = $line.Split('|', 3)
        $method = if ($parts.Count -ge 3) { $parts[2] } else { "Unknown" }
        Write-Host "  $($parts[1]) — Deleted ($method)" -ForegroundColor Green
        $deleted += $parts[1]
    } elseif ($line -match '^FAIL\|') {
        $parts = $line.Split('|', 3)
        $reason = if ($parts.Count -ge 3) { $parts[2] } else { "Unknown error" }
        Write-Host "  $($parts[1]) — Failed: $reason" -ForegroundColor Red
        $failed += $parts[1]
    }
}

Write-Host "`n=== DELETION SUMMARY ($ComputerName) ===" -ForegroundColor Cyan
Write-Host "Deleted: $($deleted.Count) profiles" -ForegroundColor Green
if ($deleted.Count -gt 0) { Write-Host "  $($deleted -join ', ')" }
if ($failed.Count -gt 0) {
    Write-Host "Failed: $($failed.Count) profiles" -ForegroundColor Red
    Write-Host "  $($failed -join ', ')"
}

Write-Host "`nNote: A reboot of $ComputerName may be needed for full cleanup. Loaded profiles were skipped." -ForegroundColor Gray