#!/usr/bin/env bash
# muse-dispatch.sh - envia uma tarefa ao daemon local do Antigravity no Windows.
#
# Uso:
#   ./muse-dispatch.sh <projeto> <branch> "<prompt>"
#   ./muse-dispatch.sh <projeto> <branch> <modelo> "<prompt>"
#
# Env:
#   BRIDGE_TARGET   usuario@100.x.x.x (IP Tailscale do PC)
#   BRIDGE_KEY      ~/.ssh/id_ed25519_arpejo
#   BRIDGE_PROXY    ProxyCommand p/ o Tailscale (opcional, definido na ativacao)
#   BRIDGE_TIMEOUT  segundos p/ aguardar o resultado (padrao 900)
#
# O token nunca sai do PC: o wrapper manda so o JSON da tarefa por scp e o
# comando remoto le o token do arquivo local antes de chamar o daemon.
set -euo pipefail

if [ $# -eq 3 ]; then
  PROJECT="$1"; BRANCH="$2"; MODEL=""; PROMPT="$3"
elif [ $# -eq 4 ]; then
  PROJECT="$1"; BRANCH="$2"; MODEL="$3"; PROMPT="$4"
else
  echo "uso: $0 <projeto> <branch> [modelo] \"<prompt>\"" >&2; exit 2
fi
[ -n "${BRIDGE_TARGET:-}" ] || { echo "BRIDGE_TARGET nao definido" >&2; exit 2; }
[ -n "${BRIDGE_KEY:-}" ] && [ -f "$BRIDGE_KEY" ] || { echo "BRIDGE_KEY invalido" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 e necessario" >&2; exit 2; }
[[ "$PROJECT" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "projeto invalido" >&2; exit 2; }
[[ "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "branch invalida" >&2; exit 2; }

BRANCH_LC="$(printf '%s' "$BRANCH" | tr '[:upper:]' '[:lower:]')"
if [ "$BRANCH_LC" = "main" ] || [ "$BRANCH_LC" = "master" ] || [ "$BRANCH_LC" = "head" ]; then
  echo "branch bloqueada: $BRANCH" >&2; exit 2
fi

TIMEOUT="${BRIDGE_TIMEOUT:-900}"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "BRIDGE_TIMEOUT invalido" >&2; exit 2; }
ID="$(date +%s)-$$-${RANDOM}"

SSH_ARGS=(-i "$BRIDGE_KEY" -o IdentitiesOnly=yes -o BatchMode=yes
          -o StrictHostKeyChecking=accept-new -o ConnectTimeout=25
          -o ServerAliveInterval=10 -o ServerAliveCountMax=2)
[ -n "${BRIDGE_PROXY:-}" ] && SSH_ARGS+=(-o "ProxyCommand=${BRIDGE_PROXY}")
run_ssh() { ssh "${SSH_ARGS[@]}" -- "$BRIDGE_TARGET" "$1"; }

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
python3 - "$TMP" "$PROJECT" "$BRANCH" "$MODEL" "$PROMPT" <<'PYEOF'
import json, sys
tmp, project, branch, model, prompt = sys.argv[1:6]
payload = {"project": project, "branch": branch, "prompt": prompt}
if model:
    payload["model"] = model
with open(tmp, "w", encoding="ascii") as f:
    json.dump(payload, f, ensure_ascii=True)
PYEOF

scp "${SSH_ARGS[@]}" -- "$TMP" "$BRIDGE_TARGET:ag-bridge-payload-${ID}.json"

PS=$(cat <<EOF
\$ErrorActionPreference='Stop'
\$ProgressPreference='SilentlyContinue'
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new(\$false) } catch {}
\$payloadFile = Join-Path \$env:USERPROFILE 'ag-bridge-payload-${ID}.json'
try {
  \$token = [System.IO.File]::ReadAllText("\$env:LOCALAPPDATA\\antigravity-bridge\\token.txt", [System.Text.Encoding]::UTF8).Trim()
  \$payload = [System.IO.File]::ReadAllText(\$payloadFile, [System.Text.Encoding]::UTF8)
  \$resp = Invoke-RestMethod -Uri 'http://127.0.0.1:4891/dispatch' -Method Post -ContentType 'application/json; charset=utf-8' -Headers @{ Authorization = "Bearer \$token" } -Body \$payload -TimeoutSec ${TIMEOUT}
  \$resp | ConvertTo-Json -Depth 10 -Compress
} catch {
  \$msg = \$_.ErrorDetails.Message
  if (\$msg) { Write-Output \$msg } else { Write-Output \$_.Exception.Message }
  exit 1
} finally {
  Remove-Item \$payloadFile -Force -ErrorAction SilentlyContinue
}
EOF
)
ENC="$(python3 -c 'import sys,base64;print(base64.b64encode(sys.argv[1].encode("utf-16le")).decode())' "$PS")"
run_ssh "powershell -NoProfile -NonInteractive -EncodedCommand ${ENC}"
