$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$failures = 0

function Assert-True([bool]$Condition, [string]$Message) {
  if ($Condition) {
    Write-Host "[PASS] $Message" -ForegroundColor Green
  } else {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    $script:failures++
  }
}

# 1. Validacao sintatica de todos os arquivos .ps1 do repositorio
$psFiles = Get-ChildItem -Path $repoRoot -Filter '*.ps1' -Recurse | Where-Object { $_.FullName -notmatch '\\experimental\\' }
foreach ($file in $psFiles) {
  $tokens = $null
  $errors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
  Assert-True ($errors.Count -eq 0) "Sintaxe PowerShell valida: $($file.FullName)"
}

# 2. Carrega definicoes de funcoes do setup-wizard.ps1 sem executar o fluxo interativo
$wizardPath = Join-Path $repoRoot 'scripts\setup-wizard.ps1'
$wizardAst = [System.Management.Automation.Language.Parser]::ParseFile($wizardPath, [ref]$null, [ref]$null)
$fnDefs = $wizardAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
foreach ($fn in $fnDefs) {
  if ($fn.Name -in @('Test-BranchName', 'ConvertTo-ProjectId', 'Find-GitReposIn', 'Find-GitRepos', 'Write-JsonNoBom')) {
    Invoke-Expression $fn.Extent.Text
  }
}
$skipDirNames = @('node_modules', '.git', '.vs', 'packages', 'Library', 'AppData')

# 3. Test-BranchName (case-insensitive main/master/HEAD)
Assert-True (-not (Test-BranchName 'main')) 'Test-BranchName bloqueia main'
Assert-True (-not (Test-BranchName 'MAIN')) 'Test-BranchName bloqueia MAIN'
Assert-True (-not (Test-BranchName 'Master')) 'Test-BranchName bloqueia Master'
Assert-True (-not (Test-BranchName 'HEAD')) 'Test-BranchName bloqueia HEAD'
Assert-True (-not (Test-BranchName 'feat/a..b')) 'Test-BranchName bloqueia ..'
Assert-True (Test-BranchName 'feat/arpejo-work') 'Test-BranchName aceita feat/arpejo-work'

# 4. ConvertTo-ProjectId com acentos e espacos
Assert-True ((ConvertTo-ProjectId 'Projeto Área 01') -eq 'Projeto-Area-01') 'ConvertTo-ProjectId normaliza acentos sem hifens duplicados'

