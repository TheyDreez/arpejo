'use strict';

/**
 * bridge-daemon.js - Micro-daemon local: Muse (VM Linux via SSH/Tailscale) -> Antigravity (agy) no PC Windows.
 *
 * Roda na sessao interativa do desktop do Windows (sem admin, sem guardar senha).
 * Por nascer na sessao do desktop, qualquer processo filho (`agy`) herda automaticamente
 * o login do Google do desktop.
 *
 * Escuta EXCLUSIVAMENTE em 127.0.0.1:4891. Zero dependencias externas (Node.js 22+/24+).
 * 100% compativel com o contrato HTTP de muse-dispatch.sh.
 */

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const path = require('path');
const { spawn } = require('child_process');

const VERSION = '0.2.2-node';
const LOCAL_APP_DATA = process.env.LOCALAPPDATA || process.cwd();
const BASE_DIR = path.join(LOCAL_APP_DATA, 'antigravity-bridge');
const CONFIG_FILE = path.join(__dirname, 'allowed-projects.json');
const MONITOR_FILE = path.join(__dirname, 'monitor.html');
const TOKEN_FILE = path.join(BASE_DIR, 'token.txt');
const PID_FILE = path.join(BASE_DIR, 'daemon.pid');
const ACTIVITY_FILE = path.join(BASE_DIR, 'activity.jsonl');

const BLOCKED_BRANCHES = new Set(['main', 'master', 'head']);
const SAFE_BRANCH = /^[A-Za-z0-9._/-]+$/;

// A trava de branch e case-insensitive: no NTFS do Windows, "MAIN"
// e "Main" resolvem para a mesma ref que "main". Bloqueia tambem
// HEAD, refs/ e origin/ e nomes terminando em / ou .lock.
function isBlockedBranch(branch) {
  const lower = String(branch || '').toLowerCase();
  if (BLOCKED_BRANCHES.has(lower)) return true;
  if (lower.startsWith('refs/') || lower.startsWith('origin/')) return true;
  if (lower.endsWith('/') || lower.endsWith('.lock')) return true;
  return false;
}
const SAFE_MODEL = /^[A-Za-z0-9._:/-]+$/;
const MAX_PROMPT_CHARS = 20000;
const MAX_BODY_BYTES = 1_000_000;
const MAX_OUTPUT_CHARS = 8000;

const busyProjects = new Set();
const busyPaths = new Set();
const activityEvents = [];

function scrubText(text, maxLen = 600) {
  return String(text || '')
    .replace(/Bearer\s+[A-Za-z0-9._-]+/gi, 'Bearer [REDACTED]')
    .replace(/ssh-(?:ed25519|rsa)\s+[A-Za-z0-9+/=]+/gi, 'ssh-key [REDACTED]')
    .replace(/(?:token|secret|password|api[_-]?key)\s*[:=]\s*\S+/gi, '[REDACTED]')
    .slice(0, maxLen);
}

function recordActivity(entry) {
  const clean = {
    id: entry.id || crypto.randomBytes(6).toString('hex'),
    ts: entry.ts || new Date().toISOString(),
    source: entry.source || 'daemon',
    project: String(entry.project || 'local').slice(0, 80),
    branch: String(entry.branch || '').slice(0, 80),
    model: entry.model ? String(entry.model).slice(0, 60) : '',
    status: entry.status || 'done',
    promptPreview: scrubText(entry.promptPreview || '', 260),
    changedFiles: Array.isArray(entry.changedFiles) ? entry.changedFiles.slice(0, 20) : [],
    diffStat: scrubText(entry.diffStat || '', 800),
    summary: scrubText(entry.summary || '', 800),
    error: scrubText(entry.error || '', 400),
    exitCode: Number.isInteger(entry.exitCode) ? entry.exitCode : null,
    durationMs: entry.durationMs || null
  };
  const idx = activityEvents.findIndex((x) => x.id === clean.id);
  if (idx >= 0) {
    activityEvents[idx] = clean;
  } else {
    activityEvents.push(clean);
    if (activityEvents.length > 40) activityEvents.shift();
  }
  try {
    fs.appendFileSync(ACTIVITY_FILE, `${JSON.stringify(clean)}\n`, 'utf8');
  } catch {
    // ignore log append failure
  }
  return clean;
}

