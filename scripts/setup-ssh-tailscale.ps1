<#
.SYNOPSIS
  Instala e endurece o OpenSSH Server no Windows para acesso EXCLUSIVO via Tailscale + Chave Publica SSH.
  Compativel com Windows em Portugues (PT-BR) e Ingles (EN) usando SIDs universais.

.EXAMPLE
  .\setup-ssh-tailscale.ps1 -PublicKey "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA..."
#>
param(
  [Parameter(Mandatory = $true)]
  [string]$PublicKey,
  [string]$TargetUser = "$env:USERDOMAIN\$env:USERNAME",
  [string]$TargetProfile = $env:USERPROFILE
)

$ErrorActionPreference = "Stop"

# Verifica elevacao de Administrador
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
  Write-Error "Execute este script em um PowerShell como Administrador."
  exit 1
}

# Valida formato estrito da chave publica (sem quebras de linha nem opcoes prefixadas)
$keyPattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[A-Za-z0-9-]+|sk-ssh-ed25519@openssh\.com)\s+[A-Za-z0-9+/=]+(\s+[^"\r\n]+)?$'
$keyTrim = $PublicKey.Trim()
if ($keyTrim -match '[\r\n]' -or $keyTrim -notmatch $keyPattern) {
  Write-Error "Chave publica SSH invalida. Informe apenas o tipo e a chave em uma unica linha."
  exit 2
}
$keyParts = $keyTrim -split '\s+'
$keyClean = "$($keyParts[0]) $($keyParts[1])"

if ([string]::IsNullOrWhiteSpace($TargetProfile) -or -not (Test-Path -LiteralPath $TargetProfile -PathType Container)) {
  Write-Error "Diretorio de perfil do usuario alvo nao encontrado: $TargetProfile"
  exit 3
}

Write-Host "[1/5] Verificando/instalando OpenSSH.Server..." -ForegroundColor Cyan
$cap = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*' | Select-Object -First 1
if ($cap -and $cap.State -ne 'Installed') {
  Add-WindowsCapability -Online -Name $cap.Name | Out-Null
}
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd

Write-Host "[2/5] Configurando sshd_config (apenas chave publica, sem senha)..." -ForegroundColor Cyan
$cfgPath = "C:\ProgramData\ssh\sshd_config"
$cfgBackup = "$cfgPath.backup-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
Copy-Item -LiteralPath $cfgPath -Destination $cfgBackup -Force

$cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8)

# Separa o bloco global do primeiro bloco Match para nunca injetar regras globais dentro de Match
$matchBlock = [regex]::Match($cfg, '(?im)^\s*Match\b')
if ($matchBlock.Success) {
  $globalPart = $cfg.Substring(0, $matchBlock.Index)
  $matchPart = $cfg.Substring($matchBlock.Index)
} else {
  $globalPart = $cfg
  $matchPart = ''
}

$globalPart = $globalPart -replace '(?m)^#?\s*PubkeyAuthentication\s+.*$', 'PubkeyAuthentication yes'
$globalPart = $globalPart -replace '(?m)^#?\s*PasswordAuthentication\s+.*$', 'PasswordAuthentication no'
# KbdInteractiveAuthentication so existe no OpenSSH 8.7+. Em 8.1/8.6 (Windows 10 e builds
# antigas do Windows 11) adiciona-la quebra o sshd -t. So substitui se ja existir no arquivo.
# O equivalente universal e ChallengeResponseAuthentication (aceito de 8.1 ate 9.5+).
if ($globalPart -match '(?m)^#?\s*KbdInteractiveAuthentication\s+') {
  $globalPart = $globalPart -replace '(?m)^#?\s*KbdInteractiveAuthentication\s+.*$', 'KbdInteractiveAuthentication no'
}
$globalPart = $globalPart -replace '(?m)^#?\s*ChallengeResponseAuthentication\s+.*$', 'ChallengeResponseAuthentication no'

if ($globalPart -notmatch '(?m)^PubkeyAuthentication yes\s*$') {
  $globalPart = $globalPart.TrimEnd() + "`r`nPubkeyAuthentication yes`r`n"
}
if ($globalPart -notmatch '(?m)^PasswordAuthentication no\s*$') {
  $globalPart = $globalPart.TrimEnd() + "`r`nPasswordAuthentication no`r`n"
}
if ($globalPart -notmatch '(?m)^(?:KbdInteractiveAuthentication|ChallengeResponseAuthentication) no\s*$') {
  $globalPart = $globalPart.TrimEnd() + "`r`nChallengeResponseAuthentication no`r`n"
}

$newCfg = if ($matchPart) {
  $globalPart.TrimEnd() + "`r`n`r`n" + $matchPart
} else {
  $globalPart.TrimEnd() + "`r`n"
}

[System.IO.File]::WriteAllText($cfgPath, $newCfg, [System.Text.UTF8Encoding]::new($false))

# Valida sintaxe do sshd_config antes de reiniciar o servico
$sshdExe = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
if (-not (Test-Path -LiteralPath $sshdExe)) {
  $cmdSshd = Get-Command sshd -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmdSshd) { $sshdExe = $cmdSshd.Source }
}
if (Test-Path -LiteralPath $sshdExe) {
  $testOut = & $sshdExe -t -f $cfgPath 2>&1
  if ($LASTEXITCODE -ne 0) {
    Copy-Item -LiteralPath $cfgBackup -Destination $cfgPath -Force
    Write-Error "sshd -t rejeitou a configuracao (backup restaurado): $($testOut -join ' ')"
    exit 4
  }
}

