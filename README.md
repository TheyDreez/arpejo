# Arpejo

![Arpejo, o maestro regendo a orquestra de agentes, em pixel art](assets/arpejo-pixel-orquestra.gif)

**O Muse como agente remoto que executa código diretamente no seu PC Windows.** Acesso direto via SSH e Tailscale para ler e editar código, rodar testes, builds e git, como o Antigravity roda. E quando você pede um modelo específico do Google AI Pro, o Muse despacha a tarefa para o Antigravity pelo micro daemon local.

## O que é

O Arpejo faz o Muse trabalhar no seu PC Windows como ambiente de execução local: o modelo continua rodando na VM/nuvem, enquanto o Muse acessa arquivos, terminais, Git, builds e testes no Windows por SSH/Tailscale, em branch e PR, com você validando antes do merge. O Antigravity entra como segundo instrumento: o daemon mora na sessão interativa do desktop e recebe despachos do Muse, cada um com uma tarefa pequena, critério de pronto claro, projeto e branch autorizados, e o modelo que você escolheu, usando as assinaturas de IA que você já paga (Gemini, Claude, GPT).

Postura atual: por padrão o próprio Muse executa as tarefas direto via SSH no PC (ler arquivos, editar código, rodar testes, git, builds), usando a cota principal do Muse. O despacho para o Antigravity é opcional, só quando você pede explicitamente um modelo específico do Google AI Pro.

## Status

Ponte funcionando. **O despacho headless funciona para tarefas que usam só comandos liberados.** O `agy` em modo headless nega a permissão `command` para comandos fora da allow-list, porque `accept-edits` aprova edições mas não comandos sem regra de permissão. Os comandos autorizados em `permissions.allow` no `settings.json` podem ser executados em headless; um despacho de teste com `git status` voltou `ok: true`. Para ampliar o que o headless faz, autorize somente os comandos estritamente necessários. Evite liberar shells genéricos como PowerShell ou CMD sem compreender que isso amplia bastante o alcance do agente. O modo `auto` foi testado e não está disponível para esta conta. Para tarefas que precisam de comandos fora da allow-list, o caminho do Antigravity é o Desktop interativo, onde você aprova as permissões na tela. O acesso direto do Muse ao PC via SSH funciona e é assim que o trabalho é feito.

Nunca use `--dangerously-skip-permissions`.

## Arquitetura

Opção escolhida: micro daemon local na sessão do desktop + SSH/Tailscale.

- Daemon minimalista (Node.js, zero dependências externas) rodando dentro da sessão interativa do Windows, iniciado ao logar, sem admin e sem guardar senha do Google.
- Por nascer na sessão, qualquer chamada ao `agy` herda o login do desktop.
- Escuta só em `127.0.0.1:4891`, protegido por token aleatório de 256 bits em arquivo com permissão só do usuário.
- O Muse conecta por SSH com chave e chama o daemon com JSON `{ project, branch, model, prompt }`.
- O daemon valida: projeto na allowlist explícita, branch nunca `main` ou `master` (trava na entrada do despacho), modelo na lista permitida. Executa no diretório autorizado e devolve JSON `{ ok, exitCode, branch, changedFiles, diffStat, summary, stderr }`.

Daemon em uso: `daemon/bridge-daemon.js` (Node.js, v0.2.2-node), o que roda no PC. `daemon/bridge-daemon.py` (Python, v0.1.0) é a implementação experimental do Muse: sem lock por projeto e sem suporte a `agyMode`, `agyPromptFlag` e `agySettings`, até alcançar paridade com o Node. Os dois moram na mesma pasta `daemon/`, com um só arquivo de configuração.

Versões em uso: daemon v0.2.2-node, `agy` 1.5.25 autenticada com o login Google do desktop. Projeto autorizado: meu-projeto. Modelos liberados: gemini-4-neon (low, medium, high, xhigh), claude-sonnet-5-5 (low, medium, high), claude-opus-5-5 (low, medium, high).

## Pré-requisitos

### Execução direta do Muse no Windows (núcleo do Arpejo)

1. **Tailscale no PC Windows.** Na VM Linux, use a mesma tailnet para acesso direto; se o ambiente já fornece um proxy SSH/runtime, preserve esse transporte e sua configuração.
2. **OpenSSH Server no Windows**, com autenticação por chave e regra de firewall limitada à faixa Tailscale `100.64.0.0/10`.
3. **Chave SSH na VM**, instalada no usuário Windows que executa os comandos remotos. O helper `scripts/prepare-muse-vm.sh` prepara a chave pública; a chave privada permanece na VM.
4. Na VM: `ssh`, `scp`, `python3` e Tailscale somente quando a conexão for direta pela tailnet.

### Despacho opcional para o Antigravity

1. **Node.js 22+ no Windows** para o daemon Node (`daemon/bridge-daemon.js`).
2. **Antigravity CLI (`agy`) instalada e autenticada** na sessão interativa do desktop.
3. IDs de modelos e comandos necessários configurados na allow-list do `agy`.

