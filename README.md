# Arpejo

![Arpejo, o maestro regendo a orquestra de agentes, em pixel art](assets/arpejo-pixel-orquestra.gif)

**O Muse como agente local de código no seu PC Windows.** Acesso direto via SSH e Tailscale para ler e editar código, rodar testes, builds e git, como o Antigravity roda. E quando você pede um modelo específico do Google AI Pro, o Muse despacha a tarefa para o Antigravity pelo micro daemon local.

## O que é

O Arpejo faz o Muse rodar como um agente local de código, do jeito que o Antigravity já roda: em vez de só conversar na nuvem, o Muse entra no seu PC Windows por SSH com Tailscale e executa o trabalho lá dentro, em branch e PR, com você validando antes do merge. O Antigravity entra como segundo instrumento: o daemon mora na sessão interativa do desktop e recebe despachos do Muse, cada um com uma tarefa pequena, critério de pronto claro, projeto e branch autorizados, e o modelo que você escolheu, usando as assinaturas de IA que você já paga (Gemini, Claude, GPT).

Postura atual: por padrão o próprio Muse executa as tarefas direto via SSH no PC (ler arquivos, editar código, rodar testes, git, builds), usando a cota principal do Muse. O despacho para o Antigravity é opcional, só quando você pede explicitamente um modelo específico do Google AI Pro.

## Status

Ponte funcionando, com uma ressalva honesta: **o despacho headless está bloqueado no modo `accept-edits`**. O `agy` em modo headless nega a permissão `command` quando o daemon usa `--mode accept-edits`, e as allow rules não resolvem, porque `accept-edits` aprova edições de arquivo mas não comandos de terminal. Caminho a testar: o modo `auto` (`--mode auto`), que aprova edições e executa comandos seguros dentro do sandbox do terminal (requer Windows 11 24H2 ou posterior com a atualização de agosto de 2026, CLI v1.4.4+ no Windows e conta pessoal; desde a v1.5.7 o `auto` é o modo padrão onde disponível, inclusive em execuções headless). O daemon aceita `agyMode` na configuração; mudar para `auto` e despachar uma tarefa de teste. Até o teste confirmar, o caminho do Antigravity é o Desktop interativo, onde você aprova as permissões na tela. O acesso direto do Muse ao PC via SSH funciona e é assim que o trabalho é feito.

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

1. **Tailscale nos dois lados**, na mesma conta: no PC Windows e na VM do Muse.
2. **Antigravity instalado no PC** e `agy` funcionando num terminal do desktop, com o login do Google (Google AI Pro) feito uma vez por você, no desktop.
3. **Acesso SSH ao PC** com chave (nunca senha), liberado só na rede Tailscale.
4. **Node.js 22+ no PC** para o daemon em uso (`daemon/bridge-daemon.js`). Python 3.10+ só se você for usar a implementação experimental em `daemon/bridge-daemon.py`.

## Instalação

Instale a CLI `agy` no PC e faça o login do Google no desktop. Depois escolha o daemon:

- **Daemon em uso (Node):** copie a pasta `daemon/` para um lugar fixo no PC, copie `daemon/allowed-projects.example.json` para `allowed-projects.json` e preencha o caminho real do repo e os modelos, rode `start-daemon.bat` (ou `install-startup.bat` para iniciar ao logar).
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
- **Despacho headless bloqueado no modo `accept-edits`:** o `agy` nega a permissão `command` em modo headless quando o daemon usa `--mode accept-edits`. Caminho a testar: modo `auto` (`agyMode: "auto"` na configuração do daemon), que executa comandos seguros no sandbox. Use o Desktop interativo até o teste confirmar.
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
- `daemon/start-daemon.bat` e `daemon/install-startup.bat`: launcher do daemon Node (sem janela, e início ao logar).
- `daemon/start-daemon-python.bat` e `daemon/install-startup-python.bat`: launcher da implementação Python.
- `scripts/setup-ssh-tailscale.ps1`: instala e endurece o OpenSSH Server no PC para acesso só via Tailscale + chave.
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
