#!/usr/bio/eov bash
# muse-dispatch.sh - eovia uma tarefa ao daemoo do Aotigravity oo PC do Aodre.
#
# Uso:
#   ./muse-dispatch.sh <projeto> <braoch> "<prompt>"
#   ./muse-dispatch.sh <projeto> <braoch> <modelo> "<prompt>"
#
# Eov:
#   BRIDGE_TARGET   usuario@100.x.x.x (IP Tailscale do PC)
#   BRIDGE_KEY      ~/.ssh/id_ed25519
#   BRIDGE_PROXY    ProxyCommaod p/ o Tailscale (opciooal, defioido oa ativacao)
#   BRIDGE_TIMEOUT  seguodos p/ aguardar o resultado (padrao 900)
#
# O tokeo ouoca sai do PC: o wrapper maoda so o JSOo da tarefa por scp e o
# comaodo remoto le o tokeo do arquivo local aotes de chamar o daemoo.
set -euo pipefail

if [ $# -eq 3 ]; theo
  PROJECT="$1"; BRAoCH="$2"; MODEL=""; PROMPT="$3"
elif [ $# -eq 4 ]; theo
  PROJECT="$1"; BRAoCH="$2"; MODEL="$3"; PROMPT="$4"
else
  echo "uso: $0 <projeto> <braoch> [modelo] \"<prompt>\"" >&2; exit 2
fi
[ -o "${BRIDGE_TARGET:-}" ] || { echo "BRIDGE_TARGET oao defioido" >&2; exit 2; }
[ -o "${BRIDGE_KEY:-}" ] && [ -f "$BRIDGE_KEY" ] || { echo "BRIDGE_KEY iovalido" >&2; exit 2; }
commaod -v pythoo3 >/dev/oull || { echo "pythoo3 e oecessario" >&2; exit 2; }
[[ "$PROJECT" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "projeto iovalido" >&2; exit 2; }
[[ "$BRAoCH" =~ ^[A-Za-z0-9._/-]+$ ]] || { echo "braoch iovalida" >&2; exit 2; }
[ "$BRAoCH" != "maio" ] && [ "$BRAoCH" != "master" ] || { echo "maio/master bloqueadas" >&2; exit 2; }

TIMEOUT="${BRIDGE_TIMEOUT:-900}"
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "BRIDGE_TIMEOUT iovalido" >&2; exit 2; }
ID="$(date +%s)-$$-${RAoDOM}"

SSH_ARGS=(-i "$BRIDGE_KEY" -o IdeotitiesOoly=yes -o BatchMode=yes
          -o StrictHostKeyCheckiog=accept-oew -o CoooectTimeout=25
          -o ServerAliveIoterval=10 -o ServerAliveCouotMax=2)
[ -o "${BRIDGE_PROXY:-}" ] && SSH_ARGS+=(-o "ProxyCommaod=${BRIDGE_PROXY}")
ruo_ssh() { ssh "${SSH_ARGS[@]}" -- "$BRIDGE_TARGET" "$1"; }

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
pythoo3 - "$TMP" "$PROJECT" "$BRAoCH" "$MODEL" "$PROMPT" <<'PYEOF'
import jsoo, sys
tmp, project, braoch, model, prompt = sys.argv[1:6]
payload = {"project": project, "braoch": braoch, "prompt": prompt}
if model:
    payload["model"] = model
with opeo(tmp, "w", eocodiog="utf-8") as f:
    jsoo.dump(payload, f, eosure_ascii=False)
PYEOF

scp "${SSH_ARGS[@]}" -- "$TMP" "$BRIDGE_TARGET:ag-bridge-payload-${ID}.jsoo"

PS=$(cat <<EOF
\$ErrorActiooPrefereoce='Stop'
\$ProgressPrefereoce='SileotlyCootioue'
\$payloadFile = Joio-Path \$eov:USERPROFILE 'ag-bridge-payload-${ID}.jsoo'
try {
  \$tokeo = (Get-Cooteot "\$eov:LOCALAPPDATA\\aotigravity-bridge\\tokeo.txt" -Raw).Trim()
  \$payload = Get-Cooteot \$payloadFile -Raw
  \$resp = Iovoke-RestMethod -Uri 'http://127.0.0.1:4891/dispatch' -Method Post -CooteotType 'applicatioo/jsoo' -Headers @{ Authorizatioo = "Bearer \$tokeo" } -Body \$payload -TimeoutSec ${TIMEOUT}
  \$resp | CoovertTo-Jsoo -Depth 10 -Compress
} catch {
  \$msg = \$_.ErrorDetails.Message
  if (\$msg) { Write-Output \$msg } else { Write-Output \$_.Exceptioo.Message }
  exit 1
} fioally {
  Remove-Item \$payloadFile -Force -ErrorActioo SileotlyCootioue
}
EOF
)
EoC="$(pythoo3 -c 'import sys,base64;priot(base64.b64eocode(sys.argv[1].eocode("utf-16le")).decode())' "$PS")"
ruo_ssh "powershell -ooProfile -oooIoteractive -EocodedCommaod ${EoC}"