const ERROR_LOG_FILE = path.join(BASE_DIR, 'daemon-error.log');

function log(msg) {
  const line = `[bridge-daemon] ${new Date().toISOString()} ${msg}`;
  console.log(line);
  // start-daemon.vbs descarta stdout/stderr, entao o diagnostico
  // tambem vai para arquivo; sem isso, falhas do daemon sao invisiveis.
  try {
    fs.appendFileSync(ERROR_LOG_FILE, `${line}\n`, 'utf8');
  } catch {
    // ignore log append failure
  }
}

function loadConfig() {
  let raw = fs.readFileSync(CONFIG_FILE, 'utf8');
  if (raw.charCodeAt(0) === 0xFEFF) raw = raw.slice(1);
  const cfg = JSON.parse(raw);
  const projects = new Map();
  for (const p of cfg.projects || []) {
    if (p && p.id && p.path) {
      projects.set(p.id, p);
    }
  }
  return { cfg, projects };
}

function loadOrCreateToken() {
  fs.mkdirSync(BASE_DIR, { recursive: true });
  if (fs.existsSync(TOKEN_FILE)) {
    const existing = fs.readFileSync(TOKEN_FILE, 'utf8').trim();
    // Token vazio ou curto autenticaria qualquer requisicao com
    // "Bearer " vazio; regenere em vez de aceitar um token invalido.
    if (existing.length >= 64) return existing;
    log('token.txt vazio ou curto; gerando um token novo.');
  }
  const token = crypto.randomBytes(32).toString('hex');
  fs.writeFileSync(TOKEN_FILE, `${token}\n`, 'utf8');
  // Best-effort: restringir ACL do arquivo de token apenas ao usuario atual
  try {
    const user = process.env.USERNAME;
    if (user) {
      const child = spawn('icacls', [TOKEN_FILE, '/inheritance:r', '/grant:r', `${user}:F`], {
        windowsHide: true,
        stdio: 'ignore'
      });
      child.on('error', () => {});
    }
  } catch (err) {
    log(`aviso: nao foi possivel restringir ACL do token (${err.message})`);
  }
  return token;
}

function timingSafeEqualStr(a, b) {
  const bufA = Buffer.from(String(a || ''), 'utf8');
  const bufB = Buffer.from(String(b || ''), 'utf8');
  if (bufA.length !== bufB.length) return false;
  return crypto.timingSafeEqual(bufA, bufB);
}

function trunc(text, limit = MAX_OUTPUT_CHARS) {
  const s = String(text || '');
  if (s.length <= limit) return s;
  return `${s.slice(0, limit)}\n... [cortado, total ${s.length} caracteres]`;
}

function resolveAgyBinary(cfg) {
  const configured = String(cfg.agyPath || 'agy').trim();
  if (configured !== 'agy' && fs.existsSync(configured)) {
    return configured;
  }
  const defaultExe = path.join(LOCAL_APP_DATA, 'agy', 'bin', 'agy.exe');
  if (fs.existsSync(defaultExe)) {
    return defaultExe;
  }
  const defaultCmd = path.join(LOCAL_APP_DATA, 'agy', 'bin', 'agy.cmd');
  if (fs.existsSync(defaultCmd)) {
    return defaultCmd;
  }
  return configured;
}

// Mata o processo e toda a arvore de filhos no Windows.
// child.kill() so mata o filho direto; sem isso, um descendente
// (ex.: um build disparado pelo agy) continuaria rodando depois
// que o daemon liberasse o lock. O callback roda quando a arvore
// morre ou apos o teto de 3s, para nao travar o daemon.
function killProcessTree(child, done) {
  let called = false;
  let timer = null;
  const once = () => {
    if (!called) {
      called = true;
      if (timer) { clearTimeout(timer); timer = null; }
      done();
    }
  };
  if (!child || child.pid === undefined) { once(); return; }
  try {
    const killer = spawn('taskkill', ['/PID', String(child.pid), '/T', '/F'], {
      windowsHide: true,
      stdio: 'ignore'
    });
    killer.on('error', () => {
      try { child.kill('SIGKILL'); } catch {}
      once();
    });
    killer.on('exit', () => {
      try { child.kill('SIGKILL'); } catch {}
      once();
    });
    timer = setTimeout(once, 3000);
  } catch {
    try { child.kill('SIGKILL'); } catch {}
    once();
  }
}

