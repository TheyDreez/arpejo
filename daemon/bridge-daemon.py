#!/usr/bin/env python3
"""bridge-daemon.py - micro-daemon local: Muse -> Antigravity (agy) no PC.

Roda dentro da sessao interativa do desktop do Windows (iniciado ao logar,
sem admin e sem guardar senha do Google). Por nascer na sessao, qualquer
chamada ao `agy` herda automaticamente o login do desktop (resolve o
"Authentication required" do SSH puro, sem Task Scheduler e sem automacao
de mouse/teclado).

Escuta SOMENTE em 127.0.0.1:4891 (nada exposto no Tailscale nem na LAN).
Autenticacao por token aleatorio de 256 bits em arquivo no perfil do
usuario. O Muse chega ate aqui por SSH com chave (o SSH e o transporte;
o daemon nunca abre porta para fora).

Dependencias: nenhuma (so biblioteca padrao do Python 3.10+).

Endpoints (todos exigem Authorization: Bearer <token>):
  GET  /health    -> { ok, version, projects }
  POST /dispatch  -> { project, branch, model?, prompt }
                    devolve { ok, exitCode, branch, changedFiles, diffStat,
                              summary, stderr }
  POST /shutdown  -> encerra o daemon (para testes e manutencao)

Regras aplicadas pelo daemon (nao negociaveis):
  - project precisa estar na allowlist de allowed-projects.json;
  - branch nunca pode ser main ou master (trava hard-coded);
  - model, se informado, precisa estar na lista permitida;
  - a arvore git precisa estar limpa antes de qualquer despacho;
  - o prompt vai como argumento de processo (sem shell), sem injecao.
"""

import hashlib
import hmac
import json
import os
import re
import secrets
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

VERSION = "0.1.0"
BASE_DIR = Path(os.environ.get("LOCALAPPDATA", ".")) / "antigravity-bridge"
CONFIG_FILE = Path(__file__).with_name("allowed-projects.json")
TOKEN_FILE = BASE_DIR / "token.txt"
PID_FILE = BASE_DIR / "daemon.pid"

BLOCKED_BRANCHES = {"main", "master"}
SAFE_BRANCH = re.compile(r"^[A-Za-z0-9._/-]+$")
SAFE_MODEL = re.compile(r"^[A-Za-z0-9._:/-]+$")
MAX_PROMPT_CHARS = 20000
MAX_BODY_BYTES = 1_000_000
MAX_OUTPUT_CHARS = 8000


def log(msg):
    print(f"[bridge-daemon] {msg}", flush=True)


def load_config():
    with open(CONFIG_FILE, encoding="utf-8") as f:
        cfg = json.load(f)
    projects = {p["id"]: p for p in cfg["projects"]}
    return cfg, projects


def load_or_create_token():
    BASE_DIR.mkdir(parents=True, exist_ok=True)
    if TOKEN_FILE.exists():
        return TOKEN_FILE.read_text(encoding="utf-8").strip()
    token = secrets.token_hex(32)  # 256 bits
    TOKEN_FILE.write_text(token + "\n", encoding="utf-8")
    # Best-effort: restringe o arquivo ao usuario (o perfil ja e privado
    # por padrao; se o icacls falhar, so registra o aviso).
    try:
        subprocess.run(
            ["icacls", str(TOKEN_FILE), "/inheritance:r", "/grant:r",
             f"{os.environ['USERNAME']}:F"],
            capture_output=True, timeout=30, check=False)
    except Exception as exc:  # noqa: BLE001 - endurecer e opcional
        log(f"aviso: nao foi possivel restringir o token ({exc})")
    return token


def run(cmd, cwd=None, timeout=60):
    """Roda um comando sem shell e devolve (exit_code, stdout, stderr)."""
    try:
        proc = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True,
                              encoding="utf-8", errors="replace",
                              timeout=timeout)
        return proc.returncode, proc.stdout, proc.stderr
    except FileNotFoundError:
        return 127, "", f"comando nao encontrado: {cmd[0]}"
    except subprocess.TimeoutExpired:
        return 124, "", f"timeout apos {timeout}s: {' '.join(cmd)}"


def git_status(project_path):
    code, out, _ = run(["git", "status", "--porcelain"], cwd=project_path)
    if code != 0:
        return None
    files = [line[3:] for line in out.splitlines() if len(line) > 3]
    return files


def git_branch(project_path):
    code, out, _ = run(["git", "branch", "--show-current"], cwd=project_path)
    return out.strip() if code == 0 else ""


def trunc(text, limit=MAX_OUTPUT_CHARS):
    if len(text) <= limit:
        return text
    return text[:limit] + f"\n... [cortado, total {len(text)} caracteres]"


