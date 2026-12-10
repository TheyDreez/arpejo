<#
.SYNOPSIS
  Assistente guiado de configuracao do Arpejo no Windows.
.DESCRIPTION
  Prepara os arquivos do daemon Node, configura um projeto autorizado,
  valida dependencias locais e pode iniciar o daemon e habilitar sua inicializacao
  no logon. Nao instala software nem gera/transmite chaves; SSH/firewall exigem confirmacao.
.NOTES
  Compatibilidade: Windows PowerShell 5.1+ e PowerShell 7+.
#>
[CmdletBinding()]
param(
  [string]$InstallPath = (Join-Path $env:LOCALAPPDATA 'Arpejo\daemon'),
  [switch]$SkipStart,
  [switch]$SkipStartup,
  [switch]$SkipSshSetup,
  [switch]$SshOnly
)

$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $PSScriptRoot
$sourceDaemon = Join-Path $scriptRoot 'daemon'
$requiredFiles = @(
  'bridge-daemon.js',
  'monitor.html',
  'start-daemon.vbs',
  'start-daemon.bat',
  'install-startup.bat',
  'install-startup.ps1',
  'allowed-projects.example.json'
)
$defaultModels = @(
  'gemini-4-neon-low',
  'gemini-4-neon-medium',
  'gemini-4-neon-high',
  'gemini-4-neon-xhigh',
  'claude-sonnet-5-5-low',
  'claude-sonnet-5-5-medium',
  'claude-sonnet-5-5-high',
  'claude-opus-5-5-low',
  'claude-opus-5-5-medium',
  'claude-opus-5-5-high'
)

function Write-Section([string]$Message) {
  Write-Host ''
  Write-Host ('=' * 68) -ForegroundColor DarkCyan
  Write-Host " $Message" -ForegroundColor Cyan
  Write-Host ('=' * 68) -ForegroundColor DarkCyan
}

function Write-Status([string]$Name, [string]$State, [string]$Detail = '') {
  $color = 'Gray'
  if ($State -eq 'OK') { $color = 'Green' }
  elseif ($State -eq 'ATENCAO') { $color = 'Yellow' }
  elseif ($State -eq 'FALTA') { $color = 'Red' }
  Write-Host ('[{0,-8}] {1}' -f $State, $Name) -ForegroundColor $color
  if ($Detail) { Write-Host ('           ' + $Detail) -ForegroundColor DarkGray }
}

function Get-CommandPath([string[]]$Names) {
  foreach ($name in $Names) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
      if ($cmd.Source) { return $cmd.Source }
      if ($cmd.Path) { return $cmd.Path }
      if ($cmd.Definition) { return $cmd.Definition }
    }
  }
  return $null
}

function Read-Default([string]$Prompt, [string]$DefaultValue) {
  if ([string]::IsNullOrWhiteSpace($DefaultValue)) {
    return (Read-Host $Prompt).Trim()
  }
  $answer = Read-Host ("{0} [{1}]" -f $Prompt, $DefaultValue)
  if ([string]::IsNullOrWhiteSpace($answer)) { return $DefaultValue }
  return $answer.Trim()
}