function runCommand(cmd, args, { cwd, timeoutMs = 60000 } = {}) {
  return new Promise((resolve) => {
    let stdout = '';
    let stderr = '';
    let settled = false;
    let timedOut = false;

    const finish = (code, errOverride) => {
      if (settled) return;
      settled = true;
      resolve({
        code,
        stdout,
        stderr: errOverride !== undefined ? errOverride : stderr
      });
    };

    let child;
    try {
      // No Node 22+ (pos-CVE-2024-27980), spawn de .cmd/.bat com
      // shell: false lanca EINVAL. Use shell apenas nesse fallback.
      const useShell = /\.cmd$/i.test(cmd) || /\.bat$/i.test(cmd);
      child = spawn(cmd, args, {
        cwd,
        shell: useShell,
        windowsHide: true,
        stdio: ['ignore', 'pipe', 'pipe']
      });
    } catch (err) {
      finish(127, `falha ao iniciar ${cmd}: ${err.message}`);
      return;
    }

    const timer = setTimeout(() => {
      timedOut = true;
      killProcessTree(child, () => {
        finish(124, `timeout apos ${Math.round(timeoutMs / 1000)}s: ${cmd}`);
      });
    }, timeoutMs);

    child.stdout.on('data', (chunk) => {
      if (stdout.length < MAX_OUTPUT_CHARS * 4) {
        stdout += chunk.toString('utf8');
      }
    });
    child.stderr.on('data', (chunk) => {
      if (stderr.length < MAX_OUTPUT_CHARS * 4) {
        stderr += chunk.toString('utf8');
      }
    });

    child.on('error', (err) => {
      clearTimeout(timer);
      if (err.code === 'ENOENT') {
        finish(127, `comando nao encontrado: ${cmd}`);
      } else {
        finish(1, `erro ao executar ${cmd}: ${err.message}`);
      }
    });

    child.on('close', (code) => {
      clearTimeout(timer);
      if (!timedOut) {
        finish(typeof code === 'number' ? code : 1);
      }
    });
  });
}

async function gitStatus(projectPath) {
  const res = await runCommand('git', ['-c', 'core.quotepath=false', 'status', '--porcelain'], { cwd: projectPath });
  if (res.code !== 0) return null;
  return res.stdout
    .split(/\r?\n/)
    .filter((line) => line.length > 3)
    .map((line) => line.slice(3));
}

async function gitBranch(projectPath) {
  const res = await runCommand('git', ['branch', '--show-current'], { cwd: projectPath });
  return res.code === 0 ? res.stdout.trim() : '';
}

function sendJson(res, status, payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': String(body.length),
    'Cache-Control': 'no-store'
  });
  res.end(body);
}

function readJsonBody(req) {
  return new Promise((resolve) => {
    const lenHeader = Number(req.headers['content-length'] || 0);
    if (lenHeader > MAX_BODY_BYTES) {
      resolve(null);
      return;
    }
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > MAX_BODY_BYTES) {
        req.destroy();
        resolve(null);
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      try {
        const raw = Buffer.concat(chunks).toString('utf8');
        resolve(JSON.parse(raw));
      } catch {
        resolve(null);
      }
    });
    req.on('error', () => resolve(null));
  });
}

function isAuthorized(req, expectedToken) {
  if (!expectedToken) return false;
  const auth = String(req.headers.authorization || '');
  if (!auth.startsWith('Bearer ')) return false;
  return timingSafeEqualStr(auth.slice(7).trim(), expectedToken);
}

// Rede de seguranca: uma rejeicao nao tratada (ex.: loadConfig falhando
// dentro de um handler async) derrubaria o processo no Node 22+.
// Registre e continue em vez de encerrar o daemon.
process.on('unhandledRejection', (err) => {
  log(`rejeicao nao tratada: ${err && err.message ? err.message : err}`);
});

