const { assertSucceeds, assertFails } = require('@firebase/rules-unit-testing');
const { setLogLevel, serverTimestamp, addDoc, collection, doc, updateDoc } = require('firebase/firestore');
const { rulesEnv, seed } = require('./helpers');

setLogLevel('error');

let env;

const valid = (uid) => ({
  user_id: uid,
  user_email: `${uid}@example.com`,
  user_name: uid,
  amount: 20,
  description: 'test',
  status: 'pending',
  created_at: serverTimestamp(),
  updated_at: serverTimestamp(),
  created_by: uid,
});

const cancel = () => ({
  status: 'cancelled',
  cancelled_at: serverTimestamp(),
  cancelled_by: 'alice',
  updated_at: serverTimestamp(),
});

beforeAll(async () => {
  env = await rulesEnv();
});

afterAll(async () => {
  await env.cleanup();
});

beforeEach(async () => {
  await env.clearFirestore();
  await seed(env, {
    'accounts/alice': { displayName: 'Alice' },
    'accounts/bob': { displayName: 'Bob' },
    'withdrawal_tasks/t1': { ...plain(valid('alice')) },
    'withdrawal_tasks/t2': { ...plain(valid('alice')), status: 'approved' },
  });
});

// seeded docs are written with rules disabled; swap sentinels for real dates
function plain(data) {
  return { ...data, created_at: new Date(), updated_at: new Date() };
}

const dbFor = (uid, token) => env.authenticatedContext(uid, token).firestore();
const alice = () => dbFor('alice');
const bob = () => dbFor('bob');
const mallory = () => dbFor('mallory');
const admin = () => dbFor('admin', { administrator: true });

const create = (db, data) => addDoc(collection(db, 'withdrawal_tasks'), data);
const update = (db, id, data) => updateDoc(doc(db, 'withdrawal_tasks', id), data);
const createSucceeds = (who, data) => () => assertSucceeds(create(who(), data));
const createFails = (who, data) => () => assertFails(create(who(), data));
const updateSucceeds = (who, id, data) => () => assertSucceeds(update(who(), id, data));
const updateFails = (who, id, data) => () => assertFails(update(who(), id, data));

describe('withdrawal_tasks create', () => {
  test('owner with an account can create a valid request', createSucceeds(alice, valid('alice')));
  test('denied: no account document', createFails(mallory, valid('mallory')));
  test('denied: user_id is someone else', createFails(alice, { ...valid('alice'), user_id: 'bob' }));
  test('denied: created_by is someone else', createFails(alice, { ...valid('alice'), created_by: 'bob' }));
  test('denied: status approved', createFails(alice, { ...valid('alice'), status: 'approved' }));
  test('denied: amount is a string', createFails(alice, { ...valid('alice'), amount: '20' }));
  test('denied: amount zero', createFails(alice, { ...valid('alice'), amount: 0 }));
  test('denied: amount negative', createFails(alice, { ...valid('alice'), amount: -5 }));
  test('denied: amount over 1,000,000', createFails(alice, { ...valid('alice'), amount: 1000001 }));
  test('denied: extra key', createFails(alice, { ...valid('alice'), transaction_id: 'x' }));
  test('admin can create for any user', createSucceeds(admin, { ...valid('alice'), created_by: 'admin' }));
});

describe('withdrawal_tasks update by owner', () => {
  test('owner can cancel a pending request', updateSucceeds(alice, 't1', cancel()));
  test('denied: change amount', updateFails(alice, 't1', { amount: 5 }));
  test('denied: cancel and change amount', updateFails(alice, 't1', { ...cancel(), amount: 5 }));
  test('denied: set status approved', updateFails(alice, 't1', { status: 'approved' }));
  test('denied: change user_id', updateFails(alice, 't1', { user_id: 'bob' }));
  test('denied: cancelled_by someone else', updateFails(alice, 't1', { ...cancel(), cancelled_by: 'bob' }));
  test('denied: cancel an approved request', updateFails(alice, 't2', cancel()));
  test('denied: another user cancels', updateFails(bob, 't1', { ...cancel(), cancelled_by: 'bob' }));
  test('admin can still approve', updateSucceeds(admin, 't1', { status: 'approved' }));
});
