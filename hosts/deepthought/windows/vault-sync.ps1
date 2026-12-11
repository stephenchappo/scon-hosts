# vault-sync.ps1: keep the Obsidian vault clones on Deepthought (Windows) in step with GitHub.
# Run every 5 minutes by the scheduled task "Scon vault sync" as the signed-in user, only while scon is signed in.
# Per vault: commit local edits, pull --rebase, push. The same idea as Anjie's sync-*-vault.sh crons.
# obsidian-personal-enc holds gocryptfs ciphertext only; this script never mounts or decrypts it.
# Logs what happened and counts (never file names) to the Windows Application event log,
# and to the log file below, which Alloy ships to Loki (deepthought-windows in projects),
# source "scon-vault-sync", and to %LOCALAPPDATA%\scon\logs\vault-sync.log.

$ErrorActionPreference = 'Continue'
$Work   = Join-Path $env:USERPROFILE 'work'
$Vaults = 'obsidian-vault', 'obsidian-ai', 'obsidian-kink-rag', 'obsidian-personal-enc'
$Source = 'scon-vault-sync'
$LogDir = Join-Path $env:LOCALAPPDATA 'scon\logs'
$LogFile = Join-Path $LogDir 'vault-sync.log'
New-Item -ItemType Directory -Force $LogDir | Out-Null
try { if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 5MB) { Move-Item -Force $LogFile "$LogFile.1" -ErrorAction Stop } } catch {}

function Log([string]$level, [string]$msg) {
    $line = "{0} {1} {2}" -f (Get-Date -Format s), $level, $msg
    # Shared open: Alloy keeps the file open while it tails it, and Add-Content
    # (which wants the file to itself) failed there on 2026-12-11. Retry briefly;
    # a lost log line never stops the sync.
    $bytes = [Text.Encoding]::UTF8.GetBytes($line + "`r`n")
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    for ($i = 1; $i -le 10; $i++) {
        try {
            $fs = [IO.File]::Open($LogFile, [IO.FileMode]::Append, [IO.FileAccess]::Write, $share)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            break
        } catch { Start-Sleep -Milliseconds 200 }
    }
    $type = @{ info = 'Information'; warn = 'Warning'; error = 'Error' }[$level]
    try { Write-EventLog -LogName Application -Source $Source -EventId 1000 -EntryType $type -Message $msg } catch {}
}

$machine = $env:COMPUTERNAME.ToLower()
foreach ($v in $Vaults) {
    $dir = Join-Path $Work $v
    if (-not (Test-Path (Join-Path $dir '.git'))) { Log warn "$v missing at $dir, skipped"; continue }
    $gitdir = Join-Path $dir '.git'
    if ((Test-Path "$gitdir\index.lock") -or (Test-Path "$gitdir\rebase-merge") -or (Test-Path "$gitdir\rebase-apply")) {
        Log warn "$v busy (lock or rebase in progress), skipped"; continue
    }
    # A path Windows can't hold (e.g. a colon in a name) shows up as a deletion after a pull.
    # Never commit that: stop syncing this vault and say so.
    $deleted = @(git -C $dir status --porcelain | Where-Object { $_ -match '^(D |.D|D.)' }).Count
    if ($deleted -gt 0 -and $v -ne 'obsidian-personal-enc') {
        $bad = @(git -C $dir -c core.quotepath=false ls-files | Where-Object { $_ -match '[:*?"<>|]' }).Count
        if ($bad -gt 0) { Log error "$v has $bad path(s) Windows can't check out; not syncing it until they're renamed"; continue }
    }
    $changed = @(git -C $dir status --porcelain).Count
    if ($changed -gt 0) {
        git -C $dir add -A 2>&1 | Out-Null
        git -C $dir commit -q -m "auto-sync $machine $(Get-Date -Format 'yyyy-MM-dd HH:mm')" 2>&1 | Out-Null
    }
    $out = git -C $dir pull -q --rebase origin main 2>&1
    $pullExit = $LASTEXITCODE
    if ($pullExit -ne 0) {
        git -C $dir rebase --abort 2>&1 | Out-Null
        Log error "$v pull failed (exit $pullExit): conflict or network; local commits kept, nothing pushed"
        continue
    }
    $ahead = [int](git -C $dir rev-list --count origin/main..HEAD)
    if ($ahead -gt 0) {
        git -C $dir push -q origin HEAD:main 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { Log error "$v push failed (exit $LASTEXITCODE), $ahead commit(s) waiting"; continue }
    }
    if ($changed -gt 0 -or $ahead -gt 0) { Log info "$v synced: $changed changed path(s), $ahead commit(s) pushed" }
}
Log info "run finished"
