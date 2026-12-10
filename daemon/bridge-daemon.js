'use strict';

/**
 * bridge-daemon.js - Micro-daemon local: Muse (VM Linux via SSH/Tailscale) -> Antigravity (agy) no PC Windows.
 *
 * Roda na sessao interativa do desktop do Windows (sem admin, sem guardar senha).
 * Por nascer na sessao do desktop, qualquer processo filho (`agy`) herda automaticamente
 * o login do Google do desktop.
 *
 * Escuta EXCLUSIVAMENTE em 127.0.0.1. Zero dependencias externas (Node.js 22+).
 * Compativel com o contrato HTTP de muse-dispatch.sh.
 */

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const path = require('path');
const { spawn, spawnSync } = require('child_process');

const VERSION = '0.2.3-node';
const BLOCKED_BRANCHES = new Set(['main', 'master', 'head']);
const SAFE_BRANCH = /^[A-Za-z0-9._/-]+$/;
const SAFE_MODEL = /^[A-Za-z0-9._:/-]+$/;
const SAFE_CLI_ARG = /^[A-Za-z0-9._-]+$/;
const MAX_PROMPT_CHARS = 20000;
const MAX_BODY_BYTES = 1_000_000;
const MAX_OUTPUT_CHARS = 8000;
const MAX_LOG_BYTES = 2_000_000;

function scrubText(text, maxLen = 600) {
  return String(text || '')
    .replace(/Bearer\s+[A-Za-z0-9._-]+/gi, 'Bearer [REDACTED]')
    .replace(/ssh-(?:ed25519|rsa)\s+[A-Za-z0-9+/=]+/gi, 'ssh-key [REDACTED]')
    .replace(/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----/g, '[PRIVATE KEY REDACTED]')
    .replace(/\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{16,})\b/g, '[TOKEN REDACTED]')
    .replace(/([a-z][a-z0-9+.-]*:\/\/)([^:\s/@]+):([^@\s/]+)@/gi, '$1[REDACTED]:[REDACTED]@')
    .replace(/(?:token|secret|password|api[_-]?key)\s*[:=]\s*\S+/gi, '[REDACTED]')
    .slice(0, maxLen);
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

function canonicalRepoPath(repoPath) {
  let resolved = path.resolve(repoPath);
  try {
    resolved = fs.realpathSync.native(resolved);
  } catch {
    // Mantem path.resolve se o caminho ainda nao existir
  }
  return process.platform === 'win32' ? resolved.toLowerCase() : resolved;
}

function resolveAgyBinary(cfg, localAppData = process.env.LOCALAPPDATA || process.cwd()) {
  const configured = String(cfg.agyPath || 'agy').trim();
  if (configured !== 'agy' && fs.existsSync(configured)) {
    return configured;
  }
  const defaultExe = path.join(localAppData, 'agy', 'bin', 'agy.exe');
  if (fs.existsSync(defaultExe)) {
    return defaultExe;
  }
  return configured;
}

function isValidBranchName(branch) {
  if (!branch) return false;
  const lower = branch.toLowerCase();
  if (BLOCKED_BRANCHES.has(lower)) return false;
  if (
    branch.includes('..') ||
    branch.includes('//') ||
    !SAFE_BRANCH.test(branch) ||
    branch.startsWith('-') ||
    branch.startsWith('/') ||
    branch.endsWith('/') ||
    branch.endsWith('.') ||
    lower.endsWith('.lock')
  ) {
    return false;
  }
  return true;
}

function isAllowedHost(req, boundPort) {
  const hostHeader = String(req.headers.host || '').toLowerCase();
  return (
    hostHeader === `127.0.0.1:${boundPort}` ||
    hostHeader === `localhost:${boundPort}` ||
    hostHeader === '127.0.0.1' ||
    hostHeader === 'localhost'
  );
}

