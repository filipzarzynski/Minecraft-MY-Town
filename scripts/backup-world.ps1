param(
  [string]$ServerRoot = '',
  [string]$RemoteTarget = 'gdrive:MY-Town-Backups',
  [int]$MaxLocalBackups = 2,
  [int]$RemoteRetentionDays = 14
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($ServerRoot)) { $ServerRoot = Split-Path -Parent $PSScriptRoot }

$mcCmd = Join-Path $ServerRoot 'scripts\mc-cmd.ps1'
$rcloneConfig = Join-Path $ServerRoot 'admin\rclone.conf'
$backupDir = Join-Path $ServerRoot 'backups'
$logFile = Join-Path $ServerRoot 'admin\backup.log'

New-Item -ItemType Directory -Force -Path $backupDir, (Split-Path -Parent $logFile) | Out-Null

function Write-BackupLog([string]$Message) {
  $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  $line = "[$ts] $Message"
  Add-Content -Path $logFile -Value $line
  Write-Host $line
}

function Resolve-RclonePath {
  $cmd = Get-Command rclone -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $wingetLink = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\rclone.exe'
  if (Test-Path $wingetLink) { return $wingetLink }
  $pkgExe = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages') -Filter 'rclone.exe' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName
  if ($pkgExe) { return $pkgExe }
  throw "rclone.exe not found. Install Rclone.Rclone first."
}

function Assert-NoReparsePoints([string]$TargetPath) {
  if (-not (Test-Path -LiteralPath $TargetPath)) { return }
  $item = Get-Item -LiteralPath $TargetPath -Force
  if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
    throw "SECURITY ABORT: ReparsePoint (junction/symlink) detected at $TargetPath"
  }
  if ($item.PSIsContainer) {
    $bad = Get-ChildItem -LiteralPath $TargetPath -Force -Recurse -ErrorAction Stop |
      Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint } |
      Select-Object -First 1
    if ($bad) {
      throw "SECURITY ABORT: ReparsePoint (junction/symlink) detected inside backup source at $($bad.FullName)"
    }
  }
}

function Enable-ServerSaving {
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    try {
      & $mcCmd -Command 'save-on' -TimeoutMs 30000 | Out-Null
      return
    } catch {
      Write-BackupLog "WARNING: Attempt $attempt to re-enable saving via RCON failed: $_"
      Start-Sleep -Seconds 2
    }
  }
  Write-BackupLog "CRITICAL: Failed to re-enable saving (save-on) after 3 attempts!"
}

$stamp = (Get-Date).ToString('yyyy-MM-dd_HHmm')
$stagingDir = Join-Path $backupDir "_staging_$stamp"
$shadowMount = Join-Path $backupDir "_vss_$stamp"
$zipPath = Join-Path $backupDir "MY-Town-$stamp.zip"
$shadowId = $null
$savePaused = $false