function Invoke-SshSetup([string]$TailscaleIp) {
  if ($TailscaleIp -notmatch '^100\.') {
    Write-Status 'SSH' 'FALTA' 'Conecte o Tailscale neste PC antes de configurar o acesso SSH.'
    return $false
  }

  $publicKey = ''
  $keyPattern = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[A-Za-z0-9-]+|sk-ssh-ed25519@openssh\.com)\s+[A-Za-z0-9+/=]+(\s+[^"\r\n]+)?$'
  while ($publicKey -notmatch $keyPattern) {
    $publicKey = (Read-Host 'Cole a CHAVE PUBLICA SSH da VM do Muse (nao cole uma chave privada; Enter vazio ou "sair" para pular)').Trim()
    if ([string]::IsNullOrWhiteSpace($publicKey) -or $publicKey -match '^(sair|skip|pular)$') {
      Write-Status 'SSH' 'ATENCAO' 'Configuracao SSH pulada. Rode scripts\setup-ssh-tailscale.ps1 depois se precisar.'
      return $false
    }
    if ($publicKey -notmatch $keyPattern) {
      Write-Host 'Formato de chave publica nao reconhecido. Gere/obtenha a chave na VM e cole a linha publica completa.' -ForegroundColor Yellow
    }
  }
  # Remove o comentario da chave antes de passar o valor ao processo elevado.
  $keyParts = $publicKey -split '\s+'
  $publicKey = "$($keyParts[0]) $($keyParts[1])"

  $sshScript = Join-Path $PSScriptRoot 'setup-ssh-tailscale.ps1'
  if (-not (Test-Path $sshScript)) {
    Write-Status 'SSH' 'FALTA' "Script nao encontrado: $sshScript"
    return $false
  }

  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
  )
  if ($isAdmin) {
    Write-Host 'Executando configuracao OpenSSH/firewall com a aprovacao que voce acabou de dar...' -ForegroundColor Yellow
    try {
      & $sshScript -PublicKey $publicKey
      if ($?) {
        Write-Status 'SSH' 'OK' 'Script de configuracao executado. Confira as mensagens acima.'
        return $true
      }
      Write-Status 'SSH' 'FALTA' 'O script de configuracao SSH retornou erro.'
      return $false
    }
    catch {
      Write-Status 'SSH' 'FALTA' "Falha ao configurar SSH: $($_.Exception.Message)"
      return $false
    }
  }

  $elevatedAnswer = Read-Default 'Abrir solicitacao UAC para executar o script como Administrador? (S/n)' 'S'
  if ($elevatedAnswer -notmatch '^(s|sim|y|yes)$') {
    Write-Status 'SSH' 'ATENCAO' 'Configuracao adiada. Execute scripts\setup-ssh-tailscale.ps1 em PowerShell elevado.'
    return $false
  }

  $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -PublicKey "{1}"' -f $sshScript, $publicKey
  try {
    $elevated = Start-Process -FilePath $psExe -Verb RunAs -Wait -PassThru -ArgumentList $argLine
    if ($elevated.ExitCode -eq 0) {
      Write-Status 'SSH' 'OK' 'Processo elevado terminou sem erro.'
      return $true
    }
    Write-Status 'SSH' 'ATENCAO' "Processo elevado terminou com codigo $($elevated.ExitCode). Confira a configuracao."
    return $false
  }
  catch {
    Write-Status 'SSH' 'ATENCAO' "Elevacao cancelada ou falhou: $($_.Exception.Message)"
    return $false
  }
}

function Test-BranchName([string]$Branch) {
  if ([string]::IsNullOrWhiteSpace($Branch)) { return $false }
  if ($Branch -in @('main', 'master')) { return $false }
  if ($Branch.Contains('..') -or $Branch.StartsWith('-') -or $Branch.StartsWith('/')) { return $false }
  return ($Branch -match '^[A-Za-z0-9._/-]+$')
}

$skipDirNames = @('node_modules', '.git', '.vs', 'packages', 'Library', 'AppData', '.cache', '.npm', '.nuget', 'venv', '.venv', '__pycache__', 'bin', 'obj', '.idea', '.vscode', '.gradle', 'target', 'dist', 'build', '.next', '.turbo', '.svn', '.hg')

function Find-GitReposIn {
  param([string]$Path, [int]$Depth)
  $found = @()
  if ($Depth -le 0) { return $found }
  if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $found }
  try { $dirs = Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction Stop }
  catch { return $found }
  foreach ($d in $dirs) {
    if ($skipDirNames -contains $d.Name) { continue }
    if ($d.Name.StartsWith('.')) { continue }
    if (Test-Path -LiteralPath (Join-Path $d.FullName '.git') -PathType Container) {
      $found += $d.FullName
      continue
    }
    $found += Find-GitReposIn -Path $d.FullName -Depth ($Depth - 1)
  }
  return $found
}

function Find-GitRepos {
  $roots = @()
  if ($env:USERPROFILE) { $roots += $env:USERPROFILE }
  if ($env:OneDrive) { $roots += $env:OneDrive }
  if ($env:OneDriveCommercial) { $roots += $env:OneDriveCommercial }
  $found = @()
  foreach ($root in $roots) {
    $found += Find-GitReposIn -Path $root -Depth 3
  }
  return ($found | Sort-Object -Unique)
}

function Write-JsonNoBom([string]$Path, [object]$Value) {
  $json = $Value | ConvertTo-Json -Depth 15
  [System.IO.File]::WriteAllText($Path, $json + [Environment]::NewLine, ([System.Text.UTF8Encoding]::new($false)))
}

