$ErrorActionPreference = 'Stop'

$startupFolder = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
New-Item -ItemType Directory -Path $startupFolder -Force | Out-Null

# Remove entries created by previous Arpejo/MuseBridge installer versions so
# only one Node daemon launcher remains in the user's Startup folder.
$legacyEntries = @(
  (Join-Path $startupFolder 'MuseBridgeDaemon.bat'),
  (Join-Path $startupFolder 'ArpejoBridgeDaemon.bat'),
  (Join-Path $startupFolder 'ArpejoBridgeDaemon.lnk')
)
foreach ($entry in $legacyEntries) {
  if (Test-Path -LiteralPath $entry) {
    Remove-Item -LiteralPath $entry -Force
  }
}

$shortcutPath = Join-Path $startupFolder 'ArpejoBridgeDaemon.lnk'
$launcherPath = Join-Path $PSScriptRoot 'start-daemon.vbs'
if (-not (Test-Path -LiteralPath $launcherPath -PathType Leaf)) {
  throw "Launcher VBS nao encontrado: $launcherPath"
}

# COM shortcut properties preserve Unicode paths (e.g. user profiles with accents).
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
$shortcut.Arguments = '"' + $launcherPath + '"'
$shortcut.WorkingDirectory = $PSScriptRoot
$shortcut.Description = 'Inicia o daemon local do Arpejo na sessao do Windows.'
$shortcut.Save()

Write-Host 'Inicializacao automatica do Arpejo configurada:' -ForegroundColor Green
Write-Host $shortcutPath