try {
  $rcloneExe = Resolve-RclonePath
  if (-not (Test-Path -LiteralPath $rcloneConfig)) {
    throw "Missing rclone config at $rcloneConfig. Run: rclone config create gdrive drive scope drive.file --config `"$rcloneConfig`""
  }
  if ((Get-Content -Path $rcloneConfig -Raw) -match 'CHANGE-ME') {
    throw "$rcloneConfig still contains placeholder OAuth tokens. Run: rclone config create gdrive drive scope drive.file --config `"$rcloneConfig`""
  }

  $foldersToCopy = @('world', 'world_nether', 'world_the_end', 'config', 'plugins\AxVaults')
  $filesToCopy = @(
    'server.properties',
    'purpur.yml',
    'bukkit.yml',
    'spigot.yml',
    'permissions.yml',
    'plugins\MYTownGatekeeper\accounts.yml',
    'plugins\MYTownGatekeeper\config.yml',
    'plugins\MYTownGatekeeper\player-activity.jsonl',
    'plugins\playit-gg\config.yml'
  )

  # Pre-flight reparse point scan on the live tree before taking snapshot or copying any mcserver-writable source
  Assert-NoReparsePoints $ServerRoot
  foreach ($folder in $foldersToCopy) {
    Assert-NoReparsePoints (Join-Path $ServerRoot $folder)
  }
  foreach ($rel in $filesToCopy) {
    $parts = $rel -split '\\'
    $cur = $ServerRoot
    foreach ($seg in $parts) {
      $cur = Join-Path $cur $seg
      Assert-NoReparsePoints $cur
    }
  }

  $serverRunning = $false
  try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $iar = $tcp.BeginConnect('127.0.0.1', 25575, $null, $null)
    if ($iar.AsyncWaitHandle.WaitOne(1000, $false)) {
      $tcp.EndConnect($iar)
      $serverRunning = $true
    }
    $tcp.Dispose()
  } catch {
    $serverRunning = $false
  }

  $isElevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  Write-BackupLog "Starting backup $stamp (ServerOnline=$serverRunning, Elevated=$isElevated)"
  New-Item -ItemType Directory -Force -Path $stagingDir | Out-Null

  try {
    try {
      if ($serverRunning) {
        try {
          & $mcCmd -Command 'axvaultsadmin save' -TimeoutMs 15000 | Out-Null
        } catch {
          Write-BackupLog "Note: axvaultsadmin save skipped: $_"
        }
        & $mcCmd -Command 'save-off' -TimeoutMs 15000 | Out-Null
        $savePaused = $true
        & $mcCmd -Command 'save-all flush' -TimeoutMs 30000 | Out-Null
        Start-Sleep -Seconds 2
      }

      # Try creating a temporary Volume Shadow Copy when elevated so locked H2 files (plugins\AxVaults\data.mv.db) copy cleanly
      $copyRoot = $ServerRoot
      $usingVss = $false
      if ($isElevated) {
        $driveRoot = (Split-Path -Qualifier $ServerRoot) + '\'
        try {
          $vssClass = [wmiclass]'root\cimv2:Win32_ShadowCopy'
          $vssRes = $vssClass.Create($driveRoot, 'ClientAccessible')
          if ($vssRes.ReturnValue -ne 0) {
            throw "Win32_ShadowCopy.Create($driveRoot) returned code $($vssRes.ReturnValue)"
          }
          $shadowId = $vssRes.ShadowID
          $shadowObj = Get-CimInstance -ClassName Win32_ShadowCopy -Filter "ID='$shadowId'" -ErrorAction Stop
          if (-not $shadowObj -or -not $shadowObj.DeviceObject) {
            throw "Created VSS snapshot $shadowId but DeviceObject was empty."
          }
          $deviceTarget = $shadowObj.DeviceObject.TrimEnd('\') + '\'
          $mklinkOut = & cmd.exe /c mklink /D "$shadowMount" "$deviceTarget" 2>&1 | Out-String
          if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $shadowMount)) {
            throw "mklink /D failed ($LASTEXITCODE): $mklinkOut"
          }
          $relServerRoot = $ServerRoot.Substring($driveRoot.Length).TrimStart('\')
          $copyRoot = if ($relServerRoot) { Join-Path $shadowMount $relServerRoot } else { $shadowMount }
          $usingVss = $true
          Write-BackupLog "Created temporary VSS snapshot $shadowId for consistent copy."
        } catch {
          Write-BackupLog "WARNING: VSS snapshot unavailable ($_); falling back to live copy."
          $copyRoot = $ServerRoot
          $usingVss = $false
          if (Test-Path -LiteralPath $shadowMount) {
            try { [System.IO.Directory]::Delete($shadowMount, $false) } catch { }
          }
          if ($shadowId) {
            try {
              $staleVss = Get-CimInstance -ClassName Win32_ShadowCopy -Filter "ID='$shadowId'" -ErrorAction SilentlyContinue
              if ($staleVss) { Remove-CimInstance -InputObject $staleVss -ErrorAction SilentlyContinue }
            } catch { }
            $shadowId = $null
          }
        }
      }

      # With VSS active, the point-in-time snapshot is frozen so world saving can resume immediately
      if ($usingVss -and $savePaused) {
        Enable-ServerSaving
        $savePaused = $false
      }

      foreach ($folder in $foldersToCopy) {
        $src = Join-Path $copyRoot $folder
        if (Test-Path -LiteralPath $src) {
          $dst = Join-Path $stagingDir $folder
          & robocopy $src $dst /E /XJ /R:1 /W:1 /XF session.lock /NFL /NDL /NJH /NJS /NC /NS | Out-Null
          $rcCode = $LASTEXITCODE
          if ($rcCode -ge 8) {
            if (-not $usingVss -and $folder -eq 'plugins\AxVaults') {
              Write-BackupLog "WARNING: Live copy of $folder hit a file lock (robocopy=$rcCode). Retrying excluding *.mv.db — run MY-Town-Daily-Backup (elevated/VSS) to include locked AxVaults H2 DB."
              & robocopy $src $dst /E /XJ /R:1 /W:1 /XF session.lock *.mv.db /NFL /NDL /NJH /NJS /NC /NS | Out-Null
              if ($LASTEXITCODE -ge 8) {
                throw "robocopy fallback failed for $folder with exit code $LASTEXITCODE"
              }
            } else {
              throw "robocopy failed for $folder with exit code $rcCode"
            }
          }
        }
      }

      foreach ($rel in $filesToCopy) {
        $src = Join-Path $copyRoot $rel
        if (Test-Path -LiteralPath $src) {
          $dst = Join-Path $stagingDir $rel
          New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
          Copy-Item -LiteralPath $src -Destination $dst -Force
        }
      }
    } finally {
      if ($savePaused) {
        Enable-ServerSaving
        $savePaused = $false
      }
      # Never use Remove-Item -Recurse on a symlink pointing to a VSS volume!
      if (Test-Path -LiteralPath $shadowMount) {
        try {
          [System.IO.Directory]::Delete($shadowMount, $false)
        } catch {
          Write-BackupLog "WARNING: Failed to remove VSS symlink ${shadowMount}: $_"
        }
      }
      if ($shadowId) {
        try {
          $shadowToRemove = Get-CimInstance -ClassName Win32_ShadowCopy -Filter "ID='$shadowId'" -ErrorAction SilentlyContinue
          if ($shadowToRemove) {
            Remove-CimInstance -InputObject $shadowToRemove -ErrorAction Stop
          }
        } catch {
          Write-BackupLog "WARNING: Failed to delete VSS snapshot ${shadowId}: $_"
        }
        $shadowId = $null
      }
    }

    Write-BackupLog "Compressing staging directory to $zipPath"
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stagingDir, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
  } finally {
    if (Test-Path -LiteralPath $stagingDir) {
      Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  $sizeMB = [Math]::Round((Get-Item $zipPath).Length / 1MB, 2)
  Write-BackupLog "Archive created: $zipPath ($sizeMB MB). Uploading to $RemoteTarget..."

  & $rcloneExe copy $zipPath $RemoteTarget --config $rcloneConfig --stats-one-line
  if ($LASTEXITCODE -ne 0) {
    throw "rclone upload failed with exit code $LASTEXITCODE. Local archive kept at $zipPath."
  }
  Write-BackupLog "Uploaded $zipPath to $RemoteTarget successfully."

  & $rcloneExe delete $RemoteTarget --min-age "${RemoteRetentionDays}d" --config $rcloneConfig
  if ($LASTEXITCODE -ne 0) {
    Write-BackupLog "WARNING: rclone remote pruning exited with code $LASTEXITCODE"
  }

  $localZips = Get-ChildItem -Path $backupDir -Filter 'MY-Town-*.zip' | Sort-Object LastWriteTime -Descending
  if ($localZips.Count -gt $MaxLocalBackups) {
    $localZips | Select-Object -Skip $MaxLocalBackups | ForEach-Object {
      Remove-Item $_.FullName -Force
      Write-BackupLog "Pruned old local backup: $($_.Name)"
    }
  }

  Write-BackupLog "Backup job completed."
} catch {
  Write-BackupLog "ERROR: $_"
  throw
}
