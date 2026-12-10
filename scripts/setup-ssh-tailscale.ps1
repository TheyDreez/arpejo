<#
.SYNOPSIS
  Instala e endurece o OpenSSH Server no Windows para acesso EXCLUSIVO via Tailscale + Chave Publica SSH.
  Compativel com Windows em Portugues (PT-BR) e Ingles (EN) usando SIDs universais.

.EXAMPLE
  .\setup-ssh-tailscale.ps1 -PublicKey "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... muse@vm"
.EXAMPLE
  .\setup-ssh-tailscale.ps1 -PublicKey "ssh-ed25519 AAAAC3..." -TargetUser "andre"
#>
param(
  [Parameter(Mandatory = $true)]
  [string]$PublicKey,
  [string]$TargetUser = ''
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

# Valida a chave publica com regex estrita, dentro do proprio script.
# Aceita apenas: tipo + chave base64, em uma unica linha, sem opcoes
# (ex.: command="...") e sem quebras de linha. Comentario final e
# descartado; apenas tipo + chave sao gravados.
if ($PublicKey -match "[\r\n]") {
  Write-Error "Chave publica invalida: nao pode conter quebra de linha."
  exit 1
}
$keyParts = $PublicKey.Trim() -split '\s+'
$keyTypePattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[A-Za-z0-9-]+|sk-ssh-ed25519@openssh\.com)$'
if ($keyParts.Count -lt 2 -or $keyParts[0] -notmatch $keyTypePattern -or $keyParts[1] -notmatch '^[A-Za-z0-9+/=]+$') {
  Write-Error "Chave publica invalida. Informe apenas o tipo e a chave base64 em uma unica linha (ex.: ssh-ed25519 AAAAC3...), sem opcoes e sem quebras de linha."
  exit 1
}
$keyTrim = "$($keyParts[0]) $($keyParts[1])"

# Resolve o perfil do usuario alvo (para nao gravar authorized_keys no
# perfil do Administrador quando o script roda elevado via UAC).
$targetUserName = $env:USERNAME
$targetProfile = $env:USERPROFILE
$targetSid = $null
if ($TargetUser) {
  $targetUserName = $TargetUser
  $profile = Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalPath -and (Split-Path -Leaf $_.LocalPath) -eq $TargetUser } |
    Select-Object -First 1
  if ($profile) {
    $targetProfile = $profile.LocalPath
    $targetSid = $profile.SID
  }
  else {
    $candidate = Join-Path 'C:\Users' $TargetUser
    if (Test-Path -LiteralPath $candidate -PathType Container) {
      $targetProfile = $candidate
    }
    else {
      Write-Error "Usuario alvo '$TargetUser' nao encontrado (perfil nao localizado em C:\Users)."
      exit 1
    }
  }
  Write-Host "Usuario alvo: $targetUserName (perfil $targetProfile)"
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
$cfgRaw = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8)
$backupPath = "$cfgPath.bak-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
Copy-Item -LiteralPath $cfgPath -Destination $backupPath -Force
Write-Host "Backup de sshd_config em $backupPath" -ForegroundColor DarkGray

# Separa a secao global (antes do primeiro bloco Match) do restante.
# As diretivas de autenticacao vao para o escopo GLOBAL; se fossem
# adicionadas no fim do arquivo, cairiam dentro do bloco
# "Match Group administrators" e nao valeriam para contas comuns.
$lines = $cfgRaw -split "`r`n"
if ($lines.Count -eq 1 -and $cfgRaw -match "`n") { $lines = $cfgRaw -split "`n" }
$matchIndex = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
  if ($lines[$i] -match '^\s*Match\s+') { $matchIndex = $i; break }
}
if ($matchIndex -ge 0) {
  $globalLines = @($lines[0..($matchIndex - 1)])
  $restLines = @($lines[$matchIndex..($lines.Count - 1)])
}
else {
  $globalLines = @($lines)
  $restLines = @()
}
$globalText = ($globalLines -join "`r`n")
foreach ($directive in @(@('PubkeyAuthentication', 'yes'), @('PasswordAuthentication', 'no'), @('KbdInteractiveAuthentication', 'no'))) {
  $directiveName = $directive[0]
  $directiveValue = $directive[1]
  if ($globalText -match "(?m)^#?\s*$directiveName\s+\S+") {
    $globalText = $globalText -replace "(?m)^#?\s*$directiveName\s+\S+", "$directiveName $directiveValue"
  }
  else {
    $globalText = $globalText.TrimEnd() + "`r`n$directiveName $directiveValue"
  }
}
$newCfg = $globalText + "`r`n" + ($restLines -join "`r`n")
if (-not $newCfg.EndsWith("`r`n")) { $newCfg += "`r`n" }
[System.IO.File]::WriteAllText($cfgPath, $newCfg, [System.Text.Encoding]::UTF8)

