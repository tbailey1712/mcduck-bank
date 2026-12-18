'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { Timestamp } = require('firebase-admin/firestore');
const { requireManager, requireKey, requireId } = require('./caller');
const { runOperation } = require('./operation');
const { writeAudit } = require('./audit');
const { isValidBusinessDate, businessDateOf } = require('./dates');
const { notify, strip } = require('./handlers');
const { logFailure } = require('./errors');
const { bankRef, settingsRef, rateChangesCol } = require('./paths');

// Rates are worked out in whole hundredths of a percent ("bp"), never in floats,
// and stored as bp / 100 (the nearest double to the two-decimal figure).

const BENCHMARK_URL = 'https://markets.newyorkfed.org/api/rates/unsecured/effr/last/1.json';
const FETCH_LIMIT_MS = 10000;
const MAX_FIGURE_AGE_DAYS = 10;
const MAX_BENCHMARK_BP = 2500;
const MAX_PREMIUM_BP = 2000;
const CHECK_ACTOR = 'system:rate_check';

// A number with at most two decimals as whole hundredths, otherwise null.
function toBp(value) {
  if (typeof value !== 'number' || !Number.isFinite(value)) return null;
  const scaled = value * 100;
  const bp = Math.round(scaled);
  return Math.abs(scaled - bp) > 1e-9 ? null : bp;
}

const pct = (bp) => (bp / 100).toFixed(2);

function benchmarkError(code, message) {
  return Object.assign(new Error(message), { code });
}

// The effective federal funds rate from the New York Fed, as a percent with at most
// two decimals. Rejects with code benchmark-unavailable or benchmark-invalid.
async function fetchBenchmark(fetch, now, timeoutMs = FETCH_LIMIT_MS) {
  const abort = new AbortController();
  let timer;
  const timeout = new Promise((resolve, reject) => {
    timer = setTimeout(() => {
      abort.abort();
      reject(benchmarkError('benchmark-unavailable', `no complete reply within ${timeoutMs} ms`));
    }, timeoutMs);
  });
  // The limit covers the reply and its body.
  const work = (async () => {
    const res = await fetch(BENCHMARK_URL, { signal: abort.signal });
    if (!res || !res.ok) throw benchmarkError('benchmark-unavailable', `status ${res && res.status}`);
    return res.json();
  })();
  work.catch(() => {}); // if the limit wins, a later failure of the fetch is not unhandled
  let json;
  try {
    json = await Promise.race([work, timeout]);
  } catch (err) {
    const causeCode = err && err.cause && err.cause.code;
    throw benchmarkError('benchmark-unavailable', `${String((err && err.message) || '')}${causeCode ? ` (${causeCode})` : ''}`);
  } finally {
    clearTimeout(timer);
  }

  const invalid = (why) => benchmarkError('benchmark-invalid', why);
  const first = json && Array.isArray(json.refRates) ? json.refRates[0] : undefined;
  if (!first || typeof first !== 'object') throw invalid('no rate in the reply');
  if (first.type !== 'EFFR') throw invalid('not the effective federal funds rate');
  const bp = toBp(first.percentRate);
  if (bp === null || bp < 0 || bp > MAX_BENCHMARK_BP) throw invalid('the rate is not a percent from 0 to 25 with two decimals');
  const date = first.effectiveDate;
  if (!isValidBusinessDate(date, now)) throw invalid('the effective date is not a real date, or is in the future');
  const ageDays = (Date.parse(businessDateOf(now)) - Date.parse(date)) / 86400000;
  if (ageDays > MAX_FIGURE_AGE_DAYS) throw invalid('the figure is too old');
  return { percent: bp / 100, date };
}

const fetchBenchmarkPercent = async (...args) => (await fetchBenchmark(...args)).percent;

// What the bank document holds, as bp; a value that is unusable is null. Callers
// that depend on a value check it with requireRates, so settings that do not use
// the rates still work when the rates are broken.
function readBank(snap) {
  if (!snap.exists) throw new HttpsError('not-found', 'Bank not found.');
  const b = snap.data();
  const rateBp = toBp(b.interest_rate_annual_percent);
  const premiumBp = toBp(b.interest_premium_percent);
  const benchmarkBp = toBp(b.interest_benchmark_percent);
  return {
    rateBp: rateBp !== null && rateBp >= 0 ? rateBp : null,
    premiumBp,
    benchmarkBp: benchmarkBp !== null && benchmarkBp >= 0 ? benchmarkBp : null,
    allowNewUsers: b.allow_new_users,
  };
}

function requireRates(state, where) {
  if (state.rateBp === null || state.premiumBp === null) {
    console.error(`Rates: ${where} has an unusable rate or premium`);
    throw new HttpsError('failed-precondition', 'The interest settings of this bank are not valid.');
  }
}