function startServer() {
  fs.mkdirSync(BASE_DIR, { recursive: true });
  let cfg;
  try {
    ({ cfg } = loadConfig());
  } catch (err) {
    console.error(`ERRO: nao foi possivel carregar ${CONFIG_FILE}: ${err.message}`);
    process.exit(2);
  }
  const host = String(cfg.listen || '127.0.0.1').trim();
  const port = Number(cfg.port || 4891);
  if (host !== '127.0.0.1') {
    console.error('ERRO: o daemon so escuta em 127.0.0.1 por seguranca.');
    process.exit(2);
  }

  const token = loadOrCreateToken();

  const server = http.createServer(async (req, res) => {
    const method = req.method || 'GET';
    const urlPath = (req.url || '/').split('?')[0];

    // Painel visual local (somente loopback 127.0.0.1, sem segredos)
    if (method === 'GET' && (urlPath === '/' || urlPath === '/ui')) {
      try {
        const html = fs.readFileSync(MONITOR_FILE, 'utf8');
        res.writeHead(200, {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-store'
        });
        res.end(html);
      } catch {
        sendJson(res, 404, { ok: false, error: 'monitor.html nao encontrado' });
      }
      return;
    }

    if (!isAuthorized(req, token)) {
      sendJson(res, 401, { ok: false, error: 'token invalido' });
      return;
    }

    // /events exige token: devolve previa de prompt e historico de atividade
    if (method === 'GET' && urlPath === '/events') {
      sendJson(res, 200, {
        ok: true,
        version: VERSION,
        busyProjects: [...busyProjects],
        events: activityEvents
      });
      return;
    }

    if (method === 'POST' && urlPath === '/activity') {
      const data = await readJsonBody(req);
      if (!data || typeof data !== 'object') {
        sendJson(res, 400, { ok: false, error: 'JSON invalido' });
        return;
      }
      const saved = recordActivity({ ...data, source: data.source || 'muse-ssh' });
      sendJson(res, 200, { ok: true, id: saved.id });
      return;
    }

    if (method === 'GET' && urlPath === '/health') {
      let freshCfg;
      let projects;
      try {
        ({ cfg: freshCfg, projects } = loadConfig());
      } catch (err) {
        sendJson(res, 500, { ok: false, error: `configuracao invalida: ${err.message}` });
        return;
      }
      const agyBin = resolveAgyBinary(freshCfg);
      sendJson(res, 200, {
        ok: true,
        version: VERSION,
        projects: [...projects.keys()].sort(),
        busyProjects: [...busyProjects],
        agyBinary: agyBin
      });
      return;
    }

    if (method === 'POST' && urlPath === '/shutdown') {
      sendJson(res, 200, { ok: true, summary: 'encerrando' });
      log('shutdown solicitado; encerrando');
      setTimeout(() => {
        // server.close() sozinho aguarda conexoes keep-alive (o monitor
        // faz polling a cada 1,2s) e pode nunca encerrar. Feche as
        // conexoes ativas, apague o PID e garanta a saida com fallback.
        try {
          if (typeof server.closeAllConnections === 'function') server.closeAllConnections();
          else if (typeof server.closeIdleConnections === 'function') server.closeIdleConnections();
        } catch {}
        try { fs.unlinkSync(PID_FILE); } catch {}
        server.close(() => process.exit(0));
        setTimeout(() => process.exit(0), 2000);
      }, 150);
      return;
    }

    if (method !== 'POST' || urlPath !== '/dispatch') {
      sendJson(res, 404, { ok: false, error: 'rota desconhecida' });
      return;
    }

    const data = await readJsonBody(req);
    if (!data || typeof data !== 'object') {
      sendJson(res, 400, { ok: false, error: 'JSON invalido' });
      return;
    }

    let freshCfg;
    let projects;
    try {
      ({ cfg: freshCfg, projects } = loadConfig());
    } catch (err) {
      sendJson(res, 500, { ok: false, error: `configuracao invalida: ${err.message}` });
      return;
    }
    const projectId = String(data.project || '').trim();
    const branch = String(data.branch || '').trim();
    const model = data.model ? String(data.model).trim() : null;
    const prompt = data.prompt;

    const project = projects.get(projectId);
    if (!project) {
      sendJson(res, 404, { ok: false, error: `projeto fora da allowlist: ${projectId}` });
      return;
    }
    if (
      !branch ||
      isBlockedBranch(branch) ||
      branch.includes('..') ||
      !SAFE_BRANCH.test(branch) ||
      branch.startsWith('-') ||
      branch.startsWith('/')
    ) {
      sendJson(res, 400, { ok: false, error: `branch bloqueada ou invalida: ${branch}` });
      return;
    }
    const allowedModels = Array.isArray(freshCfg.allowedModels) ? freshCfg.allowedModels : [];
    if (model !== null && (!SAFE_MODEL.test(model) || !allowedModels.includes(model))) {
      sendJson(res, 400, { ok: false, error: `modelo fora da lista permitida: ${model}` });
      return;
    }
    if (typeof prompt !== 'string' || !prompt.trim() || prompt.length > MAX_PROMPT_CHARS) {
      sendJson(res, 400, { ok: false, error: `prompt vazio ou maior que ${MAX_PROMPT_CHARS} caracteres` });
      return;
    }

    // O lock e pelo caminho canonico do repositorio, nao so pelo ID:
    // dois projetos na allowlist apontando para a mesma pasta (ou
    // subpasta do mesmo repo) nao podem rodar em paralelo na mesma arvore.
    const repoPath = project.path;
    let canonicalPath;
    try { canonicalPath = fs.realpathSync(repoPath); } catch { canonicalPath = path.resolve(repoPath); }

    if (busyProjects.has(projectId) || busyPaths.has(canonicalPath)) {
      sendJson(res, 409, { ok: false, error: `projeto ocupado com outro despacho em andamento: ${projectId}` });
      return;
    }

    busyProjects.add(projectId);
    busyPaths.add(canonicalPath);
    const evtId = crypto.randomBytes(6).toString('hex');
    const startedAt = Date.now();
    recordActivity({
      id: evtId,
      source: 'antigravity-dispatch',
      project: projectId,
      branch,
      model: model || 'padrao',
      status: 'running',
      promptPreview: prompt
    });
    try {
      if (!fs.existsSync(repoPath) || !fs.statSync(repoPath).isDirectory()) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: `diretorio nao encontrado`, durationMs: Date.now() - startedAt });
        sendJson(res, 500, { ok: false, error: `diretorio nao encontrado: ${repoPath}` });
        return;
      }

      const gitCheck = await runCommand('git', ['rev-parse', '--git-dir'], { cwd: repoPath });
      if (gitCheck.code !== 0) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: `diretorio nao e um repo git`, durationMs: Date.now() - startedAt });
        sendJson(res, 500, { ok: false, error: `diretorio nao e um repo git: ${repoPath}` });
        return;
      }

      const dirty = await gitStatus(repoPath);
      if (dirty === null) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: 'git status falhou', durationMs: Date.now() - startedAt });
        sendJson(res, 500, { ok: false, error: 'git status falhou' });
        return;
      }
      if (dirty.length > 0) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, changedFiles: dirty, error: 'arvore git suja', durationMs: Date.now() - startedAt });
        sendJson(res, 409, {
          ok: false,
          error: 'arvore git suja; commite ou descarte antes',
          changedFiles: dirty
        });
        return;
      }

      const current = await gitBranch(repoPath);
      if (current !== branch) {
        const exists = await runCommand('git', ['show-ref', '--verify', '--quiet', `refs/heads/${branch}`], {
          cwd: repoPath
        });
        const checkoutArgs = exists.code === 0 ? ['checkout', branch] : ['checkout', '-b', branch];
        const checkoutRes = await runCommand('git', checkoutArgs, { cwd: repoPath });
        if (checkoutRes.code !== 0) {
          recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: `falha no checkout ${branch}`, durationMs: Date.now() - startedAt });
          sendJson(res, 500, {
            ok: false,
            error: `nao foi possivel ir para ${branch}: ${checkoutRes.stderr.trim()}`
          });
          return;
        }
      }

      const agyBin = resolveAgyBinary(freshCfg);
      const agyArgs = [];
      const agyMode = String(freshCfg.agyMode || 'accept-edits').trim();
      if (agyMode) {
        agyArgs.push('--mode', agyMode);
      }
      if (model) {
        agyArgs.push('--model', model);
      }
      const agySettings = String(freshCfg.agySettings || '').trim();
      if (agySettings) {
        agyArgs.push('--settings', agySettings);
      }
      const promptFlag = String(freshCfg.agyPromptFlag || '--print').trim();
      // Um prompt iniciando com - pode ser interpretado como flag da CLI.
      // Prefixar com um espaco impede isso sem mudar o sentido do prompt.
      const safePrompt = prompt.startsWith('-') ? ` ${prompt}` : prompt;
      agyArgs.push(promptFlag, safePrompt);

      const timeoutSec = Math.max(30, Number(freshCfg.agyTimeoutSeconds) || 900);
      log(`dispatch ${projectId}@${branch} model=${model || 'padrao'} bin=${agyBin}`);
      const agyRes = await runCommand(agyBin, agyArgs, { cwd: repoPath, timeoutMs: timeoutSec * 1000 });

      if (agyRes.code === 127) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, exitCode: 127, error: 'agy nao encontrado', durationMs: Date.now() - startedAt });
        sendJson(res, 503, { ok: false, error: 'agy nao encontrado; instale a CLI oficial do Antigravity' });
        return;
      }

      const diffStatRes = await runCommand('git', ['diff', '--stat'], { cwd: repoPath });
      const finalBranch = await gitBranch(repoPath);
      // A trava de main/master vale na entrada, mas o agente pode trocar
      // de branch depois de iniciar. Falhe se ele terminou em uma branch bloqueada.
      if (isBlockedBranch(finalBranch)) {
        recordActivity({
          id: evtId,
          source: 'antigravity-dispatch',
          project: projectId,
          branch: finalBranch,
          model: model || 'padrao',
          status: 'error',
          promptPreview: prompt,
          error: `o agente mudou para uma branch bloqueada: ${finalBranch}`,
          exitCode: agyRes.code,
          durationMs: Date.now() - startedAt
        });
        sendJson(res, 500, { ok: false, error: `o agente mudou para uma branch bloqueada: ${finalBranch}` });
        return;
      }
      const finalChanged = (await gitStatus(repoPath)) || [];
      recordActivity({
        id: evtId,
        source: 'antigravity-dispatch',
        project: projectId,
        branch: finalBranch,
        model: model || 'padrao',
        status: agyRes.code === 0 ? 'done' : 'error',
        promptPreview: prompt,
        changedFiles: finalChanged,
        diffStat: diffStatRes.stdout || '',
        summary: trunc(agyRes.stdout, 700),
        error: agyRes.code === 0 ? '' : trunc(agyRes.stderr, 400),
        exitCode: agyRes.code,
        durationMs: Date.now() - startedAt
      });
      sendJson(res, 200, {
        ok: agyRes.code === 0,
        exitCode: agyRes.code,
        branch: finalBranch,
        changedFiles: finalChanged,
        diffStat: diffStatRes.stdout || '',
        summary: trunc(agyRes.stdout),
        stderr: trunc(agyRes.stderr)
      });
    } finally {
      busyProjects.delete(projectId);
      busyPaths.delete(canonicalPath);
    }
  });

  server.listen(port, host, () => {
    fs.writeFileSync(PID_FILE, String(process.pid), 'utf8');
    let projectNames = [];
    try {
      const { projects } = loadConfig();
      projectNames = [...projects.keys()].sort();
    } catch (err) {
      log(`aviso: nao foi possivel reler a configuracao na inicializacao (${err.message})`);
      projectNames = (cfg.projects || []).map((p) => p.id).filter(Boolean).sort();
    }
    log(`bridge-daemon ${VERSION} ativo em http://${host}:${port} (somente loopback)`);
    log(`token em ${TOKEN_FILE} (nao compartilhe o conteudo)`);
    log(`projetos autorizados: ${projectNames.join(', ')}`);
  });
}

if (require.main === module) {
  startServer();
}
