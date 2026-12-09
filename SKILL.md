# Antigravity Orchestrator (Muse despacha para o Antigravity no PC)

Skill criada a pedido do usuário em 2026-12-06: ele quer o Muse orquestrando projetos no Google Antigravity por acesso remoto, no modelo do vídeo do kaTcHuca. Objetivo: o Muse, rodando nesta VM na nuvem, despacha tarefas de código para o Antigravity no PC Windows do usuário e recebe o resultado de volta no chat, usando as assinaturas de IA que ele já paga (Gemini, Claude, GPT), com escolha de modelo por tarefa.

## Estado atual (2026-12-09): ponte funcionando; postura mudou

**Mudança de postura em 2026-12-06 (skill `muse_local_coding_agent`):** por padrão o próprio Muse executa as tarefas direto via SSH no PC Windows local (ler arquivos, editar código, rodar testes, git, builds), aproveitando a cota principal do Muse. A delegação ao Antigravity via `muse-dispatch.sh` é OPCIONAL, só quando o usuário pedir explicitamente um modelo específico do Google AI Pro. Ver `~/workspace/custom-skills/muse-local-coding-agent/SKILL.md` (projetos autorizados, regras do PowerShell 5.1, regras duras de segurança).

- O Antigravity analisou o brief, as três opções e a documentação oficial, e recomendou a **Opção 4: micro-daemon local na sessão do desktop + SSH/Tailscale** (em vez de qualquer pacote de terceiros). O Muse revisou e **aprovou** a Opção 4, com backend A primeiro (ver abaixo).
- Vereditos confirmados pelo Muse: agent-pc-bridge descartado (pouco auditado, sem testes, Task Scheduler como gambiarra); antigravity-bridge descartado (injeção via CDP quebra a cada atualização de UI, sem testes, foco em Mac, desnecessário com CLI/SDK oficiais); codex-mcp-bridge é a melhor opção pronta, mas o Muse nem é cliente MCP dele e o problema do isolamento de sessão continua exigindo um daemon na sessão interativa, que é exatamente o que a Opção 4 constrói direto.
- **Arquitetura da Opção 4:** daemon minimalista (~150 linhas, Node.js ou Python, zero dependências externas) rodando dentro da sessão interativa do Windows, iniciado ao logar (sem admin, sem guardar senha do Google). Por nascer na sessão, qualquer chamada ao `agy` ou ao SDK oficial herda o login do desktop. Escuta só em `127.0.0.1:4891`, protegido por token aleatório de 256 bits em arquivo com permissão só do usuário. O Muse conecta por SSH com chave e chama o daemon (curl no PC via SSH, ou túnel SSH) com JSON `{ project, branch, model, prompt }`. O daemon valida: projeto na allowlist explícita, branch nunca `main`/`master` (trava hard-coded), modelo na lista permitida; executa no diretório autorizado e devolve JSON `{ ok, exitCode, branch, changedFiles, diffStat, summary, stderr }`.
- **Backends (ponto verificado no PC pelo Antigravity):** o `agy` **não estava no PATH** do Windows quando verificado (Antigravity Desktop rodava, mas `where.exe agy` não achou nada). Backend A: instalar a CLI oficial (`irm https://antigravity.google/cli/install.ps1 | iex` no PowerShell, binário em `C:\Users\<usuário>\AppData\Local\agy\bin`, verificar com `agy --version`) e rodar `agy` uma vez no desktop para o login. Backend B: SDK oficial em Python (`pip install google-antigravity`, `Agent` + `LocalAgentConfig`, verificado no PyPI e no GitHub google-antigravity/antigravity-sdk-python). Ressalva do Muse: não confirmado na documentação se o SDK usa o login do desktop ou se exige API key/projeto GCP (os modos documentados são Vertex com API key ou projeto+ADC); testar na ativação. **Ordem: tentar o backend A primeiro; B como fallback.**
- Ressalvas do Muse registradas: o token protege contra outros processos locais, mas não contra o usuário SSH (a chave SSH é a verdadeira fronteira de confiança); o daemon precisa de um mecanismo de início ao logar (pasta Startup ou tarefa agendada de logon, sem admin).
- **Daemon construído em 2026-12-06, após aprovação do usuário, e instalado no PC no mesmo dia:** `daemon/bridge-daemon.py` (Python v0.1.0, só biblioteca padrão, com as travas de allowlist, main/master e árvore limpa) é a implementação experimental do Muse (sem lock por projeto e sem suporte a `agyMode`, `agyPromptFlag` e `agySettings`); o daemon em uso no PC é o Node v0.2.2 (`daemon/bridge-daemon.js`). Arquivos: `daemon/allowed-projects.example.json` (template), `daemon/muse-dispatch.sh` (wrapper do lado da VM, o token nunca sai do PC), `daemon/start-daemon.bat`, `daemon/install-startup.bat` e `daemon/SETUP.md` (passos de instalação e Testes 1 e 2). Verificado estaticamente (py_compile, JSON válido, bash -n). Testes 1 e 2 feitos em 2026-12-06 (ver abaixo).
- **PC Windows local:** hostname `<PC_HOSTNAME>`, IP Tailscale `<TAILSCALE_IP>`, usuário Windows `<WINDOWS_USER>`, alvo SSH `<WINDOWS_USER>@<TAILSCALE_IP>`. Tailscale conectado nos dois lados e SSH funcionando por chave, via proxy do runtime.
- **Daemon no ar no PC:** v0.2.2-node em `127.0.0.1:4891`, construído pelo Antigravity (não a versão Python do Muse), com lock por projeto, monitor em `daemon/monitor.html` e Startup corrigido; compatível com `muse-dispatch.sh`. CLI `agy` 1.5.25 instalada e autenticada com o login Google do desktop. Projeto autorizado: meu-projeto. Modelos liberados: gemini-4-neon-low/medium/high/xhigh, claude-sonnet-5-5-low/medium/high, claude-opus-5-5-low/medium/high.
- **Testes 1 e 2 em 2026-12-06 (ponte funcionando):** o transporte está provado. O Teste 1 voltou `ok: true`, exit 0, sem alterações, mas com resumo vazio: o `agy` em modo headless negou a permissão `command`. A tentativa de liberar comandos via allow-rules em `settings.json` falhou. O Teste 2 com `gemini-4-neon-medium` **passou**: `ok: true`, exit 0, arquivo de prova criado no repo. Detalhe: o `diffStat` do daemon não mostra arquivos novos sem rastreio (só `changedFiles`).
- **Veredito sobre o headless (atualizado 2026-12-09): despacho headless FUNCIONA para tarefas que usam só comandos liberados.** O `agy` em modo headless nega a permissão `command` para comandos fora da allow-list, porque `accept-edits` aprova edições de arquivo mas não comandos de terminal sem regra de permissão. Mas os comandos listados em `permissions.allow` no `settings.json` do `agy` (por exemplo `command(git)`, `command(powershell)`, `command(cmd)`) são liberados mesmo em headless. Teste em 2026-12-09: despacho para `git status --short` voltou `ok: true`, exit 0, arquivo criado. Para ampliar o que o headless faz, adicione o comando exato à allow-list. O modo `auto`, que liberaria comandos seguros no sandbox de forma mais ampla, foi testado e **não está disponível para esta conta** ("--mode auto is not available for this account"), mesmo com Windows 11 26H2 e CLI v1.5.25. O caminho do Antigravity para tarefas que precisam de comandos fora da allow-list é o Desktop interativo, onde o usuário aprova as permissões na tela. Nunca usar `--dangerously-skip-permissions`.