O Muse pode trabalhar diretamente via SSH sem instalar Antigravity ou iniciar o daemon. O Antigravity é uma rota adicional, não um requisito do modo principal. A implementação alternativa em Python (`bridge-daemon.py`) requer Python 3.10+, mas permanece experimental e sem paridade com o Node.

## Instalação guiada (Windows)

O helper `scripts/prepare-muse-vm.sh` deve ser executado primeiro na VM Linux do Muse para preparar a chave SSH. Por padrão, verifica Tailscale; em VMs que usam um proxy SSH fornecido pelo runtime, aceite `--no-tailscale` e preserve a configuração de proxy existente. Depois, no Windows, escolha o caminho necessário:

**Somente execução direta do Muse (núcleo do Arpejo):**

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\scripts\setup-wizard.ps1 -SshOnly
```

Esse modo não exige Node.js, Git nem Antigravity. Ele configura o OpenSSH Server e a regra de firewall limitada ao Tailscale, depois de confirmação explícita e elevação UAC.

**Também deseja despacho opcional ao Antigravity:**

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\scripts\setup-wizard.ps1
```

O modo completo verifica Node.js, Git, Tailscale, OpenSSH e `agy`; prepara `allowed-projects.json` com leitura UTF-8, inicia o daemon pelo launcher oficial `start-daemon.bat`, testa `/health` e pode habilitar a inicialização no logon por `install-startup.bat` (atalho único `ArpejoBridgeDaemon.lnk`). Por padrão, a instalação fica em `%LOCALAPPDATA%\Arpejo\daemon`; o token permanece em `%LOCALAPPDATA%\antigravity-bridge`. Consulte [`scripts/SETUP-WIZARD.md`](scripts/SETUP-WIZARD.md) para detalhes e limites.

## Instalação manual do despacho Antigravity

Instale a CLI `agy` no PC e faça o login do Google no desktop. Depois escolha o daemon:

- **Daemon em uso (Node):** copie a pasta `daemon/` para `%LOCALAPPDATA%\Arpejo\daemon`, copie `daemon/allowed-projects.example.json` para `allowed-projects.json` e preencha o caminho real do repo e os modelos, rode `start-daemon.bat` (ou `install-startup.bat` para iniciar ao logar).
- **Implementação experimental (Python, sem paridade com o Node):** siga `daemon/SETUP.md`, com os passos completos e os Testes 1 e 2.

Em ambos os casos, ligue Tailscale + SSH e rode o Teste 1 (Hello World, só leitura) e o Teste 2 (despacho real com modelo numa branch de teste) do SETUP.md.

O token do daemon nunca sai do PC. O wrapper `daemon/muse-dispatch.sh` lê o token no próprio PC via SSH.

## Uso

```bash
./daemon/muse-dispatch.sh <projeto> <branch> <modelo> "<prompt>"
```

Exemplo:

```bash
./daemon/muse-dispatch.sh meu-projeto fix/minha-branch gemini-4-neon-high "Revise o plano e liste os 3 maiores riscos"
```

Regras de despacho:

- Uma tarefa por despacho, pequena e com critério de pronto claro.
- Sempre informar: o que fazer, em qual workspace e branch, as restrições e o que devolver.
- O resultado volta com o que foi feito, arquivos alterados e o que falhou, com exit code.
- Se um despacho falhar ou o resultado vier incerto, conferir o que ele já fez antes de mandar de novo.
- Tarefas longas: dividir em despachos menores. Nunca rodar o mesmo despacho duas vezes sem conferir o que o primeiro já fez.

## Segurança

### Restrições implementadas (o daemon impõe no código)

- O daemon só aceita projetos na allowlist explícita (`allowed-projects.json`); projeto fora da lista é rejeitado.
- O daemon rejeita despachos para as branches `main` e `master` na entrada; a trava vale para a branch recebida no despacho.
- O daemon só aceita modelos na lista permitida; modelo fora da lista é rejeitado.
- O daemon executa no diretório autorizado do projeto e escuta só em `127.0.0.1:4891`, protegido por token aleatório de 256 bits em arquivo com permissão só do usuário.

### Regras operacionais (o operador cumpre; o código não impõe tecnicamente)

