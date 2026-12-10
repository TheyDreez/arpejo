# Ativação: micro-daemon local + SSH/Tailscale

> **Importante:** o modo principal (Muse executando diretamente no Windows via SSH/Tailscale) não depende do Antigravity nem do daemon Node. O daemon e a CLI `agy` são necessários apenas para o despacho opcional de tarefas ao Antigravity. Para uma configuração guiada, consulte `scripts/SETUP-WIZARD.md`; para preparar a chave no lado Linux, use `scripts/prepare-muse-vm.sh`.

Este documento é o guia manual de instalação do zero do daemon Node (`bridge-daemon.js`, v0.2.3-node em `127.0.0.1:4891`).

## Arquivos

| Arquivo | Onde roda | Para que |
| --- | --- | --- |
| `bridge-daemon.js` | PC Windows, na sessão do desktop | Daemon Node em uso: recebe despachos em `127.0.0.1:4891` e executa o `agy` |
| `experimental/python-daemon/bridge-daemon.py` | PC Windows, na sessão do desktop | Daemon Python, implementação experimental (sem paridade com o Node) |
| `allowed-projects.example.json` | PC Windows, junto do daemon | Exemplo de configuração: copiar para `allowed-projects.json` e preencher |
| `monitor.html` | PC Windows, junto do daemon | Monitor de atividade do daemon Node |
| `start-daemon.bat` / `start-daemon.vbs` | PC Windows | Inicia o daemon Node sem janela de console |
| `install-startup.bat` / `install-startup.ps1` | PC Windows | Cria um único atalho do daemon Node na pasta Startup |
| `experimental/python-daemon/start-daemon-python.bat` / `experimental/python-daemon/install-startup-python.bat` | PC Windows | Launcher da implementação Python |
| `muse-dispatch.sh` | VM do Muse (Linux) | Envia uma tarefa ao daemon por SSH |

## Passo 1 - No PC: backend A (CLI `agy`)

1. No PowerShell (desktop, não precisa de admin): `irm https://antigravity.google/cli/install.ps1 | iex`
2. Feche e reabra o terminal. Confira: `agy --version` e `where.exe agy` (o binário fica em `C:\Users\<usuário>\AppData\Local\agy\bin`).
3. Rode `agy` uma vez no terminal do desktop e complete o login do Google.
4. Se o passo 1 falhar ou o `agy` não aparecer no PATH, o plano B é o SDK oficial em Python (`pip install google-antigravity`); avisar o Muse, porque não está confirmado se o SDK usa o login do desktop sem API key ou projeto GCP.

## Passo 2 - No PC: Node.js e os arquivos do daemon

1. Confira o Node.js: `node --version` (precisa de 22+). Se não tiver, instalar pelo nodejs.org (LTS).
2. Para manter o mesmo caminho do wizard, copiar esta pasta `daemon/` para `%LOCALAPPDATA%\Arpejo\daemon\` (normalmente `C:\Users\<usuario>\AppData\Local\Arpejo\daemon`).
3. Copiar `allowed-projects.example.json` para `allowed-projects.json` e editar:
   - `path`: o caminho REAL do repositório no PC (o valor atual é um placeholder).
   - `allowedModels`: completar com os IDs exatos da lista de modelos do `agy` no PC (o exemplo já traz os 10 modelos liberados).
   - Nunca mudar `listen` para outro endereço além de `127.0.0.1` e nunca colocar `main` ou `master` nos projetos.
4. Implementação experimental em Python: precisa de Python 3.10+. O daemon é `experimental/python-daemon/bridge-daemon.py`, o launcher é `experimental/python-daemon/start-daemon-python.bat` e a configuração é a mesma `allowed-projects.json`. Sem lock por projeto e sem suporte a `agyMode`, `agyPromptFlag` e `agySettings`; o Node é a implementação oficial.

> O daemon e a configuração ficam em `%LOCALAPPDATA%\Arpejo\daemon`. O token e os logs ficam em `%LOCALAPPDATA%\antigravity-bridge`; são dados de execução, não uma segunda instalação. O wizard usa esses mesmos caminhos por padrão.

## Passo 3 - No PC: primeira execução e teste local

1. Num terminal do desktop, dentro da pasta: `node bridge-daemon.js` (com janela, para ver os logs na primeira vez). Para a versão Python: `python ..\experimental\python-daemon\bridge-daemon.py`.
2. Ele cria `%LOCALAPPDATA%\antigravity-bridge\token.txt` e imprime a porta e os projetos. **Não compartilhar o conteúdo do token.**
3. Teste local (outro PowerShell, no desktop):
   - Ler o token: `$t = (Get-Content "$env:LOCALAPPDATA\antigravity-bridge\token.txt" -Raw).Trim()`
   - Health: `Invoke-RestMethod http://127.0.0.1:4891/health -Headers @{ Authorization = "Bearer $t" }`
   - Se responder `ok: true`, o daemon está no ar.
   - O monitor do daemon abre em `http://127.0.0.1:4891/` e pede o token de `%LOCALAPPDATA%\antigravity-bridge\token.txt` para exibir a atividade. Logs de erro ficam em `%LOCALAPPDATA%\antigravity-bridge\daemon.log`.