function Test-DaemonHealth([string]$TokenPath, [int]$Port, [string]$ExpectedProject) {
  if (-not (Test-Path $TokenPath)) { return $null }
  $token = [System.IO.File]::ReadAllText($TokenPath, [System.Text.Encoding]::UTF8).Trim()
  if ([string]::IsNullOrWhiteSpace($token)) { return $null }
  try {
    $health = Invoke-RestMethod -Uri ("http://127.0.0.1:{0}/health" -f $Port) `
      -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 3
    if ($health.ok -and ($health.projects -contains $ExpectedProject)) { return $health }
    return $health
  }
  catch { return $null }
}

Write-Section 'ARPEJO - assistente de configuracao'
if ($SshOnly) {
  Write-Host 'Modo basico: configurando somente o acesso Muse -> Windows via SSH/Tailscale.'
}
else {
  Write-Host 'Este wizard prepara o daemon opcional do Antigravity no Windows.'
  Write-Host 'O Muse continua executando diretamente via SSH; a CLI agy e uma rota adicional.'
}
Write-Host 'Alteracoes SSH/firewall exigem confirmacao explicita + UAC.'

if ($SshOnly) {
  if (-not (Test-Path (Join-Path $PSScriptRoot 'setup-ssh-tailscale.ps1'))) { throw 'scripts\setup-ssh-tailscale.ps1 nao encontrado.' }
}
else {
  if (-not (Test-Path $sourceDaemon)) {
    throw "Pasta daemon nao encontrada: $sourceDaemon. Execute o wizard a partir do repositorio Arpejo."
  }
  foreach ($file in $requiredFiles) {
    if (-not (Test-Path (Join-Path $sourceDaemon $file))) {
      throw "Arquivo obrigatorio ausente: daemon\$file"
    }
  }
}

if (-not $SshOnly) {
Write-Section '1/7 - verificando dependencias'
$nodePath = Get-CommandPath @('node.exe', 'node')
$nodeOk = $false
if ($nodePath) {
  try {
    $nodeVersion = (& $nodePath --version 2>$null | Select-Object -First 1).ToString().Trim()
    if ($nodeVersion -match '^v?(\d+)\.') {
      $nodeMajor = [int]$Matches[1]
      $nodeOk = ($nodeMajor -ge 22)
      if ($nodeOk) { Write-Status 'Node.js' 'OK' "$nodeVersion em $nodePath" }
      else { Write-Status 'Node.js' 'FALTA' "$nodeVersion encontrado; o daemon requer Node.js 22 ou superior." }
    }
    else { Write-Status 'Node.js' 'ATENCAO' "Versao nao identificada: $nodeVersion" }
  }
  catch { Write-Status 'Node.js' 'ATENCAO' 'Executavel encontrado, mas nao foi possivel consultar a versao.' }
}
else { Write-Status 'Node.js' 'FALTA' 'Instale Node.js 22+ em https://nodejs.org/.' }

$agyPath = Get-CommandPath @('agy.exe', 'agy')
$agyOk = [bool]$agyPath
if ($agyPath) {
  $agyVersion = 'CLI encontrada'
  try { $agyVersion = (& $agyPath --version 2>&1 | Select-Object -First 1).ToString().Trim() } catch {}
  Write-Status 'Antigravity CLI' 'OK' "$agyVersion - $agyPath"
  Write-Status 'Login Google' 'ATENCAO' 'A presenca da CLI nao confirma autenticacao; rode agy no terminal do desktop e conclua o login.'
}
else {
  $fallbackAgy = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
  if (Test-Path $fallbackAgy) { $agyPath = $fallbackAgy; $agyOk = $true; Write-Status 'Antigravity' 'OK' "CLI encontrada em $agyPath" }
  else { $agyPath = 'agy'; $agyOk = $false; Write-Status 'Antigravity CLI' 'FALTA' 'Instale a CLI antes de configurar a ponte opcional.' }
}

$gitPath = Get-CommandPath @('git.exe', 'git')
if ($gitPath) { Write-Status 'Git' 'OK' $gitPath }
else { Write-Status 'Git' 'FALTA' 'Instale Git for Windows: https://git-scm.com/download/win.' }
}

$tailscalePath = Get-CommandPath @('tailscale.exe', 'tailscale')
$tailscaleIp = $null
if ($tailscalePath) {
  try { $tailscaleIp = (& $tailscalePath ip -4 2>$null | Select-Object -First 1).ToString().Trim() } catch {}
  if ($tailscaleIp -match '^100\.') { Write-Status 'Tailscale' 'OK' "Conectado - IP $tailscaleIp" }
  else { Write-Status 'Tailscale' 'ATENCAO' 'Instalado, mas sem IP Tailscale ativo. Entre na mesma tailnet da VM.' }
}
else { Write-Status 'Tailscale' 'FALTA' 'Instale em https://tailscale.com/download/windows.' }

$sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
if ($sshd -and $sshd.Status -eq 'Running') { Write-Status 'OpenSSH Server' 'OK' 'Servico sshd em execucao.' }
elseif ($sshd) { Write-Status 'OpenSSH Server' 'ATENCAO' "Servico encontrado, estado: $($sshd.Status)." }
else { Write-Status 'OpenSSH Server' 'ATENCAO' 'Ainda nao instalado. O passo 6/7 pode instalar e endurecer o OpenSSH, apos sua confirmacao e UAC.' }

if ($SshOnly) {
  Write-Section 'Modo basico - Muse direto via SSH/Tailscale'
  $sshConfigured = Invoke-SshSetup -TailscaleIp $tailscaleIp
  Write-Host "Usuario Windows: $env:USERNAME"
  if ($tailscaleIp -match '^100\.') {
    Write-Host "IP Tailscale deste PC: $tailscaleIp"
    Write-Host "BRIDGE_TARGET='$env:USERNAME@$tailscaleIp'" -ForegroundColor Cyan
  }
  Write-Host 'Na VM do Muse, mantenha BRIDGE_KEY apontando para a chave privada usada no teste SSH.'
  Write-Host 'Valide SSH com hostname antes de usar o fluxo normal.'
  if ($sshConfigured) { exit 0 } else { exit 4 }
}

if (-not $nodeOk) {
  Write-Host ''
  Write-Host 'O Node.js 22+ e necessario para iniciar o daemon. Instale-o e execute o wizard novamente.' -ForegroundColor Yellow
  exit 2
}
if (-not $gitPath) {
  Write-Host 'Git for Windows e necessario para validar o repositorio. Instale-o e execute o wizard novamente.' -ForegroundColor Yellow
  exit 3
}
if (-not $agyOk) {
  Write-Host 'Antigravity CLI (agy) nao encontrada. Instale-a antes de configurar o despacho opcional e execute o wizard novamente.' -ForegroundColor Yellow
  exit 4
}

Write-Section '2/7 - escolhendo o projeto'
Write-Host 'Procurando repositorios Git neste PC...'
# @(...) mantem o resultado como array mesmo com 0 ou 1 repo.
# Sem isso, 1 repo vira string escalar e $discovered[0] vira 'C'.
$discovered = @(Find-GitRepos)
$repoPath = ''
if ($discovered.Count -gt 0) {
  Write-Host ''
  Write-Host 'Repositorios encontrados:'
  for ($i = 0; $i -lt $discovered.Count; $i++) {
    Write-Host ("  [{0}] {1}" -f ($i + 1), $discovered[$i])
  }
  Write-Host '  [0] Digitar outro caminho'
  Write-Host ''
  while ($true) {
    $choice = (Read-Host 'Escolha um numero').Trim()
    if ($choice -eq '0') { break }
    $n = 0
    if ([int]::TryParse($choice, [ref]$n) -and $n -ge 1 -and $n -le $discovered.Count) {
      $repoPath = $discovered[$n - 1]
      break
    }
    Write-Host 'Numero invalido.' -ForegroundColor Yellow
  }
}
if ([string]::IsNullOrWhiteSpace($repoPath)) {
  $repoPath = (Read-Host 'Caminho local do repositorio Git no Windows').Trim().Trim('"')
}

$repoRoot = $null
while (-not $repoRoot) {
  if (-not (Test-Path -LiteralPath $repoPath -PathType Container)) {
    Write-Host 'Diretorio nao encontrado.' -ForegroundColor Yellow
    $repoPath = (Read-Host 'Caminho local do repositorio Git no Windows').Trim().Trim('"')
    continue
  }
  if (-not $gitPath) {
    Write-Host 'Git nao esta instalado; nao e possivel validar o repositorio.' -ForegroundColor Red
    exit 3
  }
  try {
    Push-Location -LiteralPath $repoPath
    # O git escreve o caminho em UTF-8, mas o PowerShell 5.1 decodifica
    # a saida de programas nativos com [Console]::OutputEncoding (CP850
    # no Windows PT-BR). Sem ajustar para UTF-8, "Area de Trabalho"
    # vira mojibake e o Resolve-Path falha, rejeitando um repo valido.
    $prevOutputEncoding = $null
    try { $prevOutputEncoding = [Console]::OutputEncoding } catch {}
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
    try {
      $gitOut = & $gitPath rev-parse --show-toplevel 2>$null
      $gitCode = $LASTEXITCODE
      $repoRoot = ($gitOut | Select-Object -First 1)
      if ($gitCode -ne 0 -or [string]::IsNullOrWhiteSpace($repoRoot)) { $repoRoot = $null }
      else { $repoRoot = (Resolve-Path -LiteralPath $repoRoot).Path }
    }
    finally {
      if ($prevOutputEncoding) { try { [Console]::OutputEncoding = $prevOutputEncoding } catch {} }
      Pop-Location
    }
  }
  catch { $repoRoot = $null }
  if (-not $repoRoot) {
    Write-Host 'Esse diretorio nao parece ser um repositorio Git valido.' -ForegroundColor Yellow
    $repoPath = (Read-Host 'Caminho local do repositorio Git no Windows').Trim().Trim('"')
  }
}
$repoPath = (Resolve-Path -LiteralPath $repoPath).Path
Write-Status 'Repositorio' 'OK' "Diretorio selecionado: $repoPath | raiz Git: $repoRoot"

# Normaliza diacriticos (Area -> Area, acao -> acao) e colapsa hifens
# repetidos, para nomes de pasta com acento nao virarem hifens duplos.
$leafName = Split-Path -Leaf $repoPath
$decomposed = $leafName.Normalize([System.Text.NormalizationForm]::FormD)
$withoutDiacritics = -join ($decomposed.ToCharArray() | Where-Object {
  [System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne [System.Globalization.UnicodeCategory]::NonSpacingMark
})
$defaultId = $withoutDiacritics -replace '[^A-Za-z0-9_-]', '-'
$defaultId = $defaultId -replace '-{2,}', '-'
$defaultId = $defaultId.Trim('-')
if ($defaultId.Length -gt 40) { $defaultId = $defaultId.Substring(0, 40).Trim('-') }
if ($defaultId -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{1,39}$') { $defaultId = '' }
$projectId = ''
while ($projectId -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{1,39}$') {
  $projectId = (Read-Default 'ID curto do projeto (2-40 caracteres, letras/numeros/_/-)' $defaultId).Trim()
  if ($projectId -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{1,39}$') {
    Write-Host 'ID invalido. Exemplo: meu-projeto' -ForegroundColor Yellow
  }
}

$branch = ''
while (-not (Test-BranchName $branch)) {
  $branch = (Read-Default 'Branch padrao para tarefas (nunca main/master)' 'feat/arpejo-work').Trim()
  if (-not (Test-BranchName $branch)) { Write-Host 'Branch invalida ou protegida. Use, por exemplo, feat/minha-tarefa.' -ForegroundColor Yellow }
}

Write-Section '3/7 - preparando os arquivos locais'
$InstallPath = [Environment]::ExpandEnvironmentVariables($InstallPath)
if (-not [System.IO.Path]::IsPathRooted($InstallPath)) { throw 'InstallPath precisa ser absoluto.' }
New-Item -ItemType Directory -Path $InstallPath -Force | Out-Null
foreach ($file in $requiredFiles) {
  Copy-Item -LiteralPath (Join-Path $sourceDaemon $file) -Destination (Join-Path $InstallPath $file) -Force
}
Write-Status 'Arquivos' 'OK' "Daemon copiado para $InstallPath"

Write-Section '4/7 - configurando a allowlist'
$configPath = Join-Path $InstallPath 'allowed-projects.json'
$existingConfig = $null
if (Test-Path $configPath) {
  try { $existingJson = [System.IO.File]::ReadAllText($configPath, [System.Text.Encoding]::UTF8); $existingConfig = $existingJson | ConvertFrom-Json }
  catch { throw "O arquivo existente nao e JSON valido: $configPath. Corrija-o ou faca backup manual antes de continuar." }
  $backupPath = $configPath + '.backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
  Copy-Item -LiteralPath $configPath -Destination $backupPath
  Write-Status 'Backup' 'OK' $backupPath
}

$existingModels = @()
if ($existingConfig -and $existingConfig.allowedModels) { $existingModels = @($existingConfig.allowedModels) }
$modelDefault = if ($existingModels.Count -gt 0) { $existingModels -join ',' } else { $defaultModels -join ',' }
Write-Host 'Informe os IDs exatos de modelo aceitos pela sua instalacao do agy.' -ForegroundColor DarkGray
Write-Host 'Modelos padrao:' -ForegroundColor DarkGray
foreach ($modelLine in ($modelDefault -split ',')) { Write-Host ("  - " + $modelLine.Trim()) -ForegroundColor DarkGray }
$modelInput = Read-Host 'Enter para aceitar, ou digite os modelos separados por virgula'
if ([string]::IsNullOrWhiteSpace($modelInput)) { $modelInput = $modelDefault }
$allowedModels = @($modelInput.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
if ($allowedModels.Count -eq 0) { throw 'A lista de modelos nao pode ficar vazia.' }
foreach ($modelName in $allowedModels) {
  if ($modelName -notmatch '^[A-Za-z0-9._:/-]+$') { throw "ID de modelo invalido: $modelName" }
}

$currentProjects = @()
if ($existingConfig -and $existingConfig.projects) { $currentProjects = @($existingConfig.projects) }
$newProject = [ordered]@{ id = $projectId; path = $repoPath; defaultBranch = $branch }
$updatedProjects = @()
$replaced = $false
foreach ($item in $currentProjects) {
  if ($item.id -eq $projectId) { $updatedProjects += [pscustomobject]$newProject; $replaced = $true }
  else { $updatedProjects += $item }
}
if (-not $replaced) { $updatedProjects += [pscustomobject]$newProject }

$resolvedAgyPath = $agyPath
if ($existingConfig -and $agyPath -eq 'agy' -and $existingConfig.agyPath) { $resolvedAgyPath = [string]$existingConfig.agyPath }
$agySettings = ''
if ($existingConfig -and $existingConfig.agySettings) { $agySettings = [string]$existingConfig.agySettings }
$settingsInput = Read-Default 'Caminho de settings.json do agy (opcional; Enter mantem)' $agySettings
if ($settingsInput) {
  $settingsInput = [Environment]::ExpandEnvironmentVariables($settingsInput.Trim('"'))
  if (-not (Test-Path -LiteralPath $settingsInput -PathType Leaf)) {
    Write-Host 'Arquivo de settings nao encontrado; a configuracao opcional sera ignorada.' -ForegroundColor Yellow
    $settingsInput = $agySettings
  }
  else { $settingsInput = (Resolve-Path -LiteralPath $settingsInput).Path }
}

$agyMode = if ($existingConfig -and $existingConfig.agyMode) { [string]$existingConfig.agyMode } else { 'accept-edits' }
$agyPromptFlag = if ($existingConfig -and $existingConfig.agyPromptFlag) { [string]$existingConfig.agyPromptFlag } else { '--print' }
$agyTimeoutSeconds = if ($existingConfig -and $existingConfig.agyTimeoutSeconds) { [int]$existingConfig.agyTimeoutSeconds } else { 900 }

$config = [ordered]@{
  agyMode = $agyMode
  agyPath = $resolvedAgyPath
  agyPromptFlag = $agyPromptFlag
  agyTimeoutSeconds = $agyTimeoutSeconds
  allowedModels = $allowedModels
  listen = '127.0.0.1'
  port = 4891
  projects = $updatedProjects
}
if ($settingsInput) { $config.agySettings = $settingsInput }
Write-JsonNoBom -Path $configPath -Value $config
Write-Status 'Configuracao' 'OK' "$configPath - $($updatedProjects.Count) projeto(s) autorizado(s)."
Write-Host 'O daemon permanece preso a 127.0.0.1; o wizard nao oferece opcao para expor a porta na rede.' -ForegroundColor DarkGray

Write-Section '5/7 - iniciando e validando o daemon'
$tokenPath = Join-Path $env:LOCALAPPDATA 'antigravity-bridge\token.txt'
$keepExistingDaemon = $false
$health = Test-DaemonHealth -TokenPath $tokenPath -Port 4891 -ExpectedProject $projectId
if ($health -and -not $SkipStart) {
  Write-Status 'Daemon' 'ATENCAO' "Ja existe um daemon respondendo na porta 4891 (versao $($health.version))."
  $restartAnswer = Read-Default 'Encerrar esse daemon e iniciar a copia configurada por este wizard? (s/N)' 'N'
  if ($restartAnswer -match '^(s|sim|y|yes)$') {
    $token = [System.IO.File]::ReadAllText($tokenPath, [System.Text.Encoding]::UTF8).Trim()
    try {
      Invoke-RestMethod -Uri 'http://127.0.0.1:4891/shutdown' -Method Post `
        -Headers @{ Authorization = "Bearer $token" } -TimeoutSec 3 | Out-Null
    }
    catch { Write-Host 'O daemon pode ja estar encerrando; aguardando a porta liberar.' -ForegroundColor DarkGray }
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
      Start-Sleep -Seconds 1
      $health = Test-DaemonHealth -TokenPath $tokenPath -Port 4891 -ExpectedProject $projectId
      if (-not $health) { break }
    }
    if ($health) {
      $keepExistingDaemon = $true
      Write-Status 'Daemon' 'FALTA' 'O daemon anterior ainda responde; nao vou iniciar uma segunda instancia na mesma porta.'
    }
  }
  else {
    $keepExistingDaemon = $true
    Write-Status 'Daemon' 'ATENCAO' 'Mantive a instancia atual. Confirme que ela usa a mesma pasta de configuracao; o wizard nao iniciou outra copia.'
  }
}
elseif ($health -and $SkipStart) {
  $keepExistingDaemon = $true
  Write-Status 'Daemon' 'ATENCAO' 'Daemon existente mantido; -SkipStart impediu reinicio.'
}

