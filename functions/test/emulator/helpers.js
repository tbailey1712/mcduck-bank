const fs = require('fs');
const path = require('path');
const { initializeTestEnvironment } = require('@firebase/rules-unit-testing');
const { initializeApp, getApps, getApp } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');

const PROJECT_ID = 'demo-mcduck';

function emulatorHostPort() {
  const hostEnv = process.env.FIRESTORE_EMULATOR_HOST;
  if (!hostEnv) {
    throw new Error('FIRESTORE_EMULATOR_HOST is not set; refusing to run outside the Firestore emulator');
  }
  const idx = hostEnv.lastIndexOf(':');
  return { host: hostEnv.slice(0, idx), port: Number(hostEnv.slice(idx + 1)) };
}

async function rulesEnv() {
  const { host, port } = emulatorHostPort();
  return initializeTestEnvironment({
    projectId: PROJECT_ID,
    firestore: {
      host,
      port,
      rules: fs.readFileSync(path.join(__dirname, '../../../firestore.rules'), 'utf8'),
    },
  });
}

// docs: { 'collection/id': { ...data } }; written with rules disabled
async function seed(env, docs) {
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    for (const [docPath, data] of Object.entries(docs)) {
      await db.doc(docPath).set(data);
    }
  });
}

// Admin SDK Firestore, emulator only
function adminDb() {
  emulatorHostPort();
  const name = 'emulator-admin';
  const app = getApps().find((a) => a.name === name) || initializeApp({ projectId: PROJECT_ID }, name);
  return getFirestore(app);
}

module.exports = { rulesEnv, seed, adminDb, PROJECT_ID };