# 5. Find-GitReposIn + validacao Git em caminho com acento + teste de 1 unico repo
$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("arpejo-ps-test-" + [guid]::NewGuid().ToString('N'))
try {
  $accentParent = Join-Path $tmpDir 'Área de Trabalho'
  $accentRepo = Join-Path $accentParent 'repo-ação'
  New-Item -ItemType Directory -Path $accentRepo -Force | Out-Null

  $gitExe = (Get-Command git.exe -ErrorAction Stop).Source
  Push-Location -LiteralPath $accentRepo
  try {
    & $gitExe init | Out-Null
  } finally {
    Pop-Location
  }

  $found = @(Find-GitReposIn -Path $tmpDir -Depth 3)
  Assert-True ($found.Count -eq 1) 'Descoberta com exatamente 1 repo retorna colecao de tamanho 1'
  Assert-True ($found[0] -eq $accentRepo) "Item [0] e o caminho completo e nao o caractere 'C': $($found[0])"

  # Validacao Git com UTF-8 no OutputEncoding (simula o bloco do wizard no PowerShell 5.1)
  Push-Location -LiteralPath $accentRepo
  $prevEnc = $null
  try { $prevEnc = [Console]::OutputEncoding } catch {}
  try {
    try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch {}
    $gitOut = & $gitExe rev-parse --show-toplevel 2>$null
    $gitCode = $LASTEXITCODE
    $resolvedRoot = (Resolve-Path -LiteralPath ($gitOut | Select-Object -First 1)).Path
  } finally {
    if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch {} }
    Pop-Location
  }
  Assert-True ($gitCode -eq 0 -and $resolvedRoot -eq $accentRepo) 'git rev-parse valida repo em pasta com acento (Área de Trabalho)'

  # 5b. Find-GitRepos com 0, 1 e 2 repositorios (sem array aninhado)
  $savedProfile = $env:USERPROFILE
  $savedOneDrive = $env:OneDrive
  $savedOneDriveCommercial = $env:OneDriveCommercial
  try {
    $env:OneDrive = $null
    $env:OneDriveCommercial = $null
    $emptyRoot = Join-Path $tmpDir 'vazio'
    New-Item -ItemType Directory -Path $emptyRoot -Force | Out-Null
    $env:USERPROFILE = $emptyRoot
    $none = @(Find-GitRepos)
    Assert-True ($none.Count -eq 0) 'Find-GitRepos com 0 repos retorna colecao vazia'
    $oneRoot = Join-Path $tmpDir 'um'
    $oneRepo = Join-Path $oneRoot 'repo1'
    New-Item -ItemType Directory -Path $oneRepo -Force | Out-Null
    Push-Location -LiteralPath $oneRepo
    try { & $gitExe init | Out-Null } finally { Pop-Location }
    $env:USERPROFILE = $oneRoot
    $one = @(Find-GitRepos)
    Assert-True ($one.Count -eq 1) 'Find-GitRepos com 1 repo retorna colecao de tamanho 1'
    Assert-True ($one[0] -is [string]) 'Find-GitRepos com 1 repo retorna string, nao array aninhado'
    Assert-True ($one[0] -eq $oneRepo) 'Find-GitRepos com 1 repo retorna o caminho completo'
    $twoRoot = Join-Path $tmpDir 'dois'
    $twoRepoA = Join-Path $twoRoot 'repoA'
    $twoRepoB = Join-Path $twoRoot 'repoB'
    New-Item -ItemType Directory -Path $twoRepoA, $twoRepoB -Force | Out-Null
    foreach ($r in @($twoRepoA, $twoRepoB)) {
      Push-Location -LiteralPath $r
      try { & $gitExe init | Out-Null } finally { Pop-Location }
    }
    $env:USERPROFILE = $twoRoot
    $two = @(Find-GitRepos)
    Assert-True ($two.Count -eq 2) 'Find-GitRepos com 2 repos retorna colecao de tamanho 2'
    Assert-True (($two | Where-Object { $_ -is [string] }).Count -eq 2) 'Find-GitRepos com 2 repos retorna strings, nao array aninhado'
    Assert-True (($two -contains $twoRepoA) -and ($two -contains $twoRepoB)) 'Find-GitRepos com 2 repos retorna os dois caminhos'
  } finally {
    $env:USERPROFILE = $savedProfile
    $env:OneDrive = $savedOneDrive
    $env:OneDriveCommercial = $savedOneDriveCommercial
  }

  # 6. Round-trip UTF-8 sem BOM em allowed-projects.json
  $jsonPath = Join-Path $tmpDir 'allowed-projects.json'
  Write-JsonNoBom -Path $jsonPath -Value ([ordered]@{
    listen = '127.0.0.1'
    port = 4891
    projects = @([ordered]@{ id = 'repo-acao'; path = $accentRepo; defaultBranch = 'feat/work' })
  })
  $bytes = [System.IO.File]::ReadAllBytes($jsonPath)
  $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
  Assert-True (-not $hasBom) 'Write-JsonNoBom grava UTF-8 sem BOM'
  $parsed = [System.IO.File]::ReadAllText($jsonPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
  Assert-True ($parsed.projects[0].path -eq $accentRepo) 'Caminho com acento preservado na leitura UTF-8'

  # 7. Teste da logica de split do sshd_config antes de Match Group administrators
  $sampleCfg = @"
Port 22
#PubkeyAuthentication yes
#PasswordAuthentication yes

Match Group administrators
       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
"@
  $matchBlock = [regex]::Match($sampleCfg, '(?im)^\s*Match\b')
  $globalPart = $sampleCfg.Substring(0, $matchBlock.Index)
  $matchPart = $sampleCfg.Substring($matchBlock.Index)
  $globalPart = $globalPart -replace '(?m)^#?\s*PubkeyAuthentication\s+.*$', 'PubkeyAuthentication yes'
  $globalPart = $globalPart -replace '(?m)^#?\s*PasswordAuthentication\s+.*$', 'PasswordAuthentication no'
  if ($globalPart -match '(?m)^#?\s*KbdInteractiveAuthentication\s+') {
    $globalPart = $globalPart -replace '(?m)^#?\s*KbdInteractiveAuthentication\s+.*$', 'KbdInteractiveAuthentication no'
  }
  $globalPart = $globalPart -replace '(?m)^#?\s*ChallengeResponseAuthentication\s+.*$', 'ChallengeResponseAuthentication no'
  if ($globalPart -notmatch '(?m)^(?:KbdInteractiveAuthentication|ChallengeResponseAuthentication) no\s*$') {
    $globalPart = $globalPart.TrimEnd() + "`r`nChallengeResponseAuthentication no`r`n"
  }
  $finalCfg = $globalPart.TrimEnd() + "`r`n`r`n" + $matchPart
  $idxPwd = $finalCfg.IndexOf('PasswordAuthentication no')
  $idxChal = $finalCfg.IndexOf('ChallengeResponseAuthentication no')
  $idxMatch = $finalCfg.IndexOf('Match Group administrators')
  Assert-True ($idxPwd -ge 0 -and $idxChal -ge 0 -and $idxPwd -lt $idxMatch -and $idxChal -lt $idxMatch) 'Diretivas globais ficam antes do bloco Match Group administrators'
  Assert-True ($finalCfg -notmatch 'KbdInteractiveAuthentication') 'sshd_config nao ganha KbdInteractiveAuthentication em OpenSSH antigo'
}
finally {
  if (Test-Path -LiteralPath $tmpDir) {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

if ($failures -gt 0) {
  Write-Error "$failures teste(s) falharam."
  exit 1
}
Write-Host 'Todos os testes PowerShell passaram.' -ForegroundColor Green