class Handler(BaseHTTPRequestHandler):
    cfg, projects = load_config()
    token = load_or_create_token()
    protocol_version = "HTTP/1.1"

    def _send(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _auth(self):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            return False
        return hmac.compare_digest(auth[7:].strip(), self.token)

    def _read_json(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > MAX_BODY_BYTES:
            return None
        raw = self.rfile.read(length)
        try:
            return json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return None

    def do_GET(self):
        if self.path != "/health":
            self._send(404, {"ok": False, "error": "rota desconhecida"})
            return
        if not self._auth():
            self._send(401, {"ok": False, "error": "token invalido"})
            return
        self._send(200, {"ok": True, "version": VERSION,
                         "projects": sorted(self.projects)})

    def do_POST(self):
        if not self._auth():
            self._send(401, {"ok": False, "error": "token invalido"})
            return
        if self.path == "/shutdown":
            self._send(200, {"ok": True, "summary": "encerrando"})
            log("shutdown solicitado; encerrando")
            import threading
            threading.Thread(target=self.server.shutdown, daemon=True).start()
            return
        if self.path != "/dispatch":
            self._send(404, {"ok": False, "error": "rota desconhecida"})
            return
        data = self._read_json()
        if data is None:
            self._send(400, {"ok": False, "error": "JSON invalido"})
            return
        self._dispatch(data)

    def _dispatch(self, data):
        project_id = data.get("project", "")
        branch = data.get("branch", "")
        model = data.get("model") or None
        prompt = data.get("prompt", "")

        project = self.projects.get(project_id)
        if project is None:
            self._send(404, {"ok": False,
                             "error": f"projeto fora da allowlist: {project_id}"})
            return
        if (not branch or branch in BLOCKED_BRANCHES
                or ".." in branch or not SAFE_BRANCH.match(branch)
                or branch.startswith(("-", "/"))):
            self._send(400, {"ok": False,
                             "error": f"branch bloqueada ou invalida: {branch}"})
            return
        if model is not None and (
                not SAFE_MODEL.match(model)
                or model not in self.cfg.get("allowedModels", [])):
            self._send(400, {"ok": False,
                             "error": f"modelo fora da lista permitida: {model}"})
            return
        if not isinstance(prompt, str) or not prompt.strip() \
                or len(prompt) > MAX_PROMPT_CHARS:
            self._send(400, {"ok": False,
                             "error": "prompt vazio ou maior que 20000 caracteres"})
            return

        path = Path(project["path"])
        if not path.is_dir() \
                or run(["git", "rev-parse", "--git-dir"], cwd=str(path))[0] != 0:
            self._send(500, {"ok": False,
                             "error": f"diretorio nao e um repo git: {path}"})
            return

        dirty = git_status(str(path))
        if dirty is None:
            self._send(500, {"ok": False, "error": "git status falhou"})
            return
        if dirty:
            self._send(409, {"ok": False,
                             "error": "arvore git suja; commite ou descarte antes",
                             "changedFiles": dirty})
            return

        current = git_branch(str(path))
        if current != branch:
            exists = run(["git", "show-ref", "--verify", "--quiet",
                          f"refs/heads/{branch}"], cwd=str(path))[0] == 0
            cmd = ["git", "checkout", branch] if exists \
                else ["git", "checkout", "-b", branch]
            code, _, err = run(cmd, cwd=str(path))
            if code != 0:
                self._send(500, {"ok": False,
                                 "error": f"nao foi possivel ir para {branch}: {err.strip()}"})
                return

        agy = [self.cfg.get("agyPath", "agy")]
        if model:
            agy += ["--model", model]
        agy += ["--print", prompt]
        timeout = int(self.cfg.get("agyTimeoutSeconds", 900))
        log(f"dispatch {project_id}@{branch} model={model or 'padrao'}")
        code, out, err = run(agy, cwd=str(path), timeout=timeout)
        if code == 127:
            self._send(503, {"ok": False,
                             "error": "agy nao encontrado no PATH; instale a CLI oficial"})
            return

        self._send(200, {
            "ok": code == 0,
            "exitCode": code,
            "branch": git_branch(str(path)),
            "changedFiles": git_status(str(path)) or [],
            "diffStat": run(["git", "diff", "--stat"], cwd=str(path))[1],
            "summary": trunc(out),
            "stderr": trunc(err),
        })

    def log_message(self, fmt, *args):  # silencia o log padrao do http.server
        log(f"{self.address_string()} {fmt % args}")


def main():
    BASE_DIR.mkdir(parents=True, exist_ok=True)
    cfg, _ = load_config()
    host = cfg.get("listen", "127.0.0.1")
    port = int(cfg.get("port", 4891))
    if host != "127.0.0.1":
        print("ERRO: o daemon so escuta em 127.0.0.1 por seguranca.", file=sys.stderr)
        sys.exit(2)
    PID_FILE.write_text(str(os.getpid()), encoding="utf-8")
    log(f"bridge-daemon {VERSION} em http://{host}:{port} (so loopback)")
    log(f"token em {TOKEN_FILE} (nao compartilhe o conteudo)")
    log(f"projetos: {', '.join(sorted(load_config()[1]))}")
    ThreadingHTTPServer((host, port), Handler).serve_forever()


if __name__ == "__main__":
    main()