## O problema central (vale para qualquer ponte)

O `agy` guarda o login do Google na **sessão interativa do desktop** do Windows. Uma sessão SSH é outra sessão do Windows e não enxerga esse login: por SSH puro, o `agy` sempre responde "Authentication required". Isso é isolamento de sessão do Windows, não instalação quebrada. Qualquer ponte precisa cruzar essa barreira sem pedir a senha do usuário e sem automação frágil de mouse/teclado, se possível.

## Pré-requisitos (lado do usuário, independem da ponte escolhida)

1. **Tailscale nos dois lados**, na mesma conta: no PC Windows e nesta VM. O IP do PC no Tailscale é `100.x.x.x`. Nesta VM o join é `/opt/hatch/bin/tailscale up`, que imprime um link de aprovação (só o usuário aprova) e depois se confirma com `status`. O SSH até o PC passa pela proxy do runtime (a primeira requisição para cada endereço precisa de aprovação).
2. **Antigravity instalado no PC** e `agy` funcionando num terminal do desktop, com o login do Google (Google AI Pro) feito uma vez pelo usuário, no desktop. Sem isso nenhuma ponte tem como chamar modelo nenhum.
3. **Acesso SSH ao PC** com chave (nunca senha), liberado só na rede Tailscale. A chave pública desta VM é `~/.ssh/id_ed25519.pub` (par padrão da VM). **Nunca** compartilhar a chave privada.
4. o usuário informa ao Muse: o IP Tailscale do PC e o nome de usuário do Windows.