function isAuthorized(req, expectedToken) {
  if (!expectedToken || expectedToken.length < 32) return false;
  const auth = String(req.headers.authorization || '');
  if (!auth.startsWith('Bearer ')) return false;
  return timingSafeEqualStr(auth.slice(7).trim(), expectedToken);
}

function killProcessTree(child, done) {
  let called = false;
  const once = () => {
    if (!called) {
      called = true;
      done();
    }
  };
  if (!child || child.pid === undefined) {
    once();
    return;
  }
  if (process.platform !== 'win32') {
    try {
      child.kill('SIGKILL');
    } catch {
      // ignore
    }
    once();
    return;
  }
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
    setTimeout(once, 3000).unref();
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
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff'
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

function createDaemonServer(options = {}) {
  const localAppData = options.localAppData || process.env.LOCALAPPDATA || process.cwd();
  const baseDir = options.baseDir || process.env.ARPEJO_BASE_DIR || path.join(localAppData, 'antigravity-bridge');
  const configFile = options.configFile || process.env.ARPEJO_CONFIG_FILE || path.join(__dirname, 'allowed-projects.json');
  const monitorFile = options.monitorFile || process.env.ARPEJO_MONITOR_FILE || path.join(__dirname, 'monitor.html');
  const tokenFile = path.join(baseDir, 'token.txt');
  const pidFile = path.join(baseDir, 'daemon.pid');
  const activityFile = path.join(baseDir, 'activity.jsonl');
  const logFile = path.join(baseDir, 'daemon.log');
  const exitOnShutdown = options.exitOnShutdown !== undefined ? options.exitOnShutdown : true;
  const runAgy = options.runAgy || runCommand;
  const silentLogs = Boolean(options.silentLogs);

  const busyPaths = new Map();
  const activityEvents = [];

  function getBusyProjects() {
    return [...new Set(busyPaths.values())].sort();
  }

  function log(msg) {
    const line = `[bridge-daemon] ${new Date().toISOString()} ${msg}`;
    if (!silentLogs) {
      console.log(line);
    }
    try {
      if (fs.existsSync(logFile) && fs.statSync(logFile).size > MAX_LOG_BYTES) {
        fs.writeFileSync(logFile, `${line}\n`, 'utf8');
      } else {
        fs.appendFileSync(logFile, `${line}\n`, 'utf8');
      }
    } catch {
      // ignore log file write failure
    }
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
      durationMs: Number.isFinite(entry.durationMs) ? Math.max(0, Math.round(entry.durationMs)) : null
    };
    const idx = activityEvents.findIndex((x) => x.id === clean.id);
    if (idx >= 0) {
      activityEvents[idx] = clean;
    } else {
      activityEvents.push(clean);
      if (activityEvents.length > 40) activityEvents.shift();
    }
    try {
      fs.appendFileSync(activityFile, `${JSON.stringify(clean)}\n`, 'utf8');
    } catch {
      // ignore log append failure
    }
    return clean;
  }

  function loadConfig() {
    const raw = fs.readFileSync(configFile, 'utf8').replace(/^\uFEFF/, '');
    const cfg = JSON.parse(raw);
    const projects = new Map();
    for (const p of cfg.projects || []) {
      if (p && p.id && p.path) {
        projects.set(p.id, p);
      }
    }
    return { cfg, projects };
  }

  function restrictTokenAcl() {
    if (process.platform !== 'win32') {
      try {
        fs.chmodSync(tokenFile, 0o600);
      } catch (err) {
        log(`aviso: nao foi possivel aplicar chmod 600 no token (${err.message})`);
      }
      return;
    }
    try {
      const user = process.env.USERNAME;
      const domain = process.env.USERDOMAIN;
      const principal = domain && user ? `${domain}\\${user}` : user;
      if (!principal) return;
      const res = spawnSync('icacls', [tokenFile, '/inheritance:r', '/grant:r', `${principal}:F`], {
        windowsHide: true,
        stdio: 'pipe'
      });
      if (res.error || res.status !== 0) {
        log(`aviso: icacls retornou status=${res.status} ao restringir ACL do token`);
      }
    } catch (err) {
      log(`aviso: nao foi possivel restringir ACL do token (${err.message})`);
    }
  }

  function loadOrCreateToken() {
    fs.mkdirSync(baseDir, { recursive: true });
    if (fs.existsSync(tokenFile)) {
      const existing = fs.readFileSync(tokenFile, 'utf8').replace(/^\uFEFF/, '').trim();
      if (/^[a-f0-9]{64}$/i.test(existing)) {
        return existing;
      }
      log('aviso: token.txt vazio ou corrompido; gerando novo token de 256 bits');
    }
    const token = crypto.randomBytes(32).toString('hex');
    fs.writeFileSync(tokenFile, `${token}\n`, 'utf8');
    restrictTokenAcl();
    return token;
  }

  fs.mkdirSync(baseDir, { recursive: true });
  const { cfg } = loadConfig();
  const host = String(cfg.listen || '127.0.0.1').trim();
  const configuredPort = cfg.port !== undefined && cfg.port !== null ? Number(cfg.port) : 4891;
  if (host !== '127.0.0.1') {
    throw new Error('ERRO: o daemon so escuta em 127.0.0.1 por seguranca.');
  }

  const token = loadOrCreateToken();
  let boundPort = configuredPort;

  const server = http.createServer(async (req, res) => {
    const method = req.method || 'GET';
    const urlPath = (req.url || '/').split('?')[0];

    if (!isAllowedHost(req, boundPort)) {
      sendJson(res, 403, { ok: false, error: 'host nao permitido' });
      return;
    }

    if (method === 'GET' && (urlPath === '/' || urlPath === '/ui')) {
      try {
        const html = fs.readFileSync(monitorFile, 'utf8');
        res.writeHead(200, {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
          'Content-Security-Policy': "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'"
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

    if (method === 'GET' && urlPath === '/events') {
      sendJson(res, 200, {
        ok: true,
        version: VERSION,
        busyProjects: getBusyProjects(),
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
      let loaded;
      try {
        loaded = loadConfig();
      } catch (err) {
        sendJson(res, 500, { ok: false, error: `erro ao ler allowed-projects.json: ${err.message}` });
        return;
      }
      const { cfg: freshCfg, projects } = loaded;
      const agyBin = resolveAgyBinary(freshCfg, localAppData);
      sendJson(res, 200, {
        ok: true,
        version: VERSION,
        projects: [...projects.keys()].sort(),
        busyProjects: getBusyProjects(),
        agyBinary: agyBin
      });
      return;
    }

    if (method === 'POST' && urlPath === '/shutdown') {
      sendJson(res, 200, { ok: true, summary: 'encerrando' });
      log('shutdown solicitado; encerrando');
      setTimeout(() => {
        try { fs.unlinkSync(pidFile); } catch {}
        if (typeof server.closeIdleConnections === 'function') server.closeIdleConnections();
        server.close(() => {
          if (exitOnShutdown) process.exit(0);
        });
        if (exitOnShutdown) {
          setTimeout(() => process.exit(0), 1500).unref();
        }
      }, 80);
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

    let loaded;
    try {
      loaded = loadConfig();
    } catch (err) {
      sendJson(res, 500, { ok: false, error: `erro ao ler allowed-projects.json: ${err.message}` });
      return;
    }
    const { cfg: freshCfg, projects } = loaded;
    const projectId = String(data.project || '').trim();
    const branch = String(data.branch || '').trim();
    const model = data.model ? String(data.model).trim() : null;
    const prompt = data.prompt;

    const project = projects.get(projectId);
    if (!project) {
      sendJson(res, 404, { ok: false, error: `projeto fora da allowlist: ${projectId}` });
      return;
    }
    if (!isValidBranchName(branch)) {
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

    const lockKey = canonicalRepoPath(project.path);
    if (busyPaths.has(lockKey)) {
      sendJson(res, 409, { ok: false, error: `projeto ocupado com outro despacho em andamento: ${projectId}` });
      return;
    }

    busyPaths.set(lockKey, projectId);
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
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: 'diretorio nao encontrado', durationMs: Date.now() - startedAt });
        sendJson(res, 500, { ok: false, error: `diretorio nao encontrado: ${repoPath}` });
        return;
      }

      const gitCheck = await runCommand('git', ['rev-parse', '--git-dir'], { cwd: repoPath });
      if (gitCheck.code !== 0) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: 'diretorio nao e um repo git', durationMs: Date.now() - startedAt });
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

      const agyBin = resolveAgyBinary(freshCfg, localAppData);
      if (/\.(cmd|bat)$/i.test(agyBin)) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: 'agyPath aponta para .cmd/.bat', durationMs: Date.now() - startedAt });
        sendJson(res, 500, { ok: false, error: 'agyPath deve apontar para o executavel agy.exe (Node 22+ bloqueia .cmd/.bat sem shell)' });
        return;
      }

      const agyArgs = [];
      const agyMode = String(freshCfg.agyMode || 'accept-edits').trim();
      if (agyMode) {
        if (!SAFE_CLI_ARG.test(agyMode) || /dangerously/i.test(agyMode)) {
          recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: `agyMode invalido na configuracao: ${agyMode}`, durationMs: Date.now() - startedAt });
          sendJson(res, 400, { ok: false, error: `agyMode invalido na configuracao: ${agyMode}` });
          return;
        }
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
      if (!/^--?[A-Za-z0-9-]+$/.test(promptFlag) || /dangerously/i.test(promptFlag)) {
        recordActivity({ id: evtId, project: projectId, branch, model, status: 'error', promptPreview: prompt, error: `agyPromptFlag invalido na configuracao: ${promptFlag}`, durationMs: Date.now() - startedAt });
        sendJson(res, 400, { ok: false, error: `agyPromptFlag invalido na configuracao: ${promptFlag}` });
        return;
      }
      const safePrompt = prompt.startsWith('-') ? `\n${prompt}` : prompt;
      agyArgs.push(promptFlag, safePrompt);

      const timeoutSec = Math.max(30, Number(freshCfg.agyTimeoutSeconds) || 900);
      log(`dispatch ${projectId}@${branch} model=${model || 'padrao'} bin=${agyBin}`);
      const agyRes = await runAgy(agyBin, agyArgs, { cwd: repoPath, timeoutMs: timeoutSec * 1000 });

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
      busyPaths.delete(lockKey);
    }
  });

  function listen() {
    return new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(configuredPort, host, () => {
        server.removeListener('error', reject);
        const addr = server.address();
        if (addr && typeof addr === 'object') {
          boundPort = addr.port;
        }
        fs.writeFileSync(pidFile, String(process.pid), 'utf8');
        const { projects } = loadConfig();
        log(`bridge-daemon ${VERSION} ativo em http://${host}:${boundPort} (somente loopback)`);
        log(`token em ${tokenFile} (nao compartilhe o conteudo)`);
        log(`projetos autorizados: ${[...projects.keys()].sort().join(', ')}`);
        resolve({ server, host, port: boundPort, token, baseDir, pidFile, tokenFile });
      });
    });
  }

  return { server, listen, token, baseDir, pidFile, tokenFile };
}

function startServer() {
  try {
    const daemon = createDaemonServer({ exitOnShutdown: true });
    daemon.listen().catch((err) => {
      console.error(`ERRO ao iniciar bridge-daemon: ${err.message}`);
      process.exit(1);
    });
  } catch (err) {
    console.error(err.message);
    process.exit(2);
  }
}

if (require.main === module) {
  startServer();
}

module.exports = {
  VERSION,
  createDaemonServer,
  scrubText,
  isValidBranchName,
  isAllowedHost,
  isAuthorized,
  canonicalRepoPath,
  resolveAgyBinary,
  runCommand
};