- A trava de `main`/`master` vale só na entrada do despacho. Ela não impede tecnicamente que o agente, uma vez rodando, execute outro comando Git para trocar de branch ou fazer merge, porque o `agy` roda com as permissões da conta Windows do usuário. A proteção real é a verificação pós-tarefa de branch e diff, e o fluxo branch + PR + validação do usuário antes de qualquer merge.
- A allowlist valida o despacho, mas não confina o processo `agy` ao diretório autorizado; ele roda com as permissões da conta Windows. Para ferramenta pessoal, com o usuário como único operador, esse é o nível certo. Sandbox de verdade é trabalho futuro.
- A ponte é acesso de administrador ao PC. O Muse só despacha o que você aprovou, e só com a tarefa exata que você pediu.
- Nada destrutivo sem aprovação explícita: apagar arquivos ou pastas, formatar, mexer no registro, instalar ou desinstalar programas, mudar firewall ou SSH, encerrar processos do sistema.
- Nunca colocar senhas, tokens ou segredos num comando despachado, nem pedir que o `agy` os leia de arquivos.
- Nada de exfiltração: não enviar arquivos do PC para terceiros e não subir nada para serviços externos sem você pedir.
- O Muse nunca dá merge, nem deixa o Antigravity dar merge. O fluxo é branch + PR + validação, igual ao do Splice.
- Se um despacho retornar "Authentication required", o `agy` não está logado no desktop: rode o `agy` uma vez num terminal do desktop e complete o login.

## Problemas conhecidos

- **"Authentication required" do `agy`:** o login só existe na sessão do desktop. Resolver no desktop, nunca por SSH.
- **Despacho headless:** funciona para tarefas que usam comandos autorizados em `permissions.allow` no `agy-settings.json`. Comandos fora da lista são negados em headless; autorize apenas o necessário ou use o Desktop interativo para aprovações pontuais. Evite liberar interpretadores genéricos sem avaliar o alcance. O modo `auto` não está disponível para esta conta.
- **Nome de usuário com acento ou caractere não ASCII:** caminhos do Windows podem ser destruídos por re-encoding. Preferir transporte em base64.
- **Ruído CLIXML** na saída do PowerShell: filtrar na leitura, não tratar como erro do `agy`.

## Arquivos

- `SKILL.md`: a skill completa do orquestrador, com estado, arquitetura e regras.
- `BRIEF_PARA_ANTIGRAVITY.md`: o brief original enviado ao Antigravity.
- `daemon/SETUP.md`: guia de instalação, com Testes 1 e 2.
- `daemon/bridge-daemon.js`: daemon Node em uso no PC (v0.2.2-node), com lock por projeto e monitor em `daemon/monitor.html`.
- `daemon/bridge-daemon.py`: daemon Python (só biblioteca padrão) com as travas, implementação experimental (sem lock por projeto; o Node é o oficial).
- `daemon/monitor.html`: monitor de atividade do daemon Node.
- `daemon/allowed-projects.example.json`: exemplo de configuração do daemon (copiar para `allowed-projects.json` e preencher).
- `daemon/muse-dispatch.sh`: wrapper do lado da VM.
- `daemon/start-daemon.bat` e `daemon/start-daemon.vbs`: launcher do daemon Node sem janela.
- `daemon/install-startup.bat` e `daemon/install-startup.ps1`: criam o atalho único de inicialização do daemon no logon.
- `daemon/start-daemon-python.bat` e `daemon/install-startup-python.bat`: launcher da implementação Python.
- `scripts/setup-ssh-tailscale.ps1`: instala e endurece o OpenSSH Server no PC para acesso só via Tailscale + chave.
- `scripts/setup-wizard.ps1` e `scripts/SETUP-WIZARD.md`: assistente guiado para configurar SSH/Tailscale (modo básico) ou o daemon opcional do Antigravity no Windows.
- `scripts/prepare-muse-vm.sh`: prepara a chave SSH na VM Linux; verifica Tailscale por padrão e oferece `--no-tailscale` para VMs com proxy SSH externo/runtime.
- `skill.yaml`: metadados da skill.
- `LICENSE`: licença MIT.
- `assets/arpejo-pixel-orquestra.gif`: banner animado do projeto, em pixel art. O maestro no centro regendo, com os agentes de IA como músicos ao redor.
- `assets/arpejo-pixel-orquestra.mp4`: video animado do maestro regendo a orquestra de agentes, em pixel art.
- `assets/arpejo-banner.png`: arte do projeto, em pixel art.
- `assets/arpejo-animated.gif`: banner animado do projeto, em pixel art.
- `assets/arpejo-animated.mp4`: video animado do projeto.
- `assets/arpejo-agents-animated.gif`: banner animado do Arpejo com os agentes de IA, em pixel art.
- `assets/arpejo-agents-animated.mp4`: video animado do Arpejo com os agentes de IA.
- `assets/arpejo-muse-original.gif`: ilustração do Muse original regendo, para campanhas e apresentações.
- `assets/arpejo-muse-original.mp4`: video do Muse original regendo, para campanhas e apresentações.
- `assets/arpejo-muse-agents.gif`: ilustração do Muse original regendo com os agentes ao redor, para campanhas e apresentações.
- `assets/arpejo-muse-agents.mp4`: video do Muse original regendo com os agentes ao redor, para campanhas e apresentações.

## Autor

André Rogério da Silva Filho (TheyDreez), Sorocaba SP. Projeto pessoal, feito para orquestrar o próprio trabalho com o Muse e o Antigravity.
