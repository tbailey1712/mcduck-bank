'use strict';
// Starts the Auth, Firestore and Functions emulators (project demo-mcduck) under the same isolation as
// server/functions/test/e2e/run.js, seeds them, runs a command, stops them, and scans their log.
//
// Reused from run.js (required, not copied): isolatedEnv, exitCode, FORBIDDEN.
// Mirrored from run.js, because it does not export it: loginVisible (the `firebase login:list` pre-check).
// Nothing here prints an account name, a path's contents or a token.
const fs = require('node:fs');
const os = require('node:os');
const net = require('node:net');
const path = require('node:path');
const { spawn, execFileSync } = require('node:child_process');

const E2E_DIR = path.join(__dirname, '..', '..', 'server', 'functions', 'test', 'e2e');
const SERVER_DIR = path.join(__dirname, '..', '..', 'server');
const { isolatedEnv, exitCode, FORBIDDEN } = require(path.join(E2E_DIR, 'run.js'));

const PORTS = { auth: 9099, firestore: 8181, functions: 5001 };
const HOSTS = {
  FIREBASE_AUTH_EMULATOR_HOST: `127.0.0.1:${PORTS.auth}`,
  FIRESTORE_EMULATOR_HOST: `127.0.0.1:${PORTS.firestore}`,
  FUNCTIONS_EMULATOR_HOST: `127.0.0.1:${PORTS.functions}`,
};

const say = (m) => console.error(`[with-emulators] ${m}`);

function portBusy(port) {
  const tryHost = (host) => new Promise((resolve) => {
    const s = net.connect({ port, host });
    s.once('connect', () => { s.destroy(); resolve(true); });
    s.once('error', () => resolve(false));
  });
  return Promise.all([tryHost('127.0.0.1'), tryHost('::1')]).then((r) => r.some(Boolean));
}

// Mirrors run.js: true when firebase-tools sees a signed-in account.
function loginVisible(env, onChild) {
  return new Promise((resolve) => {
    const probe = spawn('firebase', ['login:list'], { cwd: SERVER_DIR, env, stdio: ['ignore', 'pipe', 'pipe'] });
    onChild(probe);
    let text = '';
    probe.stdout.on('data', (c) => { text += c; });
    probe.stderr.on('data', (c) => { text += c; });
    probe.on('error', () => resolve(true));
    probe.on('close', (code) => resolve(code !== 0 || !/No authorized accounts/.test(text)));
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function run(cmd, args, opts) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, opts);
    opts.onChild?.(child);
    child.on('error', () => resolve({ code: 1, signal: null }));
    child.on('close', (code, signal) => resolve({ code, signal }));
  });
}

