# Arpejo (Muse Windows Execution Bridge)

Conecta o Muse (rodando na VM Linux) ao PC Windows do usuario por SSH sobre Tailscale para ler e editar codigo, rodar testes, builds e Git diretamente no workspace local. O despacho ao Google Antigravity (`agy`) via daemon local e opcional e usado apenas quando o usuario pede explicitamente um modelo especifico.

## Postura operacional

- **Caminho principal (padrao):** executar tarefas direto no PC Windows via SSH usando a chave configurada em `BRIDGE_KEY` (padrao `~/.ssh/id_ed25519_arpejo`) e alvo `BRIDGE_TARGET`.
- **Rota opcional (Antigravity):** usar `daemon/muse-dispatch.sh` apenas quando o usuario solicitar um modelo especifico da allowlist em `allowed-projects.json`. O daemon (`bridge-daemon.js`) roda na sessao interativa do desktop em `127.0.0.1:4891` para herdar o login Google do `agy` sem armazenar credenciais.
- **Headless e permissoes:** o modo `accept-edits` aprova edicoes de arquivo, mas comandos de terminal exigem entrada explicita em `permissions.allow` no `settings.json` do `agy` (ex.: `command(git)`). Nunca liberar interpretadores genericos sem aprovacao explicita e nunca usar `--dangerously-skip-permissions`.

## Regras de despacho

- Uma tarefa pequena por despacho, com projeto, branch, restricoes e criterio de pronto claros.
- Se um despacho falhar ou atingir timeout, inspecionar `git status` e `git diff` antes de reenviar.
- Nunca despachar para `main`, `master` ou `HEAD`. O daemon bloqueia na entrada, e o fluxo e sempre branch + PR + validacao local do usuario.

## Regras de seguranca

- A ponte representa acesso real ao PC Windows: execute apenas o que o usuario pediu.
- Nada destrutivo sem aprovacao explicita (apagar arquivos/pastas fora do escopo, alterar registro, firewall, SSH, instalar/desinstalar programas ou encerrar processos do sistema).
- Nunca enviar senhas, tokens ou segredos em prompts nem pedir que o `agy` leia arquivos de credenciais. O token do daemon permanece em `%LOCALAPPDATA%\antigravity-bridge\token.txt` e nunca sai do PC.
- Nada de exfiltracao: nao enviar arquivos do PC para terceiros sem solicitacao explicita.
- Nenhum agente realiza merge na branch principal.

## Problemas conhecidos

- **"Authentication required" do `agy`:** a sessao SSH nao enxerga o login do desktop. O usuario deve abrir um terminal no desktop, rodar `agy` e concluir o login Google.
- **Caminhos Windows com acentos:** `muse-dispatch.sh` envia JSON em ASCII escapado (`ensure_ascii=True`) e forca UTF-8 no PowerShell remoto.
- **Ruido CLIXML do PowerShell:** filtrar na leitura; nao tratar automaticamente como falha do `agy`.
