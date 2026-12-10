'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const {
  createDaemonServer,
  scrubText,
  isValidBranchName,
  runCommand
} = require('./bridge-daemon.js');

function makeTempDir(prefix = 'arpejo-test-') {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function initGitRepo(repoPath) {
  fs.mkdirSync(repoPath, { recursive: true });
  execFileSync('git', ['init', '-b', 'main'], { cwd: repoPath, stdio: 'ignore' });
  execFileSync('git', ['config', 'user.email', 'test@arpejo.local'], { cwd: repoPath, stdio: 'ignore' });
  execFileSync('git', ['config', 'user.name', 'Arpejo Test'], { cwd: repoPath, stdio: 'ignore' });
  fs.writeFileSync(path.join(repoPath, 'README.md'), '# test\n', 'utf8');
  execFileSync('git', ['add', '.'], { cwd: repoPath, stdio: 'ignore' });
  execFileSync('git', ['commit', '-m', 'init'], { cwd: repoPath, stdio: 'ignore' });
}

function requestJson(port, method, urlPath, { token, body, headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const payload = body !== undefined ? JSON.stringify(body) : null;
    const reqHeaders = {
      Host: `127.0.0.1:${port}`,
      ...headers
    };
    if (token !== undefined) {
      reqHeaders.Authorization = `Bearer ${token}`;
    }
    if (payload !== null) {
      reqHeaders['Content-Type'] = 'application/json; charset=utf-8';
      reqHeaders['Content-Length'] = Buffer.byteLength(payload);
    }
    const req = http.request(
      { hostname: '127.0.0.1', port, method, path: urlPath, headers: reqHeaders },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          let json = null;
          try { json = JSON.parse(text); } catch {}
          resolve({ status: res.statusCode, headers: res.headers, text, json });
        });
      }
    );
    req.on('error', reject);
    if (payload !== null) req.write(payload);
    req.end();
  });
}

test('isValidBranchName bloqueia main, master, HEAD (case-insensitive) e formatos perigosos', () => {
  for (const bad of ['main', 'MAIN', 'Main', 'master', 'MASTER', 'HEAD', 'head', '', '-flag', '/abs', 'a..b', 'a//b', 'foo/', 'foo.', 'foo.lock']) {
    assert.equal(isValidBranchName(bad), false, `esperava rejeitar: ${bad}`);
  }
  for (const ok of ['feat/arpejo-work', 'fix/bug-123', 'test/daemon_probe']) {
    assert.equal(isValidBranchName(ok), true, `esperava aceitar: ${ok}`);
  }
});

test('scrubText mascara tokens Bearer, chaves privadas, tokens GitHub/API e credenciais em URL', () => {
  const input = [
    'Authorization: Bearer abcdef123456',
    'ghp_1234567890abcdefghij123456',
    'https://user:supersecret@example.com/repo.git',
    '-----BEGIN OPENSSH PRIVATE KEY-----\nSECRET\n-----END OPENSSH PRIVATE KEY-----'
  ].join(' | ');
  const out = scrubText(input, 1000);
  assert.doesNotMatch(out, /abcdef123456/);
  assert.doesNotMatch(out, /ghp_1234567890/);
  assert.doesNotMatch(out, /supersecret/);
  assert.doesNotMatch(out, /SECRET/);
});