// The newest Fed figure the rate check has read (bp and date), or null when none
// is stored or it is unusable. It is not the basis of the rate in force.
function readLatest(settingsSnap) {
  const s = settingsSnap.exists ? settingsSnap.data() : {};
  const bp = toBp(s.latest_benchmark_percent);
  const date = s.latest_benchmark_date;
  if (bp === null || bp < 0 || typeof date !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(date)) return null;
  return { bp, date };
}

// The stored figures of a proposal as bp, or null when any of them is unusable.
function parseChange(snap) {
  const c = snap.data();
  const out = {
    id: snap.id,
    status: c.status,
    benchmarkBp: toBp(c.benchmark_percent),
    premiumBp: toBp(c.premium_percent),
    proposedBp: toBp(c.proposed_rate_percent),
    currentBp: toBp(c.current_rate_percent),
  };
  if ([out.benchmarkBp, out.premiumBp, out.proposedBp, out.currentBp].includes(null) || out.proposedBp < 0 || out.benchmarkBp < 0) return null;
  return out;
}

function readChange(snap, where) {
  const out = parseChange(snap);
  if (!out) {
    console.error(`Rates: ${where} rate change ${snap.id} is malformed`);
    throw new HttpsError('internal', 'The server could not complete this request.');
  }
  return out;
}

// The bank, and the pending proposal if there is one, read before anything is
// written. The pointer on private/settings is written by every change to the
// pending proposal, so two simultaneous transactions cannot both create one.
async function readState(txn, db, bankId, where, withPending = true) {
  const [bankSnap, settingsSnap] = await txn.getAll(bankRef(db, bankId), settingsRef(db, bankId));
  const state = { ...readBank(bankSnap), pending: null, latest: readLatest(settingsSnap) };
  if (!withPending) return state;
  const pointer = settingsSnap.exists ? settingsSnap.data().pending_rate_change_id : null;
  if (typeof pointer === 'string' && pointer !== '') {
    const snap = await txn.get(rateChangesCol(db, bankId).doc(pointer));
    if (snap.exists && snap.data().status === 'pending') state.pending = readChange(snap, where);
  }
  return state;
}

const asPercents = (c) => ({
  benchmark_percent: c.benchmarkBp / 100, premium_percent: c.premiumBp / 100, proposed_rate_percent: c.proposedBp / 100,
});

// Decides what the new benchmark and premium mean, inside the caller's transaction:
// nothing when the rate and premium are already in force, the existing pending
// proposal when it is identical, otherwise a new one that supersedes the pending one.
function writeProposal(txn, ctx, bankId, actor, state, { benchmarkBp, premiumBp }) {
  const { db } = ctx;
  const { pending } = state;
  const at = Timestamp.fromDate(ctx.now());
  const proposedBp = Math.max(0, benchmarkBp + premiumBp);
  const setPointer = (id) => txn.set(settingsRef(db, bankId), { pending_rate_change_id: id }, { merge: true });
  const supersede = (supersededBy) => {
    txn.update(rateChangesCol(db, bankId).doc(pending.id), { status: 'superseded', decided_by: actor, decided_at: at });
    writeAudit(txn, db, bankId, {
      action: 'rate_change.supersede', actorUid: actor, refId: pending.id, details: { superseded_by: supersededBy },
    });
  };

  if (proposedBp === state.rateBp && premiumBp === state.premiumBp) {
    if (pending) { supersede(null); setPointer(null); }
    return { rateChangeId: null, message: null };
  }
  if (pending && pending.benchmarkBp === benchmarkBp && pending.premiumBp === premiumBp && pending.proposedBp === proposedBp) {
    return { rateChangeId: pending.id, message: null };
  }
  const ref = rateChangesCol(db, bankId).doc();
  const change = { benchmarkBp, premiumBp, proposedBp };
  if (pending) supersede(ref.id);
  txn.create(ref, {
    ...asPercents(change),
    current_rate_percent: state.rateBp / 100,
    status: 'pending',
    created_by: actor,
    created_at: at,
    decided_by: null,
    decided_at: null,
  });
  setPointer(ref.id);
  writeAudit(txn, db, bankId, {
    action: 'rate_change.propose', actorUid: actor, refId: ref.id, details: { ...asPercents(change), current_rate_percent: state.rateBp / 100 },
  });
  return {
    rateChangeId: ref.id,
    message: {
      to: 'managers',
      msg: {
        title: 'Rate change to approve',
        body: `${pct(state.rateBp)}% to ${pct(proposedBp)}%. Fed rate ${pct(benchmarkBp)}%, Fed funds premium ${pct(premiumBp)}%.`,
        data: { type: 'rate_change_proposed', rate_change_id: ref.id },
      },
    },
  };
}