Write-Host "[3/5] Gravando chave publica e corrigindo ACLs com SIDs universais (PT-BR/EN)..." -ForegroundColor Cyan

# 3a. Arquivo para contas do grupo Administradores
$adminAuth = "C:\ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path -LiteralPath $adminAuth)) { New-Item -ItemType File -Path $adminAuth -Force | Out-Null }
$existingAdmin = @(Get-Content -LiteralPath $adminAuth -ErrorAction SilentlyContinue)
if ($existingAdmin -notcontains $keyClean) {
  Add-Content -LiteralPath $adminAuth -Value $keyClean -Encoding Ascii
}
icacls $adminAuth /inheritance:r | Out-Null
icacls $adminAuth /grant "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null

# 3b. Arquivo do usuario alvo (resolve corretamente mesmo apos elevacao UAC)
$userSshDir = Join-Path $TargetProfile ".ssh"
if (-not (Test-Path -LiteralPath $userSshDir)) { New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null }
$userAuth = Join-Path $userSshDir "authorized_keys"
if (-not (Test-Path -LiteralPath $userAuth)) { New-Item -ItemType File -Path $userAuth -Force | Out-Null }
$existingUser = @(Get-Content -LiteralPath $userAuth -ErrorAction SilentlyContinue)
if ($existingUser -notcontains $keyClean) {
  Add-Content -LiteralPath $userAuth -Value $keyClean -Encoding Ascii
}

try {
  $ntAccount = New-Object System.Security.Principal.NTAccount($TargetUser)
  $userSid = $ntAccount.Translate([System.Security.Principal.SecurityIdentifier]).Value
  icacls $userAuth /inheritance:r | Out-Null
  icacls $userAuth /grant "*${userSid}:F" "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null
} catch {
  Write-Warning "Nao foi possivel restringir ACL de $userAuth para $TargetUser ($($_.Exception.Message))."
}

Write-Host "[4/5] Restringindo Firewall da porta 22 exclusivamente ao Tailscale (100.64.0.0/10)..." -ForegroundColor Cyan
Get-NetFirewallRule -Name "*OpenSSH-Server*" -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName "OpenSSH-Tailscale-Only" -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue

$tsInterface = $null
$tsAddr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
  Where-Object { $_.IPAddress -match '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.' -and $_.InterfaceAlias -like '*Tailscale*' } |
  Select-Object -First 1
if ($tsAddr) {
  $tsInterface = $tsAddr.InterfaceAlias
} else {
  $tsAdapter = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*Tailscale*' -or $_.InterfaceDescription -like '*Tailscale*' } | Select-Object -First 1
  if ($tsAdapter) { $tsInterface = $tsAdapter.Name }
}

$fwParams = @{
  DisplayName   = "OpenSSH-Tailscale-Only"
  Direction     = "Inbound"
  Protocol      = "TCP"
  LocalPort     = 22
  RemoteAddress = "100.64.0.0/10"
  Action        = "Allow"
}
if ($tsInterface) {
  $fwParams.InterfaceAlias = $tsInterface
  Write-Host "  Regra vinculada a interface: $tsInterface" -ForegroundColor DarkGray
} else {
  Write-Warning "Interface Tailscale nao identificada; regra aplicada apenas por faixa IP 100.64.0.0/10."
}
New-NetFirewallRule @fwParams | Out-Null

Write-Host "[5/5] Reiniciando servico sshd..." -ForegroundColor Cyan
Restart-Service sshd

$tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue | Select-Object -First 1
$tsIp = $null
if ($tsCmd) { $tsIp = (& $tsCmd.Source ip -4 2>$null | Select-Object -First 1) }
$displayUser = ($TargetUser -split '\\')[-1]
Write-Host ""
Write-Host "Pronto! OpenSSH configurado com seguranca." -ForegroundColor Green
Write-Host "Backup de sshd_config: $cfgBackup"
Write-Host "Usuario alvo: $displayUser"
if ($tsIp) {
  Write-Host "Teste na VM: ssh $displayUser@$tsIp `"whoami && hostname`""
} else {
  Write-Host "Instale/logue no Tailscale e rode 'tailscale ip -4' para obter o IP."
}
exit 0
