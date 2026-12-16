'use strict';
// Runs the e2e suite inside the emulators with no real login and no real credentials.
//
// firebase-tools hands the functions emulator the developer's own login (as a refresh
// token written to a file) unless it finds none. So the whole run gets an empty config
// directory, a credentials path that does not exist, and no token variable. It stops
// before starting the emulators if a login is still visible, and stops the run if the
// emulator reports any contact with a real Google service. Nothing here prints an
// account name, a path's contents or a token.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');

const FUNCTIONS_DIR = path.join(__dirname, '..', '..');
const SERVER_DIR = path.join(FUNCTIONS_DIR, '..');
const FORBIDDEN = [
  /Google API requested/, /External network resource requested/, /Application Default Credentials detected/,
];

function isolatedEnv(dir) {
  const env = { ...process.env };
  delete env.FIREBASE_TOKEN;
  delete env.K_CONFIGURATION; // set, it would turn emulator mode off and let real email be tried
  delete env.GOOGLE_CLOUD_PROJECT;
  delete env.GCLOUD_PROJECT;
  env.XDG_CONFIG_HOME = path.join(dir, 'config');
  env.CLOUDSDK_CONFIG = path.join(dir, 'gcloud');
  env.GOOGLE_APPLICATION_CREDENTIALS = path.join(dir, 'no-such-credentials.json');
  env.E2E_ISOLATED = '1';
  env.E2E_LOG = path.join(dir, 'emulator.log');
  fs.mkdirSync(env.XDG_CONFIG_HOME);
  fs.mkdirSync(env.CLOUDSDK_CONFIG);
  fs.writeFileSync(env.E2E_LOG, '');
  return env;
}

// True when firebase-tools sees a signed-in account. Output is never shown.
function loginVisible(env) {
  const res = spawnSync('firebase', ['login:list'], { cwd: SERVER_DIR, env, encoding: 'utf8' });
  return res.status !== 0 || !/No authorized accounts/.test(String(res.stdout) + String(res.stderr));
}

function main() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mcduck-e2e-'));
  const cleanup = () => fs.rmSync(dir, { recursive: true, force: true });
  let env;
  try { env = isolatedEnv(dir); } catch (err) { cleanup(); throw err; }

  if (loginVisible(env)) {
    cleanup();
    console.error('e2e stopped: firebase-tools can still see a login with the isolated config. Nothing was started.');
    process.exit(1);
  }
  require('./prepare-secret'); // eslint-disable-line global-require

  const child = spawn('firebase', [
    'emulators:exec', '--only', 'auth,firestore,functions', '--project', 'demo-mcduck',
    'npm --prefix functions run e2e',
  ], { cwd: SERVER_DIR, env, stdio: ['inherit', 'pipe', 'pipe'] });
  const forward = (stream, out) => stream.on('data', (chunk) => {
    out.write(chunk);
    fs.appendFileSync(env.E2E_LOG, chunk);
  });
  forward(child.stdout, process.stdout);
  forward(child.stderr, process.stderr);
  // An interrupt stops the emulators first and removes the temporary directory last.
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal));
  child.on('close', (code) => {
    const contact = FORBIDDEN.find((re) => re.test(fs.readFileSync(env.E2E_LOG, 'utf8')));
    cleanup();
    if (contact) {
      console.error(`e2e FAILED: the emulator reported contact with a real service (${contact.source}).`);
      process.exit(1);
    }
    process.exit(code === null ? 1 : code);
  });
  child.on('error', (err) => { cleanup(); console.error(`e2e could not start: ${err.code}`); process.exit(1); });
}

if (require.main === module) main();

module.exports = { isolatedEnv, FORBIDDEN };