# Valida a sintaxe antes de reiniciar o servico. Se falhar, restaura o backup.
$sshdTestOut = & sshd -t 2>&1
$sshdTestCode = $LASTEXITCODE
if ($sshdTestCode -ne 0) {
  Write-Error "sshd -t falhou (codigo $sshdTestCode): $sshdTestOut. Restaurando o backup de sshd_config."
  Copy-Item -LiteralPath $backupPath -Destination $cfgPath -Force
  exit 1
}
Write-Host "sshd -t aprovado." -ForegroundColor DarkGray

Write-Host "[3/5] Gravando chave publica e corrigindo ACLs com SIDs universais (PT-BR/EN)..." -ForegroundColor Cyan

# 3a. Arquivo para contas do grupo Administradores
$adminAuth = "C:\ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path $adminAuth)) { New-Item -ItemType File -Path $adminAuth -Force | Out-Null }
$existingAdmin = Get-Content $adminAuth -ErrorAction SilentlyContinue
if ($existingAdmin -notcontains $keyTrim) {
  Add-Content -Path $adminAuth -Value $keyTrim -Encoding Ascii
}
icacls $adminAuth /inheritance:r | Out-Null
icacls $adminAuth /grant "*S-1-5-32-544:F" "*S-1-5-18:F" | Out-Null

# 3b. Arquivo do usuario alvo (usa o perfil resolvido, nao o do processo elevado)
$userSshDir = Join-Path $targetProfile ".ssh"
if (-not (Test-Path $userSshDir)) { New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null }
$userAuth = Join-Path $userSshDir "authorized_keys"
if (-not (Test-Path $userAuth)) { New-Item -ItemType File -Path $userAuth -Force | Out-Null }
$existingUser = Get-Content $userAuth -ErrorAction SilentlyContinue
if ($existingUser -notcontains $keyTrim) {
  Add-Content -Path $userAuth -Value $keyTrim -Encoding Ascii
}
icacls $userAuth /inheritance:r | Out-Null
if ($targetSid) {
  icacls $userAuth /grant:r "*${targetSid}:F" "SYSTEM:F" "*S-1-5-32-544:F" | Out-Null
}
else {
  icacls $userAuth /grant:r "${targetUserName}:F" "SYSTEM:F" "*S-1-5-32-544:F" | Out-Null
}

Write-Host "[4/5] Restringindo Firewall da porta 22 exclusivamente ao Tailscale..." -ForegroundColor Cyan
# Detecta a interface Tailscale pelo IP 100.x para travar a regra nela.
$tsAdapter = $null
$tsIp = $null
try {
  $tsIp = (tailscale ip -4 2>$null | Select-Object -First 1)
  if ($tsIp -match '^100\.') {
    $ipObj = Get-NetIPAddress -IPAddress $tsIp -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ipObj) {
      $tsAdapter = Get-NetAdapter -InterfaceIndex $ipObj.InterfaceIndex -ErrorAction SilentlyContinue
    }
  }
}
catch { $tsAdapter = $null }
Get-NetFirewallRule -Name "*OpenSSH-Server*" -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction SilentlyContinue
Get-NetFirewallRule -DisplayName "OpenSSH-Tailscale-Only" -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
$ruleParams = @{
  DisplayName = 'OpenSSH-Tailscale-Only'
  Direction = 'Inbound'
  Protocol = 'TCP'
  LocalPort = 22
  Action = 'Allow'
}
if ($tsAdapter) {
  $ruleParams['InterfaceAlias'] = $tsAdapter.Name
  $ruleParams['RemoteAddress'] = '100.64.0.0/10'
  Write-Host "Regra de firewall travada na interface Tailscale: $($tsAdapter.Name)" -ForegroundColor DarkGray
}
else {
  $ruleParams['RemoteAddress'] = '100.64.0.0/10'
  Write-Host 'AVISO: nao foi possivel detectar a interface Tailscale; a regra usa apenas RemoteAddress 100.64.0.0/10 e vale em todas as interfaces.' -ForegroundColor Yellow
}
New-NetFirewallRule @ruleParams | Out-Null

Write-Host "[5/5] Reiniciando servico sshd..." -ForegroundColor Cyan
Restart-Service sshd

if (-not $tsIp) { $tsIp = (tailscale ip -4 2>$null | Select-Object -First 1) }
Write-Host ""
Write-Host "Pronto! OpenSSH configurado com seguranca." -ForegroundColor Green
Write-Host "Usuario: $targetUserName"
if ($tsIp) {
  Write-Host "Teste no Muse: ssh $targetUserName@$tsIp `"whoami && hostname`""
} else {
  Write-Host "Instale/logue no Tailscale e rode 'tailscale ip -4' para obter o IP."
}
