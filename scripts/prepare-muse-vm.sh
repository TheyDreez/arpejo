#!/usr/bin/env bash
# Prepara a chave SSH na VM Linux do Muse. Nao copia a chave privada.
# Uso normal: bash prepare-muse-vm.sh
# VM com proxy SSH externo/runtime: BRIDGE_KEY="$HOME/.ssh/id_ed25519" bash prepare-muse-vm.sh --no-tailscale
set -euo pipefail

MODE="${1:-}"
case "$MODE" in
  ""|"--no-tailscale") ;;
  *) echo "Uso: $0 [--no-tailscale]" >&2; exit 64 ;;
esac

REQUIRE_TAILSCALE=1
if [[ "$MODE" == "--no-tailscale" ]]; then REQUIRE_TAILSCALE=0; fi

KEY_PATH="${BRIDGE_KEY:-$HOME/.ssh/id_ed25519_arpejo}"
if [[ "$KEY_PATH" == "~" ]]; then KEY_PATH="$HOME"; fi
if [[ "$KEY_PATH" == "~/"* ]]; then KEY_PATH="$HOME/${KEY_PATH#~/}"; fi
SSH_DIR="$(dirname "$KEY_PATH")"

printf '\n=== ARPEJO - preparacao da VM do Muse ===\n'

for tool in ssh ssh-keygen; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERRO: comando obrigatorio ausente: $tool" >&2
    exit 1
  fi
done

TAILSCALE_IP=""
if [[ "$REQUIRE_TAILSCALE" -eq 1 ]]; then
  export PATH="$PATH:/opt/hatch/bin"
  if ! command -v tailscale >/dev/null 2>&1; then
    echo 'Tailscale nao encontrado nesta VM.'
    echo 'Instale-o seguindo https://tailscale.com/download/linux e entre na mesma tailnet do PC Windows.'
    echo 'Se esta VM usa um proxy SSH do runtime, execute com --no-tailscale e preserve BRIDGE_PROXY.'
    exit 2
  fi
  TAILSCALE_IP="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  if [[ ! "$TAILSCALE_IP" =~ ^100\. ]]; then
    echo 'Tailscale instalado, mas esta VM nao parece conectada.'
    echo 'Execute tailscale up, conclua a autenticacao e rode este script novamente.'
    echo 'Se esta VM usa um proxy SSH do runtime, execute com --no-tailscale e preserve BRIDGE_PROXY.'
    exit 3
  fi
  printf '[OK] Tailscale ativo nesta VM: %s\n' "$TAILSCALE_IP"
else
  echo '[OK] Modo proxy SSH: nao exigindo Tailscale nesta VM.'
  echo 'A conectividade depende do ProxyCommand/runtime ja configurado no ambiente.'
fi

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"
if [[ -e "$KEY_PATH" || -e "$KEY_PATH.pub" ]]; then
  if [[ ! -f "$KEY_PATH" || ! -f "$KEY_PATH.pub" ]]; then
    echo "ERRO: existe apenas parte do par de chaves em $KEY_PATH. Nao vou sobrescrever." >&2
    exit 4
  fi
  echo "[OK] Chave existente preservada: $KEY_PATH"
else
  if [[ ! -t 0 ]]; then
    echo "ERRO: a chave $KEY_PATH nao existe e ssh-keygen precisa de uma sessao interativa para configurar a passphrase." >&2
    echo 'Execute este helper em um terminal interativo ou defina BRIDGE_KEY para uma chave existente.' >&2
    exit 5
  fi
  echo "Será criada uma chave Ed25519 em: $KEY_PATH"
  echo 'A chave privada permanece nesta VM. A chave publica sera instalada no Windows.'
  echo 'Se definir passphrase, carregue a chave no ssh-agent usado pelo Muse; o wrapper usa BatchMode=yes.'
  ssh-keygen -t ed25519 -C "arpejo-muse@$(hostname)" -f "$KEY_PATH"
fi
chmod 600 "$KEY_PATH"
chmod 644 "$KEY_PATH.pub"

PUBLIC_KEY="$(cat "$KEY_PATH.pub")"
cat <<EOF

=== DADOS PARA O WIZARD WINDOWS ===
EOF
if [[ "$REQUIRE_TAILSCALE" -eq 1 ]]; then
  printf 'VM Tailscale IP: %s\n' "$TAILSCALE_IP"
else
  echo 'Transporte: proxy SSH externo/runtime (sem IP Tailscale nesta VM)'
fi
cat <<EOF
Chave publica (copie a linha inteira para o wizard Windows):
$PUBLIC_KEY

Depois que o wizard Windows concluir a configuracao, defina na VM:
  export BRIDGE_KEY="$KEY_PATH"
  export BRIDGE_TARGET="USUARIO_WINDOWS@HOST_OU_IP_DO_PC"
EOF
if [[ "$REQUIRE_TAILSCALE" -eq 0 ]]; then
  cat <<'EOF'
  # Preserve a variavel BRIDGE_PROXY ou o ProxyCommand ja fornecido pelo runtime.
EOF
else
  cat <<'EOF'
  # BRIDGE_PROXY e opcional; use-o somente quando a topologia de rede exigir.
EOF
fi
cat <<'EOF'

Teste SSH:
  ssh -i "$BRIDGE_KEY" "$BRIDGE_TARGET" hostname

Nunca copie a chave privada para o Windows; somente a linha .pub deve ser compartilhada.
EOF