4. Instalar para iniciar ao logar: rodar `install-startup.ps1` (sem admin). Ele cria o atalho único `ArpejoBridgeDaemon.lnk` (compatível com caminhos Unicode) e remove as entradas `.bat` legadas do instalador anterior. Para a versão Python, `..\experimental\python-daemon\install-startup-python.bat`. Depois, para iniciar agora sem reiniciar, rodar `start-daemon.vbs` (ou `..\experimental\python-daemon\start-daemon-python.bat`).

## Passo 4 - Rede: Tailscale + SSH (transporte)

1. Instalar o Tailscale no PC (mesma conta da VM) e anotar o IP `100.x.x.x` do PC.
2. Habilitar o OpenSSH Server no PC e instalar a chave pública do Muse, **só por chave e só na rede Tailscale**: o firewall da porta 22 deve liberar só a faixa `100.64.0.0/10` e a regra built-in que libera para qualquer endereço deve ficar desligada; login por senha desligado. Instalar a chave para o **mesmo usuário do Windows que roda o daemon** (senão o comando remoto não lê o token).
3. Informar ao Muse: o IP Tailscale do PC e o nome de usuário do Windows.

## Passo 5 - Na VM: provar o caminho (Muse)

1. Entrar no Tailscale da VM (`tailscale up`, aprovar o link) e confirmar com `status`.
2. Definir `BRIDGE_TARGET`, `BRIDGE_KEY` e `BRIDGE_PROXY` (o ProxyCommand do Tailscale, confirmado no teste de conectividade) e testar o SSH: `ssh -i "$BRIDGE_KEY" "$BRIDGE_TARGET" hostname`.
3. Teste de fumaça do daemon via SSH (sem despachar tarefa): rodar o health pelo comando remoto e conferir `ok: true`.

## Teste 1 - Hello World (leitura, sem alterar nada)

```
./muse-dispatch.sh meu-projeto feat/minha-branch "List the files in the repo root and the current git branch. Reply with only the list and the branch name, no code changes."
```

Esperado: JSON com `ok: true`, `exitCode: 0`, `changedFiles: []` e o resumo com a lista de arquivos e a branch. Se a árvore git estiver suja, o daemon devolve erro 409 com os arquivos sujos (é proteção, não falha: commitar ou descartar antes).

## Teste 2 - Despacho real com escolha de modelo

Numa branch de teste (nunca na main), tarefa pequena com modelo explícito:

```
./muse-dispatch.sh meu-projeto test/daemon-probe claude-sonnet-5-5-medium "Create a file PROBE.md in the repo root with one line: 'daemon probe OK'. Do nothing else."
```

Esperado: `ok: true`, `changedFiles: ["PROBE.md"]` (`diffStat` fica vazio para arquivos novos sem rastreio, porque `git diff --stat` cobre apenas arquivos já versionados). Revise o diff localmente e decida se mantém ou descarta a branch de teste.

## Desligar

- Parar o daemon: `POST /shutdown` com o token, ou `taskkill` no PID de `%LOCALAPPDATA%\antigravity-bridge\daemon.pid`.
- Desinstalar o início automático: apagar `ArpejoBridgeDaemon.lnk` (Node) ou `antigravity-bridge-python.bat` (Python) da pasta Startup (`shell:startup`).
- Revogar o acesso SSH: remover a chave pública do Muse do PC.
