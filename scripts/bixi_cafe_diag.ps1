# Xiaomi MIX Flip 2 (bixi) Windows helper: switch Slot A/B and capture rescue COM/dmesg log.
# Run via bixi_cafe_diag.bat (no secrets, safe on temporary PCs).
$ErrorActionPreference = 'Continue'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$fbCandidates = @(
  (Join-Path $scriptDir 'fastboot.exe'),
  'D:\platform-tools\fastboot.exe',
  'C:\platform-tools\fastboot.exe',
  (Join-Path $env:USERPROFILE 'Downloads\platform-tools\fastboot.exe')
)
$fb = $fbCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $fb) {
  $cmd = Get-Command fastboot.exe -ErrorAction SilentlyContinue
  if ($cmd) { $fb = $cmd.Source }
}
if (-not $fb) {
  $fb = Read-Host 'Enter full path to fastboot.exe (e.g. D:\platform-tools\fastboot.exe)'
}
Write-Host "Using fastboot: $fb"
Write-Host ''
Write-Host '  [1] Rescue: Switch to Slot B (HyperOS) and reboot'
Write-Host '  [2] Test:   Switch to Slot A, reboot, and wait for COM/fastboot log'
Write-Host '  [3] Listen: Wait for already-booted Slot A COM/fastboot and dump dmesg'
Write-Host ''
$choice = Read-Host 'Select 1, 2, or 3'

function Dump-Serial([string]$portName) {
  $logFile = Join-Path $scriptDir ('bixi_serial_log_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.txt')
  Write-Host "Opening $portName -> $logFile"
  try {
    $sp = New-Object System.IO.Ports.SerialPort $portName, 115200, 'None', 8, 'One'
    $sp.ReadTimeout = 1000
    $sp.WriteTimeout = 1000
    $sp.DtrEnable = $true
    $sp.RtsEnable = $true
    $sp.Open()
    Start-Sleep -Milliseconds 500
    $sp.Write("`r`n")
    Start-Sleep -Milliseconds 500
    $cmds = @(
      'uname -a',
      'cat /proc/cmdline',
      'ls -la /dev/fb* /sys/class/drm /sys/class/udc /sys/class/block',
      'dmesg'
    )
    foreach ($c in $cmds) {
      $sp.Write("echo === $c ===; $c`r`n")
      Start-Sleep -Milliseconds 300
    }
    $buf = New-Object System.Text.StringBuilder
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
      try {
        $chunk = $sp.ReadExisting()
        if ($chunk) {
          [void]$buf.Append($chunk)
          $deadline = (Get-Date).AddSeconds(3)
        } else {
          Start-Sleep -Milliseconds 200
        }
      } catch { break }
    }
    $sp.Close()
    [System.IO.File]::WriteAllText($logFile, $buf.ToString(), [System.Text.Encoding]::UTF8)
    Write-Host "SAVED: $logFile ($($buf.Length) chars)"
  } catch {
    Write-Host "ERROR opening $portName : $_"
  }
}

if ($choice -eq '1') {
  & $fb devices
  & $fb --set-active=b
  & $fb reboot
  Read-Host 'Done. Press Enter to exit'
  exit 0
}

$beforePorts = @([System.IO.Ports.SerialPort]::GetPortNames())
if ($choice -eq '2') {
  & $fb devices
  & $fb --set-active=a
  & $fb reboot
}

Write-Host 'Waiting up to 60s for new COM port or rescue fastboot/USB device...'
$foundPort = $null
$end = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $end) {
  $nowPorts = @([System.IO.Ports.SerialPort]::GetPortNames())
  $newPorts = $nowPorts | Where-Object { $beforePorts -notcontains $_ }
  if ($newPorts) {
    $foundPort = $newPorts | Select-Object -First 1
    Write-Host "NEW COM PORT DETECTED: $foundPort"
    break
  }
  $fbOut = (& $fb devices 2>$null) -join ' '
  if ($fbOut -match 'devices' -or ($fbOut.Trim() -ne '' -and $fbOut -notmatch 'waiting')) {
    Write-Host "FASTBOOT DEVICE SEEN: $fbOut"
  }
  Start-Sleep -Seconds 1
}

if ($foundPort) {
  Start-Sleep -Seconds 2
  Dump-Serial $foundPort
} else {
  Write-Host 'No new COM port detected in 60s. Listing current USB PnP devices with 1D6B or Linux or Android:'
  Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match '1D6B|18D1|2717' -or $_.FriendlyName -match 'Android|Linux|Xiaomi|MIX Flip|Serial|COM' } | Format-Table Status,Class,FriendlyName,InstanceId -AutoSize | Out-String | Tee-Object -FilePath (Join-Path $scriptDir 'bixi_usb_check.txt')
  Write-Host 'Saved bixi_usb_check.txt'
}
Read-Host 'Press Enter to exit'