test('daemon rejeita host fora de loopback, exige token valido e regenera token.txt vazio', async (t) => {
  const tmp = makeTempDir();
  t.after(() => fs.rmSync(tmp, { recursive: true, force: true }));

  const baseDir = path.join(tmp, 'state');
  fs.mkdirSync(baseDir, { recursive: true });
  // Simula token.txt vazio/corrompido antes de subir o daemon
  fs.writeFileSync(path.join(baseDir, 'token.txt'), '   \n', 'utf8');

  const configFile = path.join(tmp, 'allowed-projects.json');
  // Grava com BOM UTF-8 para validar tolerancia a BOM
  const cfg = {
    listen: '127.0.0.1',
    port: 0,
    allowedModels: ['gemini-4-neon-high'],
    projects: []
  };
  fs.writeFileSync(configFile, `\uFEFF${JSON.stringify(cfg)}`, 'utf8');

  const daemon = createDaemonServer({
    baseDir,
    configFile,
    exitOnShutdown: false,
    silentLogs: true
  });
  const started = await daemon.listen();
  t.after(() => new Promise((r) => started.server.close(r)));

  assert.match(started.token, /^[a-f0-9]{64}$/i);

  // Sem token -> 401
  const noAuth = await requestJson(started.port, 'GET', '/health');
  assert.equal(noAuth.status, 401);

  // Token vazio -> 401
  const emptyAuth = await requestJson(started.port, 'GET', '/health', { token: '' });
  assert.equal(emptyAuth.status, 401);

  // Host header malicioso -> 403
  const badHost = await requestJson(started.port, 'GET', '/health', {
    token: started.token,
    headers: { Host: 'evil.example.com' }
  });
  assert.equal(badHost.status, 403);

  // Token valido -> 200
  const ok = await requestJson(started.port, 'GET', '/health', { token: started.token });
  assert.equal(ok.status, 200);
  assert.equal(ok.json.ok, true);

  // Config corrompida em runtime nao derruba o processo -> 500 controlado
  fs.writeFileSync(configFile, '{ json invalido', 'utf8');
  const broken = await requestJson(started.port, 'GET', '/health', { token: started.token });
  assert.equal(broken.status, 500);
  assert.equal(broken.json.ok, false);
});

test('POST /activity sanitiza exitCode nao numerico e mascara segredos', async (t) => {
  const tmp = makeTempDir();
  t.after(() => fs.rmSync(tmp, { recursive: true, force: true }));

  const configFile = path.join(tmp, 'allowed-projects.json');
  fs.writeFileSync(configFile, JSON.stringify({ listen: '127.0.0.1', port: 0, allowedModels: [], projects: [] }), 'utf8');

  const daemon = createDaemonServer({
    baseDir: path.join(tmp, 'state'),
    configFile,
    exitOnShutdown: false,
    silentLogs: true
  });
  const started = await daemon.listen();
  t.after(() => new Promise((r) => started.server.close(r)));

  const post = await requestJson(started.port, 'POST', '/activity', {
    token: started.token,
    body: {
      project: 'demo',
      exitCode: '<img src=x onerror=alert(1)>',
      promptPreview: 'Bearer secreto999'
    }
  });
  assert.equal(post.status, 200);

  const eventsRes = await requestJson(started.port, 'GET', '/events', { token: started.token });
  assert.equal(eventsRes.status, 200);
  assert.equal(eventsRes.json.events[0].exitCode, null);
  assert.doesNotMatch(eventsRes.json.events[0].promptPreview, /secreto999/);
});

