'use strict';

const TIME_ZONE = 'America/Chicago';

const fmt = new Intl.DateTimeFormat('en-US', {
  timeZone: TIME_ZONE,
  hourCycle: 'h23',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
});

function centralParts(date) {
  if (!(date instanceof Date) || !Number.isFinite(date.getTime())) {
    throw new TypeError('Expected a valid Date');
  }
  const p = {};
  for (const { type, value } of fmt.formatToParts(date)) p[type] = value;
  return { year: Number(p.year), month: Number(p.month), day: Number(p.day), hour: Number(p.hour) };
}

const pad = (n, w = 2) => String(n).padStart(w, '0');

function businessDateOf(date) {
  const { year, month, day } = centralParts(date);
  return `${pad(year, 4)}-${pad(month)}-${pad(day)}`;
}

function monthKey(date) {
  const { year, month } = centralParts(date);
  return `${pad(year, 4)}${pad(month)}`;
}

// Midnight Central on the first of the month (month is 1-12; 13 means next January).
function centralMonthStart(year, month) {
  const y = month > 12 ? year + 1 : year;
  const m = month > 12 ? 1 : month;
  const utcMidnight = Date.UTC(y, m - 1, 1);
  for (const offsetHours of [5, 6]) {
    const candidate = new Date(utcMidnight + offsetHours * 3600000);
    const p = centralParts(candidate);
    if (p.year === y && p.month === m && p.day === 1 && p.hour === 0) return candidate;
  }
  throw new Error(`Cannot find Central midnight for ${y}-${m}`);
}

// The Central-time calendar month as a half-open range: [start, end).
function monthRange(year, month) {
  if (!Number.isInteger(year)) throw new RangeError(`year must be an integer, got ${year}`);
  if (!Number.isInteger(month) || month < 1 || month > 12) {
    throw new RangeError(`month must be an integer from 1 to 12, got ${month}`);
  }
  return { start: centralMonthStart(year, month), end: centralMonthStart(year, month + 1) };
}

function previousMonth(now) {
  const { year, month } = centralParts(now);
  return month === 1 ? { year: year - 1, month: 12 } : { year, month: month - 1 };
}

// A real calendar date, not later than today in Central time.
function isValidBusinessDate(text, now) {
  const today = businessDateOf(now);
  if (typeof text !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(text)) return false;
  const [y, m, d] = text.split('-').map(Number);
  const check = new Date(Date.UTC(y, m - 1, d));
  if (check.getUTCFullYear() !== y || check.getUTCMonth() !== m - 1 || check.getUTCDate() !== d) {
    return false;
  }
  return text <= today;
}

module.exports = {
  businessDateOf, centralParts, isValidBusinessDate, monthKey, monthRange, previousMonth,
};