if (-not $health -and -not $SkipStart) {
  $startNow = Read-Default 'Deseja iniciar o daemon agora? (S/n)' 'S'
  if ($startNow -match '^(s|sim|y|yes)$') {
    $launcher = Join-Path $InstallPath 'start-daemon.bat'
    if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
      throw "Launcher do daemon nao encontrado: $launcher"
    }
    # O VBS e o caminho de inicializacao testado do projeto. Inclui o diretorio
    # do Node detectado no PATH deste processo para que node.exe seja localizado.
    $oldPath = $env:Path
    try {
      $nodeDirectory = Split-Path -Parent $nodePath
      if ($nodeDirectory) { $env:Path = "$nodeDirectory;$oldPath" }
      $cmdArgs = '/d /c ""{0}""' -f $launcher
      $launcherProcess = Start-Process -FilePath $env:ComSpec -ArgumentList $cmdArgs `
        -WorkingDirectory $InstallPath -WindowStyle Hidden -Wait -PassThru
      if ($launcherProcess.ExitCode -ne 0) {
        throw "start-daemon.bat terminou com codigo $($launcherProcess.ExitCode)."
      }
    }
    finally { $env:Path = $oldPath }
    $health = $null
    for ($attempt = 0; $attempt -lt 15 -and -not $health; $attempt++) {
      Start-Sleep -Seconds 1
      $health = Test-DaemonHealth -TokenPath $tokenPath -Port 4891 -ExpectedProject $projectId
    }
    if ($health -and ($health.projects -contains $projectId)) {
      Write-Status 'Daemon' 'OK' "Saude confirmada. Versao: $($health.version); projetos: $($health.projects -join ', ')."
    }
    elseif ($health) {
      Write-Status 'Daemon' 'ATENCAO' 'O endpoint respondeu, mas o projeto nao apareceu na allowlist retornada.'
    }
    else {
      Write-Status 'Daemon' 'FALTA' "Nao foi possivel validar /health. Verifique se node.exe permaneceu em execucao; para diagnostico, rode node bridge-daemon.js em um PowerShell aberto em $InstallPath."
    }
  }
  else { Write-Status 'Daemon' 'ATENCAO' 'Inicio adiado. Execute daemon\start-daemon.bat para iniciar.' }
}
elseif ($SkipStart -and -not $health) {
  Write-Status 'Daemon' 'ATENCAO' 'Inicio ignorado por parametro. Execute daemon\start-daemon.bat para iniciar.'
}
elseif ($health) {
  Write-Status 'Daemon' 'ATENCAO' 'Nenhuma instancia nova iniciada. Verifique a porta 4891 e a pasta de configuracao ativa.'
}

Write-Section '6/7 - SSH seguro (opcional)'
if (-not $SkipSshSetup) {
  $sshAnswer = Read-Default 'Deseja configurar OpenSSH Server para a VM do Muse? Isso altera sshd/firewall e exige elevacao. (s/N)' 'N'
  if ($sshAnswer -match '^(s|sim|y|yes)$') {
    [void](Invoke-SshSetup -TailscaleIp $tailscaleIp)
  }
  else { Write-Status 'SSH' 'ATENCAO' 'Configuracao SSH adiada; pode ser feita depois com scripts\setup-ssh-tailscale.ps1.' }
}
else { Write-Status 'SSH' 'ATENCAO' 'Ignorado por parametro.' }

Write-Section '7/7 - inicializacao automatica e proximo passo'
if (-not $SkipStartup -and -not $keepExistingDaemon) {
  $startupAnswer = Read-Default 'Iniciar o daemon automaticamente quando voce entrar no Windows? (S/n)' 'S'
  if ($startupAnswer -match '^(s|sim|y|yes)$') {
    $startupScript = Join-Path $InstallPath 'install-startup.bat'
    if (-not (Test-Path -LiteralPath $startupScript -PathType Leaf)) {
      throw "Instalador de Startup nao encontrado: $startupScript"
    }
    $startupArgs = '/d /c ""{0}""' -f $startupScript
    $startupProcess = Start-Process -FilePath $env:ComSpec -ArgumentList $startupArgs `
      -WorkingDirectory $InstallPath -WindowStyle Hidden -Wait -PassThru
    if ($startupProcess.ExitCode -eq 0) {
      $startupFile = Join-Path (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup') 'ArpejoBridgeDaemon.lnk'
      Write-Status 'Startup' 'OK' $startupFile
    }
    else { Write-Status 'Startup' 'FALTA' "install-startup.bat terminou com codigo $($startupProcess.ExitCode)." }
  }
  else { Write-Status 'Startup' 'ATENCAO' 'Nao instalado. Voce pode usar daemon\install-startup.bat depois.' }
}
elseif ($keepExistingDaemon) { Write-Status 'Startup' 'ATENCAO' 'Nao instalado porque uma instancia anterior foi mantida ativa.' }
else { Write-Status 'Startup' 'ATENCAO' 'Ignorado por parametro.' }

Write-Host ''
Write-Host 'CONFIGURACAO WINDOWS CONCLUIDA' -ForegroundColor Green
Write-Host "Daemon: $InstallPath\bridge-daemon.js"
Write-Host "Config: $configPath"
Write-Host "Monitor: http://127.0.0.1:4891/"
Write-Host "Usuario Windows: $env:USERNAME"
if ($tailscaleIp -match '^100\.') {
  Write-Host "IP Tailscale deste PC: $tailscaleIp"
  $bridgeTarget = "$env:USERNAME@$tailscaleIp"
}
else { $bridgeTarget = "$env:USERNAME@IP_TAILSCALE_DO_PC" }
Write-Host ''
Write-Host 'Proximos passos - VM Linux do Muse:' -ForegroundColor Cyan
Write-Host '  1. A chave publica deveria ter sido preparada ANTES deste wizard e colada na etapa SSH.'
Write-Host '  2. Na VM, definir BRIDGE_TARGET e BRIDGE_KEY com os valores abaixo.'
Write-Host '  3. Se sua VM usa um proxy SSH do runtime, preserve BRIDGE_PROXY e a configuracao ja existente.'
Write-Host '  4. Validar SSH com hostname antes de usar o fluxo normal.'
Write-Host '  5. Fazer um despacho de escrita em branch descartavel somente depois do teste de leitura.'
Write-Host ''
Write-Host 'Copie e cole na VM do Muse:' -ForegroundColor Cyan
Write-Host "  export BRIDGE_TARGET='$bridgeTarget'"
Write-Host '  export BRIDGE_KEY="$HOME/.ssh/id_ed25519"'
Write-Host ''
Write-Host 'Importante: o wizard nao instala Tailscale, Node ou agy, nao autentica o Google e nao amplia a allow-list do agy. O passo SSH pode habilitar o recurso OpenSSH do Windows e alterar sshd/firewall somente apos confirmacao e UAC.' -ForegroundColor Yellow