// The monthly job for one bank. A Fed figure that cannot be read is a failed run,
// not a thrown error, so the managers are told. `messages` are for forEachBank to send.
async function runRateCheck(ctx, bankId) {
  const { db } = ctx;
  let benchmarkBp;
  let benchmarkDate;
  try {
    const read = await fetchBenchmark(ctx.fetch || fetch, ctx.now());
    benchmarkBp = toBp(read.percent);
    benchmarkDate = read.date;
  } catch (err) {
    logFailure(`Rate check: bank ${bankId}`, err);
    return {
      outcome: 'failed',
      failed: [{ code: String((err && err.code) || 'unknown') }],
      messages: [{
        to: 'managers',
        msg: {
          title: 'Rate check failed',
          body: 'The Fed rate could not be read, so no change was proposed.',
          data: { type: 'rate_check_failed' },
        },
      }],
    };
  }
  let decided;
  try {
    await db.runTransaction(async (txn) => {
      decided = null; // the work may run more than once
      const where = `bank ${bankId} rate check`;
      const state = await readState(txn, db, bankId, where);
      requireRates(state, where);
      // A premium waiting for approval is kept: the check only moves the benchmark.
      const premiumBp = state.pending ? state.pending.premiumBp : state.premiumBp;
      // A newer figure already stored beats the one just read.
      const stale = state.latest && state.latest.date > benchmarkDate;
      decided = writeProposal(txn, ctx, bankId, CHECK_ACTOR, state, { benchmarkBp: stale ? state.latest.bp : benchmarkBp, premiumBp });
      if (!stale) {
        txn.set(settingsRef(db, bankId), { latest_benchmark_percent: benchmarkBp / 100, latest_benchmark_date: benchmarkDate }, { merge: true });
      }
    });
  } catch (err) {
    logFailure(`Rate check: bank ${bankId}`, err);
    return {
      outcome: 'failed',
      failed: [{ code: String((err && err.code) || 'unknown') }],
      messages: [{
        to: 'managers',
        msg: {
          title: 'Rate check failed',
          body: 'The rate check could not be completed, so no change was proposed.',
          data: { type: 'rate_check_failed' },
        },
      }],
    };
  }
  const out = { outcome: decided.rateChangeId ? 'proposed' : 'unchanged', messages: decided.message ? [decided.message] : [] };
  if (decided.rateChangeId) out.rateChangeId = decided.rateChangeId;
  return out;
}

// Loads the stored proposal, which must still be pending. Only this copy is ever
// used. A rejection does not need its figures, so a malformed proposal can be cleared
// (its `change` is then null).
async function readPending(txn, db, bankId, rateChangeId, where, { parse }) {
  const ref = rateChangesCol(db, bankId).doc(rateChangeId);
  const [snap, bankSnap, settingsSnap] = await txn.getAll(ref, bankRef(db, bankId), settingsRef(db, bankId));
  if (!snap.exists) throw new HttpsError('not-found', 'Rate change not found.');
  if (snap.data().status !== 'pending') throw new HttpsError('failed-precondition', 'This rate change has already been decided or replaced.');
  return {
    ref, change: parse ? readChange(snap, where) : parseChange(snap), bank: parse ? readBank(bankSnap) : null, settingsSnap,
  };
}

const clearPointer = (txn, db, bankId, settingsSnap, id) => {
  if (settingsSnap.exists && settingsSnap.data().pending_rate_change_id === id) {
    txn.update(settingsRef(db, bankId), { pending_rate_change_id: null });
  }
};

async function approveRateChange(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const rateChangeId = requireId(data.rateChangeId);
  const { db } = ctx;
  let pushed = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'approveRateChange', actorUid: caller.uid, input: { rate_change_id: rateChangeId },
  }, async (txn) => {
    const { ref, change, bank, settingsSnap } = await readPending(
      txn, db, caller.bankId, rateChangeId, `bank ${caller.bankId} approval ${key}`, { parse: true },
    );
    txn.update(bankRef(db, caller.bankId), {
      interest_rate_annual_percent: change.proposedBp / 100,
      interest_premium_percent: change.premiumBp / 100,
      interest_benchmark_percent: change.benchmarkBp / 100,
    });
    txn.update(ref, { status: 'approved', decided_by: caller.uid, decided_at: Timestamp.fromDate(ctx.now()) });
    clearPointer(txn, db, caller.bankId, settingsSnap, rateChangeId);
    writeAudit(txn, db, caller.bankId, {
      action: 'rate_change.approve',
      actorUid: caller.uid,
      refId: rateChangeId,
      details: {
        from_rate_percent: bank.rateBp === null ? null : bank.rateBp / 100,
        to_rate_percent: change.proposedBp / 100,
        benchmark_percent: change.benchmarkBp / 100,
        premium_percent: change.premiumBp / 100,
      },
    });
    pushed = change.proposedBp === bank.rateBp ? null : change.proposedBp;
    return { rateChangeId, status: 'approved' };
  });

  if (!result.replayed && pushed !== null) {
    await notify(() => ctx.push.toMembers(caller.bankId, {
      title: 'Interest rate changed',
      body: `The rate is now ${pct(pushed)}% a year.`,
      data: { type: 'rate_changed' },
    }));
  }
  return strip(result);
}

