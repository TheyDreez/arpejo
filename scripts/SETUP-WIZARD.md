# Arpejo Setup Wizard (Windows)

O `setup-wizard.ps1` oferece **dois caminhos**: `-SshOnly` prepara o acesso SSH/Tailscale para o Muse executar diretamente no Windows; sem esse parâmetro, configura a ponte opcional do Antigravity, copia os arquivos do daemon Node, cria/atualiza `allowed-projects.json`, inicia o daemon pelo launcher oficial, testa `/health` e pode adicionar um atalho único à inicialização do logon.

> O modelo do Muse continua rodando na VM/nuvem. O que roda no Windows são as ferramentas e os processos de desenvolvimento acessados remotamente via SSH. O daemon Node e a CLI `agy` são opcionais e só entram no despacho ao Antigravity.

## Requisitos

**Modo básico (`-SshOnly`):** Windows 10/11 com Windows PowerShell 5.1+ ou PowerShell 7+, Tailscale instalado e conectado no PC Windows. Não exige Node.js, Git nem Antigravity.

**Ponte opcional Antigravity:** Windows 10/11 com PowerShell 5.1+ ou PowerShell 7+, Node.js 22+, Git for Windows e Antigravity CLI (`agy`) instalada. A autenticação Google precisa ser concluída manualmente na sessão interativa do desktop. Tailscale é necessário quando a VM acessa o PC diretamente pela tailnet.

O wizard detecta dependências, mas não instala Tailscale, Node.js, Git ou `agy`. O passo SSH pode habilitar o recurso opcional OpenSSH Server do Windows; isso exige confirmação explícita e UAC.

## 1. Preparar a VM Linux primeiro

A chave pública é solicitada durante a etapa SSH do wizard Windows. Portanto, prepare a chave **antes** de iniciar o wizard.

### VM conectada diretamente ao Tailscale

```bash
bash scripts/prepare-muse-vm.sh
```

O helper verifica o Tailscale, cria uma chave Ed25519 dedicada se ainda não existir e mostra apenas a chave pública. A chave privada permanece na VM. Se uma chave já existir em `BRIDGE_KEY`, ela será preservada.

### VM que usa proxy SSH do runtime

Se a VM não participa diretamente da tailnet e já alcança o PC por um proxy SSH fornecido pelo runtime, não force a verificação Tailscale. Preserve a chave e o proxy que já funcionam:

```bash
BRIDGE_KEY="$HOME/.ssh/id_ed25519" bash scripts/prepare-muse-vm.sh --no-tailscale
```

Esse modo não configura nem substitui `BRIDGE_PROXY` ou `ProxyCommand`; apenas verifica/prepara o par de chaves e imprime a chave pública. Se a chave não existir, execute o helper em um terminal interativo para responder ao `ssh-keygen`.

## 2. Executar no Windows - somente Muse direto

Se você quer apenas que o Muse acesse o Windows por SSH, não precisa instalar Node.js, Git nem Antigravity. Com a chave pública preparada no passo anterior, abra PowerShell na raiz do repositório Arpejo:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\scripts\setup-wizard.ps1 -SshOnly
```

O modo `-SshOnly` verifica o Tailscale do PC Windows, solicita a chave pública e chama `setup-ssh-tailscale.ps1` somente após confirmação e elevação UAC. Ele não instala o daemon Antigravity. A regra de firewall criada limita conexões SSH à faixa Tailscale `100.64.0.0/10`; a topologia de proxy deve encaminhar a conexão dentro desse escopo.

## 3. Executar no Windows - ponte opcional Antigravity

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\scripts\setup-wizard.ps1
```

O script pergunta o ID do projeto, o caminho local do repositório Git, uma branch de trabalho que não pode ser `main` nem `master`, os IDs de modelos permitidos e, opcionalmente, o caminho do `settings.json` do `agy`. Também pode configurar o OpenSSH Server, mas somente após confirmação explícita, chave pública fornecida e elevação UAC.

Por padrão, instala os arquivos em:

```text
%LOCALAPPDATA%\Arpejo\daemon
```

Esse é o único diretório de instalação recomendado pelo wizard e pela documentação manual. O arquivo `allowed-projects.json` existente é lido como UTF-8 (inclusive caminhos com acentos) e preservado em backup com data/hora antes de ser atualizado. Projetos já configurados são mantidos; o projeto informado é adicionado ou atualizado. O daemon continua ouvindo exclusivamente em `127.0.0.1:4891`.

O token e os dados operacionais do daemon permanecem em outro diretório de dados, `%LOCALAPPDATA%\antigravity-bridge`; isso não é uma segunda instalação do programa.

Parâmetros úteis:

```powershell
# Escolher outro diretório de instalação, se realmente necessário
.\scripts\setup-wizard.ps1 -InstallPath "$env:LOCALAPPDATA\Arpejo\daemon-custom"

# Preparar configuração sem iniciar o daemon ou alterar SSH/inicialização automática
.\scripts\setup-wizard.ps1 -SkipStart -SkipSshSetup -SkipStartup

# Configurar sem adicionar inicialização automática
.\scripts\setup-wizard.ps1 -SkipStartup

# Pular a etapa opcional de SSH/firewall
.\scripts\setup-wizard.ps1 -SkipSshSetup
```

## O que o wizard não faz

O wizard não instala Tailscale, Node.js, Git ou `agy`, não autentica contas Google, não gera nem transmite chaves SSH e não amplia permissões do Antigravity CLI. O helper da VM gera a chave localmente na VM. O wizard só executa `scripts/setup-ssh-tailscale.ps1` se você solicitar explicitamente, fornecer uma chave pública e aprovar a elevação UAC. Esse script pode habilitar o recurso OpenSSH Server do Windows, alterar `sshd_config`, iniciar o serviço e substituir regras de firewall SSH; revise-o antes de aceitar. A regra criada limita a entrada SSH à faixa Tailscale `100.64.0.0/10`.

## Depois do wizard

1. Se o daemon opcional foi configurado, abra `http://127.0.0.1:4891/` (ou `http://127.0.0.1:4891/?tv=1` para tela grande via HDMI/Cast Tab) e cole o token de `%LOCALAPPDATA%\antigravity-bridge\token.txt`. Logs de execucao ficam em `%LOCALAPPDATA%\antigravity-bridge\daemon.log`.
2. Confirme que o `agy` foi autenticado no terminal do desktop antes de despachar para o Antigravity.
3. Na VM, defina `BRIDGE_TARGET` e `BRIDGE_KEY` (padrao `~/.ssh/id_ed25519_arpejo`) conforme impresso ao final do wizard. Se o ambiente já fornece `BRIDGE_PROXY` ou um `ProxyCommand`, preserve-o.
4. Valide SSH com `ssh -i "$BRIDGE_KEY" "$BRIDGE_TARGET" hostname` antes de usar o fluxo normal.
5. Configure `permissions.allow` no settings do `agy` com os comandos estritamente necessários. Não libere shells genéricos sem entender o alcance.
6. Rode primeiro o teste de leitura e depois o despacho de escrita em uma branch descartável.

Se você adiou a etapa SSH no wizard, rode novamente `-SshOnly` e forneça a chave pública, ou execute `scripts/setup-ssh-tailscale.ps1` em PowerShell elevado. Não é necessário gerar a chave novamente.

O retorno `exitCode: 0` sozinho não prova que o agente executou todas as ferramentas esperadas; confira também `stderr`, `changedFiles`, diff e o critério de pronto da tarefa.