## Como o Muse despacha (depois da ativação)

O mecanismo exato depende da ponte escolhida. O que não muda:

- **Uma tarefa por despacho**, pequena e com critério de pronto claro (ex.: "gere o script X", "revise o plano Y e liste os 3 maiores riscos").
- Sempre informar: **o que fazer, em qual workspace/repositório e branch, as restrições e o que devolver** (só o diff, só a lista, ou os arquivos alterados com o resumo).
- O resultado volta com: o que foi feito, arquivos alterados, e o que falhou, com exit code. Se um despacho falhar ou o resultado vier incerto, conferir o que ele já fez antes de mandar de novo.
- Escolha de modelo por tarefa (Gemini, Claude Sonnet/Opus, GPT), conforme a ponte oferecer.
- Tarefas longas: dividir em despachos menores. Se um despacho estourar o timeout, dividir a tarefa, nunca rodar o mesmo despacho duas vezes sem conferir o que o primeiro já fez.

## Regras duras de segurança

- **A ponte é acesso de administrador ao PC Windows local.** O Muse só despacha o que o usuário aprovou, e só com a tarefa exata que ele pediu.
- **Nada destrutivo sem aprovação explícita do usuário:** apagar arquivos ou pastas, formatar, mexer no registro, instalar/desinstalar programas, mudar firewall ou SSH, encerrar processos do sistema.
- **Nunca colocar senhas, tokens ou segredos** num comando despachado, nem pedir que o `agy` os leia de arquivos. O login do Google é do usuário, feito por ele no desktop; a ponte apenas usa a sessão e não guarda credencial nenhuma.
- **Nada de exfiltração:** não enviar arquivos do PC para terceiros e não subir nada para serviços externos sem o usuário pedir.
- **O Muse nunca dá merge** nem deixa o Antigravity dar merge: o fluxo é branch + PR + validação do usuário.
- Se um despacho retornar "Authentication required", o `agy` não está logado no desktop: o usuário roda `agy` uma vez num terminal do desktop e completa o login. Não tentar contornar o login por outro caminho.

## Fluxo de Branches e Revisão

- O Antigravity trabalha **em branch** (`feat/...` ou `fix/...`), nunca na `main`. O Muse revisa o diff que voltar antes de qualquer PR, e o usuário valida localmente antes do merge.
- Regras do projeto autorizado valem para o Antigravity também (versão das ferramentas, convenções de código, LGPD, orçamento de performance); ver a skill do projeto.

## Problemas conhecidos

- **"Authentication required" do `agy`:** login só existe na sessão do desktop. Resolver no desktop, nunca por SSH.
- **Nome de usuário com acento ou caractere não-ASCII:** caminhos do Windows podem ser destruídos por re-encoding; preferir transporte em base64.
- **Ruído CLIXML** na saída do PowerShell: filtrar na leitura, não tratar como erro do `agy`.

## Ativação (quando o usuário disser que pode)

O daemon em uso no PC é o Node v0.2.2 (`daemon/`). Para uma instalação do zero, copiar `daemon/` para o PC, preencher `allowed-projects.json` a partir de `daemon/allowed-projects.example.json` e rodar `start-daemon.bat`. A implementação experimental em Python mora na mesma pasta (`daemon/bridge-daemon.py`, launcher `start-daemon-python.bat`, sem paridade com o Node); o guia completo dos dois está em `daemon/SETUP.md`. O token do daemon nunca sai do PC; o wrapper `muse-dispatch.sh` lê o token no próprio PC via SSH.