async function rejectRateChange(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const rateChangeId = requireId(data.rateChangeId);
  const { db } = ctx;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'rejectRateChange', actorUid: caller.uid, input: { rate_change_id: rateChangeId },
  }, async (txn) => {
    const { ref, change, settingsSnap } = await readPending(
      txn, db, caller.bankId, rateChangeId, `bank ${caller.bankId} rejection ${key}`, { parse: false },
    );
    txn.update(ref, { status: 'rejected', decided_by: caller.uid, decided_at: Timestamp.fromDate(ctx.now()) });
    clearPointer(txn, db, caller.bankId, settingsSnap, rateChangeId);
    writeAudit(txn, db, caller.bankId, {
      action: 'rate_change.reject', actorUid: caller.uid, refId: rateChangeId, details: change ? asPercents(change) : null,
    });
    return { rateChangeId, status: 'rejected' };
  });
  return strip(result);
}

// A premium is a number from -20 to 20 with at most two decimals.
function requirePremiumBp(value) {
  const bp = toBp(value);
  if (bp === null || Math.abs(bp) > MAX_PREMIUM_BP) {
    throw new HttpsError('invalid-argument', 'The Fed funds premium must be a number from -20 to 20 with at most two decimals.');
  }
  return bp;
}

// The premium (a proposal, using the newest known Fed figure) and the registration
// toggle (applied at once). With both, one transaction handles both.
async function updateBankSettings(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const input = {};
  let premiumBp;
  if (data.premiumPercent !== undefined) {
    premiumBp = requirePremiumBp(data.premiumPercent);
    input.premium_percent = premiumBp / 100;
  }
  if (data.allowNewUsers !== undefined) {
    if (typeof data.allowNewUsers !== 'boolean') throw new HttpsError('invalid-argument', 'Registration must be on or off.');
    input.allow_new_users = data.allowNewUsers;
  }
  if (Object.keys(input).length === 0) throw new HttpsError('invalid-argument', 'Give a Fed funds premium or a registration setting.');
  const { db } = ctx;
  let message = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'updateBankSettings', actorUid: caller.uid, input,
  }, async (txn) => {
    message = null; // the work may run more than once
    const where = `bank ${caller.bankId} settings ${key}`;
    const state = await readState(txn, db, caller.bankId, where, premiumBp !== undefined);
    // The newest known Fed figure: the last one the rate check read, then a pending
    // proposal's, then the one the rate in force was based on.
    let benchmarkBp = state.benchmarkBp;
    if (state.latest) benchmarkBp = state.latest.bp;
    else if (state.pending) benchmarkBp = state.pending.benchmarkBp;
    if (premiumBp !== undefined) {
      requireRates(state, where);
      if (benchmarkBp === null) {
        console.error(`Rates: ${where} has no usable stored benchmark`);
        throw new HttpsError('failed-precondition', 'The bank has no usable Fed rate on record.');
      }
    }
    const out = {};
    if (input.allow_new_users !== undefined && state.allowNewUsers !== input.allow_new_users) {
      txn.update(bankRef(db, caller.bankId), { allow_new_users: input.allow_new_users });
      writeAudit(txn, db, caller.bankId, {
        action: 'bank.settings', actorUid: caller.uid, details: { allow_new_users: input.allow_new_users },
      });
    }
    if (premiumBp !== undefined) {
      const proposal = writeProposal(txn, ctx, caller.bankId, caller.uid, state, { benchmarkBp, premiumBp });
      if (proposal.rateChangeId) out.rateChangeId = proposal.rateChangeId;
      message = proposal.message;
    }
    return out;
  });

  if (!result.replayed && message) await notify(() => ctx.push.toManagers(caller.bankId, message.msg));
  return strip(result);
}

module.exports = {
  fetchBenchmarkPercent, runRateCheck, approveRateChange, rejectRateChange, updateBankSettings,
};