async function main() {
  const command = process.argv.slice(2);
  if (command.length === 0) { say('usage: with-emulators.sh <command...>'); return 2; }

  const busy = [];
  for (const [name, port] of Object.entries(PORTS)) if (await portBusy(port)) busy.push(`${name} ${port}`); // eslint-disable-line no-await-in-loop
  if (busy.length) {
    say(`REFUSING TO START: port(s) already in use: ${busy.join(', ')}. Other emulators are probably running `
      + '(another agent or a terminal). Nothing was started and nothing was stopped.');
    return 1;
  }

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mcduck-ios-emu-'));
  let signal = null;
  let current = null; // the foreground child (login probe, seed, command)
  let emulators = null; // the emulator process group we started
  for (const name of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(name, () => { signal = signal || name; if (current) current.kill(name); });
  }
  const cleanup = () => fs.rmSync(dir, { recursive: true, force: true });
  let env;
  try { env = isolatedEnv(dir); } catch (err) { cleanup(); throw err; }

  // Every process below the firebase process we started (the Firestore emulator's Java runs in a group of its own).
  const descendants = (root) => {
    const rows = execFileSync('ps', ['-axo', 'pid=,ppid=']).toString().trim().split('\n')
      .map((l) => l.trim().split(/\s+/).map(Number));
    const found = new Set([root]);
    let grew = true;
    while (grew) {
      grew = false;
      for (const [pid, ppid] of rows) if (found.has(ppid) && !found.has(pid)) { found.add(pid); grew = true; }
    }
    return [...found];
  };
  const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };

  let known = []; // emulator processes seen while they ran, in case the parent dies first
  const stopEmulators = async () => {
    if (!emulators) return;
    const pid = emulators.pid;
    let family = [pid];
    try { family = descendants(pid); } catch { /* keep the root only */ }
    family = [...new Set([...family, ...known])];
    const gone = emulators.exitCode !== null || emulators.signalCode !== null;
    if (!gone) {
      const exited = new Promise((r) => emulators.once('close', r));
      try { process.kill(pid, 'SIGINT'); } catch { /* already gone */ }
      await Promise.race([exited, sleep(30000)]);
    }
    const until = Date.now() + 10000;
    while (family.some(alive) && Date.now() < until) await sleep(200); // eslint-disable-line no-await-in-loop
    for (const p of family) if (alive(p)) { try { process.kill(p, 'SIGKILL'); } catch { /* gone */ } }
    emulators = null;
  };

  let result = 1;
  try {
    const visible = await loginVisible(env, (c) => { current = c; });
    if (signal) return exitCode(0, signal);
    if (visible) {
      say('stopped: firebase-tools can still see a login with the isolated config. Nothing was started.');
      return 1;
    }
    current = null;
    if (signal) return exitCode(0, signal);
    require(path.join(E2E_DIR, 'prepare-secret')); // eslint-disable-line global-require, import/no-dynamic-require

    const emuEnv = { ...env, ...HOSTS, TEST_RUNNER_REQUIRE_EMULATORS: '1' };
    emulators = spawn('firebase', [
      'emulators:start', '--only', 'auth,firestore,functions', '--project', 'demo-mcduck',
    ], { cwd: SERVER_DIR, env: emuEnv, detached: true, stdio: ['ignore', 'pipe', 'pipe'] });
    const logOut = (chunk) => fs.appendFileSync(env.E2E_LOG, chunk);
    emulators.stdout.on('data', logOut);
    emulators.stderr.on('data', logOut);
    let died = false;
    emulators.on('exit', () => { died = true; });

    const until = Date.now() + 240000;
    while (!/All emulators ready/.test(fs.readFileSync(env.E2E_LOG, 'utf8'))) {
      if (died || signal || Date.now() > until) {
        say(died ? 'the emulators exited before they were ready (log: below)' : signal ? 'interrupted' : 'timed out waiting for the emulators');
        if (died) say(fs.readFileSync(env.E2E_LOG, 'utf8').split('\n').slice(-30).join('\n'));
        return signal ? exitCode(0, signal) : 1;
      }
      try { known = descendants(emulators.pid); } catch { /* ignore */ }
      await sleep(250); // eslint-disable-line no-await-in-loop
    }
    say('emulators ready; seeding');

    const childEnv = { ...emuEnv, GCLOUD_PROJECT: 'demo-mcduck' };
    const seed = await run(process.execPath, [path.join(E2E_DIR, 'seed-app.js')], {
      cwd: SERVER_DIR, env: childEnv, stdio: 'inherit', onChild: (c) => { current = c; },
    });
    current = null;
    if (seed.code !== 0 || signal) {
      say(signal ? 'interrupted' : 'the seed failed; the command was not run');
      return signal ? exitCode(0, signal) : 1;
    }

    const cmd = await run(command[0], command.slice(1), {
      env: childEnv, stdio: 'inherit', onChild: (c) => { current = c; },
    });
    current = null;
    result = exitCode(cmd.code, signal || cmd.signal);
  } finally {
    await stopEmulators();
    let contact = null;
    try {
      const log = fs.readFileSync(env.E2E_LOG, 'utf8');
      contact = FORBIDDEN.find((re) => re.test(log)) || null;
    } catch { /* no log */ }
    if (process.env.WITH_EMULATORS_KEEP_LOG) fs.copyFileSync(env.E2E_LOG, process.env.WITH_EMULATORS_KEEP_LOG);
    cleanup();
    if (contact) { say(`FAILED: the emulator reported contact with a real service (${contact.source}).`); result = 1; }
  }
  return result;
}

main().then((code) => process.exit(code), (err) => { console.error(`[with-emulators] ${err.message}`); process.exit(1); });
