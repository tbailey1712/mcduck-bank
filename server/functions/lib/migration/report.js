'use strict';

// The text of the migration report. It holds names, email addresses and balances, so it
// goes only into a file readable by its owner, never to the console or the repository.

const dollars = (n) => (n < 0 ? '-' : '') + Math.abs(n).toFixed(4);
const cents = (n) => `${n < 0 ? '-' : ''}$${(Math.abs(n) / 100).toFixed(2)}`;
const section = (title, lines) => ['', `== ${title} ==`, ...(lines.length ? lines : ['none'])];

function renderReport(r) {
  const out = [
    `Migration report for bank ${r.bankId} (${r.bankName})`,
    `Generated ${r.generatedAt}`,
    'This file contains names, email addresses and balances. Keep it private.',
  ];
  const review = r.accounts.filter((a) => a.needsReview);
  out.push(...section(
    'NEEDS REVIEW: the balance the member sees changes by a cent or more',
    review.map((a) => `${a.uid} (${a.displayName}): old ${dollars(a.oldDollars)}, new ${cents(a.newCents)}, difference ${a.differenceCents} cents over ${a.rowCount} rows`),
  ));
  out.push(...section('ATTENTION', r.attention));
  out.push(...section('BLOCKERS: the write is refused while any remain', r.blockers));
  out.push(...section('WARNINGS', r.warnings));
  out.push(...section('COUNTS', Object.entries(r.counts).map(([k, v]) => `${k}: ${v}`)));
  const s = r.settings;
  out.push(...section('SETTINGS', [
    `house account ${s.houseUid}, managers ${s.managerUids.join(', ')}`,
    `rate ${s.ratePercent}%, benchmark ${s.benchmarkPercent}%, Fed funds premium ${s.premiumPercent}%, registration ${s.allowNewUsers ? 'open' : 'closed'}`,
  ]));
  out.push(...section('ACCOUNTS: old balance, new balance, difference in cents', r.accounts.map((a) => (
    `${a.uid} (${a.displayName}, ${a.email}): rows ${a.rowCount}, old ${dollars(a.oldDollars)}, new ${cents(a.newCents)}, held ${cents(a.heldCents)}, difference ${a.differenceCents}${a.needsReview ? ' NEEDS REVIEW' : ''}`
  ))));
  out.push(...section('ROUNDED ROWS: amounts that were not whole cents', [
    ...r.roundedRows.map((x) => `${x.id} (${x.type}, account ${x.uid}): ${x.legacyAmount} became ${x.cents} cents`),
    ...r.roundedRequests.map((x) => `request ${x.id} (account ${x.uid}): ${x.legacyAmount} became ${x.cents} cents`),
  ]));
  out.push(...section('NOT COPIED: top-level collections and system documents that were left behind', [
    ...r.notCopied.collections.map((n) => `collection ${n}`),
    ...r.notCopied.systemDocuments.map((n) => `system document ${n}`),
  ]));
  out.push(...section('REQUESTS NOT COPIED: requests whose user has no account', r.requestsSkipped.map((x) => (
    `request ${x.id} (user ${x.uid}): status ${x.status}, amount ${cents(x.amountCents)}, created ${x.createdAt}`
  ))));
  out.push(...section('DROPPED FIELDS: names not recognised, with how many documents had each', Object.entries(r.droppedFields).flatMap(
    ([collection, fields]) => Object.entries(fields).map(([name, n]) => `${collection}.${name}: ${n}`),
  )));
  return `${out.join('\n')}\n`;
}

module.exports = { renderReport };
