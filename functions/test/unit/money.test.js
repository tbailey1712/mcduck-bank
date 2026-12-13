const { roundToCents, sumBalance, TYPE_SIGN } = require('../../lib/money');

test('roundToCents rounds half up', () => {
  expect(roundToCents(1.005)).toBe(1.01);
  expect(roundToCents(1.4583333)).toBe(1.46);
  expect(roundToCents(2.675)).toBe(2.68);
  expect(roundToCents(0.0007)).toBe(0);
});
test('roundToCents rounds negatives away from zero symmetrically', () => {
  expect(roundToCents(-1.005)).toBe(-1.01);
  expect(roundToCents(-2.675)).toBe(-2.68);
});
test('roundToCents rejects non-finite input', () => {
  expect(() => roundToCents(NaN)).toThrow(TypeError);
  expect(() => roundToCents(Infinity)).toThrow(TypeError);
});
test('TYPE_SIGN is frozen', () => {
  expect(Object.isFrozen(TYPE_SIGN)).toBe(true);
});
test('sumBalance applies signs', () => {
  expect(sumBalance([
    { transaction_type: 'deposit', amount: 100 },
    { transaction_type: 'interest', amount: 1.46 },
    { transaction_type: 'withdrawal', amount: 20 },
    { transaction_type: 'service_charge', amount: 1 },
    { transaction_type: 'bankfee', amount: 0.5 },
  ])).toBe(79.96);
});
test('sumBalance removes float drift', () => {
  expect(sumBalance([{ transaction_type: 'deposit', amount: 0.1 }, { transaction_type: 'deposit', amount: 0.2 }])).toBe(0.3);
});
test('sumBalance refuses an unknown type', () => {
  expect(() => sumBalance([{ transaction_type: 'transfer', amount: 5 }])).toThrow('Unknown transaction type: transfer');
});
test('sumBalance refuses a missing amount', () => {
  expect(() => sumBalance([{ transaction_type: 'deposit' }])).toThrow('Invalid amount');
});
test('sumBalance of nothing is 0', () => { expect(sumBalance([])).toBe(0); });

test('roundToCents is half up for values of 2 and above', () => {
  expect(roundToCents(10.075)).toBe(10.08);
  expect(roundToCents(5.015)).toBe(5.02);
  expect(roundToCents(2.135)).toBe(2.14);
  expect(roundToCents(4.015)).toBe(4.02);
  expect(roundToCents(-10.075)).toBe(-10.08);
});
test('roundToCents rounds every x.xx5 from 0 to 5000 up', () => {
  const bad = [];
  for (let k = 0; k < 500000; k++) {
    const got = roundToCents((k * 10 + 5) / 1000);
    if (got !== (k + 1) / 100) bad.push([(k * 10 + 5) / 1000, got, (k + 1) / 100]);
  }
  expect(bad.slice(0, 10)).toEqual([]);
});
test('roundToCents leaves already-rounded values unchanged', () => {
  const bad = [];
  for (let k = 0; k < 500000; k++) {
    if (roundToCents(k / 100) !== k / 100) bad.push(k / 100);
  }
  expect(bad.slice(0, 10)).toEqual([]);
});
