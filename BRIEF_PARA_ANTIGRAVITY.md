# Brief: conectar o Muse (nuvem) ao Antigravity (PC Windows)

Texto para colar no Antigravity. Ele deve analisar as opções, recomendar uma (ou construir a ponte), e entregar os passos de instalação e teste.

---

## Objetivo

Quero que o meu agente pessoal, o Muse (Meta), que roda numa VM Linux na nuvem, consiga despachar tarefas de código para o Google Antigravity, que roda no meu PC Windows, e receber o resultado de volta no chat. O Antigravity usa as assinaturas de IA que eu já pago (Google AI Pro: Gemini, Claude, GPT) e eu quero escolher o modelo por tarefa.

## O cenário

- **Muse:** VM Linux na nuvem, com bash, python3, ssh e git. Não é o PC.
- **PC:** Windows 11, com Unity, GitHub Desktop e o Antigravity instalado. O Antigravity CLI (`agy`) existe e eu já faço login do Google nele pelo desktop.
- **Rede:** Tailscale instalado nos dois lados, mesma conta. O PC tem IP `100.x.x.x` na tailnet. Nada exposto na internet pública.
- **Projeto principal:** repositório principal do projeto no GitHub, fluxo branch + PR, nada de merge direto na main, eu valido no Unity/Quest antes do merge.

## O problema central

O `agy` guarda o login do Google na sessão interativa do desktop do Windows. Por SSH puro, ele sempre responde "Authentication required", porque a sessão SSH não enxerga o login do desktop. Isso é isolamento de sessão do Windows. Qualquer solução precisa cruzar essa barreira sem pedir minha senha e sem automação frágil de mouse/teclado, se possível.

## O que a solução precisa fazer

1. O Muse manda uma tarefa (texto + repositório + branch + restrições) para o PC e o Antigravity executa.
2. O resultado volta para o Muse: o que foi feito, arquivos alterados, e o que falhou, com exit code.
3. Escolha de modelo por tarefa (Gemini, Claude Sonnet/Opus, GPT).
4. Funcionar com o PC ligado e logado; nada de expor porta na internet; acesso só pela rede Tailscale.
5. Projetos autorizados explicitamente; nada fora deles.

## Regras de segurança (não negociáveis)

- Só acesso pela rede privada (Tailscale). Nada de porta aberta para a internet.
- Login só por chave SSH, sem senha.
- O login do Google é meu, feito por mim no desktop. A solução apenas usa a sessão, não guarda nem pede credencial.
- Nada destrutivo sem minha aprovação explícita: não apagar arquivos, não formatar, não mexer em registro, firewall ou SSH, não instalar nada sem eu pedir.
- Nada de enviar arquivos do meu PC para terceiros.
- No projeto principal: trabalho sempre em branch, PR para revisão, e eu valido no Unity/Quest antes do merge. Nenhum agente dá merge.

## Opções que já avaliamos (para você analisar)

1. **agent-pc-bridge** (zmzg1314-star, MIT, 6 commits): SSH + tarefa agendada do Windows sem `-Principal` para rodar o `agy` dentro da sessão do desktop. Simples e direto, mas repositório muito novo e pouco auditado; uma checagem de segurança marcou o código como não confiável, por isso foi descartado por enquanto.
2. **codex-mcp-bridge** (buidangminh23, MIT, 266 commits, 38 estrelas, 109 releases): ponte MCP ligando Claude, Codex e Antigravity, com workers em segundo plano, checagem de identidade e permissão, autorização de projeto (`bridge-projects allow-project`), e modo multi-computador via SSH (`worker-relay` + `fleet.json`, com suporte a alvo Windows). Suporta Windows, macOS e Linux. É o mais maduro, mas foi feito para os clientes Claude/Codex/Antigravity, não para o Muse. O Muse usaria a CLI `worker-relay` (status/list/send/read) por SSH.
3. **antigravity-bridge** (Ricky-v2v): transforma o app desktop do Antigravity numa API REST via Chrome DevTools Protocol e injeta prompts no editor; tem script de invocação remota por SSH (`agy_invoke.sh`). Mas a parte remota é documentada para Mac, e injetar prompt no editor é mais frágil; sem testes automatizados.

## O que eu quero de você

Analise as três opções acima (leia os READMEs e, se preciso, o código), e me diga: qual você recomenda para o meu cenário, e por quê? Se nenhuma servir como está, proponha e construa a ponte (ou a adaptação) que sirva: com os passos de instalação no PC e na VM, os comandos de teste (primeiro um "hello world", depois um despacho real com escolha de modelo) e o que eu preciso fazer do meu lado. Se preferir uma arquitetura diferente (por exemplo, MCP em vez de SSH, ou um servidor local no PC), explique a troca e os prós e contras antes de implementar.
