const fs = require('fs');
const src = fs.readFileSync(require.resolve('../../index.js'), 'utf8');
test('no callable throws a prefixed plain Error', () => {
  expect(src).not.toMatch(/new Error\(['"`](unauthenticated|permission-denied|not-found|missing-parameter|configuration-error):/);
});
test('secrets are not read from process.env', () => {
  expect(src).not.toMatch(/process\.env\.(SENDGRID_API_KEY|TELEGRAM_BOT_TOKEN|TELEGRAM_CHAT_ID)/);
});
test('the Telegram chat id is not logged', () => {
  expect(src).not.toMatch(/chatId:/);
});

test('index.js loads with no secrets in the environment and exports the ten functions', () => {
  // Run in a child process: Jest cannot load firebase-admin's ESM dependencies.
  const { execFileSync } = require('child_process');
  const path = require('path');
  const env = { ...process.env };
  delete env.SENDGRID_API_KEY;
  delete env.TELEGRAM_BOT_TOKEN;
  delete env.TELEGRAM_CHAT_ID;
  const out = execFileSync(
    process.execPath,
    ['-e', "console.log(JSON.stringify(Object.keys(require('./index.js')).sort()))"],
    { cwd: path.join(__dirname, '..', '..'), env, timeout: 20000, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }
  );
  expect(JSON.parse(out)).toEqual([
    'createAccount', 'healthCheck', 'mergeAccount', 'migrateAccountsToUidKeys',
    'scheduledPayInterest', 'scheduledSendStatements', 'sendStatements',
    'sendTelegramNotification', 'setupAdmin', 'updateSessionInfo',
  ]);
}, 25000);

test('the Telegram errors are not prefixed plain Errors', () => {
  expect(src).not.toMatch(/new Error\(['"`](telegram-error|telegram-send-failed):/);
});

test('sendTelegramNotification never logs a whole error object', () => {
  const start = src.indexOf('exports.sendTelegramNotification');
  const next = src.indexOf('\nexports.', start + 1);
  const body = src.slice(start, next === -1 ? undefined : next);
  expect(body).not.toMatch(/console\.(error|log)\([^)]*,\s*error\s*\)/);
});
