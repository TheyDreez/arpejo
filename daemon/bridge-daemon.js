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

const BLOCKED_BRANCHES = new Set(['main', 'master']);
const SAFE_BRANCH = /^[A-Za-z0-9._/-]+$/;
const SAFE_MODEL = /^[A-Za-z0-9._:/-]+$/;
const MAX_PROMPT_CHARS = 20000;
const MAX_BODY_BYTES = 1_000_000;
const MAX_OUTPUT_CHARS = 8000;

const busyProjects = new Set();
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
    exitCode: entry.exitCode !== undefined ? entry.exitCode : null,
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

function log(msg) {
  console.log(`[bridge-daemon] ${new Date().toISOString()} ${msg}`);
}

function loadConfig() {
  const raw = fs.readFileSync(CONFIG_FILE, 'utf8');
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
    return fs.readFileSync(TOKEN_FILE, 'utf8').trim();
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
  const once = () => { if (!called) { called = true; done(); } };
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
    setTimeout(once, 3000);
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
      child = spawn(cmd, args, {
        cwd,
        shell: false,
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
  const res = await runCommand('git', ['status', '--porcelain'], { cwd: projectPath });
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
  const auth = String(req.headers.authorization || '');
  if (!auth.startsWith('Bearer ')) return false;
  return timingSafeEqualStr(auth.slice(7).trim(), expectedToken);
}

function startServer() {
  fs.mkdirSync(BASE_DIR, { recursive: true });
  const { cfg } = loadConfig();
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
      const { cfg: freshCfg, projects } = loadConfig();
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
        server.close(() => process.exit(0));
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

    const { cfg: freshCfg, projects } = loadConfig();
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
      BLOCKED_BRANCHES.has(branch) ||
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

    if (busyProjects.has(projectId)) {
      sendJson(res, 409, { ok: false, error: `projeto ocupado com outro despacho em andamento: ${projectId}` });
      return;
    }

    busyProjects.add(projectId);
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
      const repoPath = project.path;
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
      agyArgs.push(promptFlag, prompt);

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
    }
  });

  server.listen(port, host, () => {
    fs.writeFileSync(PID_FILE, String(process.pid), 'utf8');
    const { projects } = loadConfig();
    log(`bridge-daemon ${VERSION} ativo em http://${host}:${port} (somente loopback)`);
    log(`token em ${TOKEN_FILE} (nao compartilhe o conteudo)`);
    log(`projetos autorizados: ${[...projects.keys()].sort().join(', ')}`);
  });
}

if (require.main === module) {
  startServer();
}
