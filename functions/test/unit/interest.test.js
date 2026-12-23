const { monthlyInterest, interestDocId } = require('../../lib/interest');

describe('monthlyInterest', () => {
  test('is one twelfth of the annual rate', () => {
    expect(monthlyInterest(1000, 1.75)).toBe(1.46);
    expect(monthlyInterest(1200, 5)).toBe(5);
    expect(monthlyInterest(0.5, 1.75)).toBe(0);
  });
});

describe('interestDocId', () => {
  test('uses the Central-time month', () => {
    expect(interestDocId('abc', new Date('2027-01-01T07:00:00Z'))).toBe('interest_abc_202701');
    expect(interestDocId('abc', new Date('2027-01-01T05:30:00Z'))).toBe('interest_abc_202612');
  });
  test('honours an explicit time zone', () => {
    expect(interestDocId('abc', new Date('2027-01-01T05:30:00Z'), 'UTC')).toBe('interest_abc_202701');
  });
});
