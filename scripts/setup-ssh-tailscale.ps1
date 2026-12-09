<#
.SYNOPSIS
  Instala e endurece o OpenSSH Server no Windows para acesso EXCLUSIVO via Tailscale + Chave Publica SSH.
  Compativel com Windows em Portugues (PT-BR) e Ingles (EN) usando SIDs universais.

.EXAMPLE
  .\setup-ssh-tailscale.ps1 -PublicKey "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... muse@vm"
#>
param(
  [Parameter(Mandatory = $true)]
  [string]$PublicKey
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

Write-Host "[1/5] Verificando/instalando OpenSSH.Server..." -ForegroundColor Cyan
$cap = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*'
if ($cap.State -ne 'Installed') {
  Add-WindowsCapability -Online -Name $cap.Name | Out-Null
}
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd

Write-Host "[2/5] Configurando sshd_config (apenas chave publica, sem senha)..." -ForegroundColor Cyan
$cfgPath = "C:\ProgramData\ssh\sshd_config"
$cfg = Get-Content $cfgPath -Raw
$cfg = $cfg -replace '(?m)^#?\s*PubkeyAuthentication\s+.*$', 'PubkeyAuthentication yes'
$cfg = $cfg -replace '(?m)^#?\s*PasswordAuthentication\s+.*$', 'PasswordAuthentication no'
$cfg = $cfg -replace '(?m)^#?\s*KbdInteractiveAuthentication\s+.*$', 'KbdInteractiveAuthentication no'
if ($cfg -notmatch '(?m)^PubkeyAuthentication yes') { $cfg += "`nPubkeyAuthentication yes`n" }
if ($cfg -notmatch '(?m)^PasswordAuthentication no') { $cfg += "`nPasswordAuthentication no`n" }
[System.IO.File]::WriteAllText($cfgPath, $cfg, [System.Text.UTF8Encoding]::new($false))

Write-Host "[3/5] Gravando chave publica e corrigindo ACLs com SIDs universais (PT-BR/EN)..." -ForegroundColor Cyan
$keyTrim = $PublicKey.Trim()

# 3a. Arquivo para contas do grupo Administradores
$adminAuth = "C:\ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path $adminAuth)) { New-Item -ItemType File -Path $adminAuth -Force | Out-Null }
$existingAdmin = Get-Content $adminAuth -ErrorAction SilentlyContinue
if ($existingAdmin -notcontains $keyTrim) {
  Add-Content -Path $adminAuth -Value $keyTrim -Encoding Ascii
}
icacls $adminAuth /inheritance:r | Out-Null
icacls $adminAuth /grant "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null

# 3b. Arquivo do usuario atual (caso conta nao seja admin)
$userSshDir = Join-Path $env:USERPROFILE ".ssh"
if (-not (Test-Path $userSshDir)) { New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null }
$userAuth = Join-Path $userSshDir "authorized_keys"
if (-not (Test-Path $userAuth)) { New-Item -ItemType File -Path $userAuth -Force | Out-Null }
$existingUser = Get-Content $userAuth -ErrorAction SilentlyContinue
if ($existingUser -notcontains $keyTrim) {
  Add-Content -Path $userAuth -Value $keyTrim -Encoding Ascii
}

Write-Host "[4/5] Restringindo Firewall da porta 22 exclusivamente ao Tailscale (100.64.0.0/10)..." -ForegroundColor Cyan
Get-NetFirewallRule -Name "*OpenSSH-Server*" -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName "OpenSSH-Tailscale-Only" -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
New-NetFirewallRule `
  -DisplayName "OpenSSH-Tailscale-Only" `
  -Direction Inbound `
  -Protocol TCP `
  -LocalPort 22 `
  -RemoteAddress "100.64.0.0/10" `
  -Action Allow | Out-Null

Write-Host "[5/5] Reiniciando servico sshd..." -ForegroundColor Cyan
Restart-Service sshd

$tsIp = (tailscale ip -4 2>$null | Select-Object -First 1)
Write-Host ""
Write-Host "Pronto! OpenSSH configurado com seguranca." -ForegroundColor Green
Write-Host "Usuario: $env:USERNAME"
if ($tsIp) {
  Write-Host "Teste no Muse: ssh $env:USERNAME@$tsIp `"whoami && hostname`""
} else {
  Write-Host "Instale/logue no Tailscale e rode 'tailscale ip -4' para obter o IP."
}