test('POST /dispatch valida UTF-8, bloqueia MAIN, protege prompt com "-" e serializa lock por caminho canonico', async (t) => {
  const tmp = makeTempDir();
  t.after(() => fs.rmSync(tmp, { recursive: true, force: true }));

  const repoPath = path.join(tmp, 'Área de Trabalho', 'projeto-ação');
  initGitRepo(repoPath);

  const configFile = path.join(tmp, 'allowed-projects.json');
  fs.writeFileSync(
    configFile,
    JSON.stringify({
      listen: '127.0.0.1',
      port: 0,
      agyPath: 'agy',
      allowedModels: ['gemini-4-neon-high'],
      projects: [
        { id: 'proj-a', path: repoPath, defaultBranch: 'feat/work' },
        { id: 'proj-alias', path: path.join(repoPath, '.'), defaultBranch: 'feat/work' }
      ]
    }),
    'utf8'
  );

  let releaseFirst;
  let capturedArgs = null;
  const firstHold = new Promise((r) => { releaseFirst = r; });
  let callCount = 0;

  const daemon = createDaemonServer({
    baseDir: path.join(tmp, 'state'),
    configFile,
    exitOnShutdown: false,
    silentLogs: true,
    runAgy: async (_bin, args, { cwd }) => {
      callCount += 1;
      capturedArgs = args;
      if (callCount === 1) {
        await firstHold;
        fs.writeFileSync(path.join(cwd, 'ação-teste.txt'), 'ok\n', 'utf8');
      }
      return { code: 0, stdout: 'feito', stderr: '' };
    }
  });
  const started = await daemon.listen();
  t.after(() => new Promise((r) => started.server.close(r)));

  // Bloqueia MAIN (case-insensitive)
  const badBranch = await requestJson(started.port, 'POST', '/dispatch', {
    token: started.token,
    body: { project: 'proj-a', branch: 'MAIN', model: 'gemini-4-neon-high', prompt: 'teste' }
  });
  assert.equal(badBranch.status, 400);

  // Dispara primeiro despacho com prompt iniciando em "--"
  const p1 = requestJson(started.port, 'POST', '/dispatch', {
    token: started.token,
    body: {
      project: 'proj-a',
      branch: 'feat/teste-utf8',
      model: 'gemini-4-neon-high',
      prompt: '--dangerously-skip-permissions texto real'
    }
  });

  // Aguarda o primeiro despacho adquirir o lock
  await new Promise((r) => setTimeout(r, 150));

  // Segundo despacho usando ID diferente mas apontando para a mesma pasta canonica -> 409
  const p2 = await requestJson(started.port, 'POST', '/dispatch', {
    token: started.token,
    body: {
      project: 'proj-alias',
      branch: 'feat/outra',
      model: 'gemini-4-neon-high',
      prompt: 'concorrente'
    }
  });
  assert.equal(p2.status, 409);

  releaseFirst();
  const r1 = await p1;
  assert.equal(r1.status, 200);
  assert.equal(r1.json.ok, true);
  assert.equal(r1.json.branch, 'feat/teste-utf8');
  // core.quotepath=false garante nome UTF-8 sem escape octal
  assert.ok(r1.json.changedFiles.includes('ação-teste.txt'), `changedFiles inesperado: ${JSON.stringify(r1.json.changedFiles)}`);
  // Prompt iniciando com "-" recebeu quebra de linha na frente para nao ser confundido com flag
  const promptArg = capturedArgs[capturedArgs.length - 1];
  assert.ok(promptArg.startsWith('\n--dangerously-skip-permissions'));
});

test('runCommand encerra processo em timeout e retorna codigo 124', async () => {
  const res = await runCommand(process.execPath, ['-e', 'setTimeout(() => {}, 10000)'], { timeoutMs: 200 });
  assert.equal(res.code, 124);
  assert.match(res.stderr, /timeout/i);
});

test('POST /shutdown fecha servidor mesmo com conexao keep-alive e remove daemon.pid', async (t) => {
  const tmp = makeTempDir();
  t.after(() => fs.rmSync(tmp, { recursive: true, force: true }));

  const configFile = path.join(tmp, 'allowed-projects.json');
  fs.writeFileSync(configFile, JSON.stringify({ listen: '127.0.0.1', port: 0, allowedModels: [], projects: [] }), 'utf8');

  const daemon = createDaemonServer({
    baseDir: path.join(tmp, 'state'),
    configFile,
    exitOnShutdown: false,
    silentLogs: true
  });
  const started = await daemon.listen();
  assert.equal(fs.existsSync(started.pidFile), true);

  const agent = new http.Agent({ keepAlive: true });
  t.after(() => agent.destroy());

  // Abre conexao keep-alive antes do shutdown
  await new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: '127.0.0.1',
        port: started.port,
        path: '/health',
        method: 'GET',
        agent,
        headers: { Authorization: `Bearer ${started.token}` }
      },
      (res) => {
        res.resume();
        res.on('end', resolve);
      }
    );
    req.on('error', reject);
    req.end();
  });

  const closed = new Promise((resolve) => started.server.once('close', resolve));
  const shut = await requestJson(started.port, 'POST', '/shutdown', { token: started.token });
  assert.equal(shut.status, 200);

  await Promise.race([
    closed,
    new Promise((_, reject) => setTimeout(() => reject(new Error('shutdown travou com keep-alive')), 2000))
  ]);
  assert.equal(fs.existsSync(started.pidFile), false);
});
