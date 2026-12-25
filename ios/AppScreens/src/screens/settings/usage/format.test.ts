import { expect, test } from 'bun:test';

import { axisLabel, formatCount, formatMetric, formatShare, noTotals, periodLabel, roundHalfEven } from './format';

const us = 'en-US';
const cost = (amount: number, priced = 1) => formatMetric('Cost', { ...noTotals, requests: 1, cost: amount, priced }, us);
const minutes = (seconds: number) => formatMetric('Minutes', { ...noTotals, seconds }, us);

// Each expected text is what Swift's own format gave for the same number (en_US).
test('a cost has two decimals from one cent up, and rounds a half to the even digit', () => {
  expect(cost(0.2825)).toBe('$0.28');
  expect(cost(0.125)).toBe('$0.12');
  expect(cost(0.135)).toBe('$0.14');
  expect(cost(0.015)).toBe('$0.02');
  expect(cost(0.025)).toBe('$0.02');
  expect(cost(0.045)).toBe('$0.04');
  expect(cost(1.005)).toBe('$1.00');
  expect(cost(2.675)).toBe('$2.68');
  expect(cost(1234.565)).toBe('$1,234.56');
  expect(cost(1234.5)).toBe('$1,234.50');
  expect(cost(0.01)).toBe('$0.01');
});

test('a cost under one cent keeps the digits that show it', () => {
  expect(cost(0.005)).toBe('$0.005');
  expect(cost(0.00125)).toBe('$0.0012');
  expect(cost(0.00135)).toBe('$0.0014');
  expect(cost(0.00015)).toBe('$0.0002');
  expect(cost(0.0001)).toBe('$0.0001');
  expect(cost(0.00994999)).toBe('$0.0099');
  expect(cost(0.00999)).toBe('$0.01');
  expect(cost(0.0099995)).toBe('$0.01');
  expect(cost(0)).toBe('$0.00');
});

test('a cost too small to show, and requests without a price', () => {
  expect(cost(0.00009)).toBe('<$0.0001');
  expect(cost(1e-7)).toBe('<$0.0001');
  expect(cost(0, 0)).toBe('—');
  expect(cost(3, 0)).toBe('—');
});

test('minutes have up to two decimals', () => {
  expect(minutes(228.5)).toBe('3.81');
  expect(minutes(60.3)).toBe('1');
  expect(minutes(125)).toBe('2.08');
  expect(minutes(7.5)).toBe('0.12');
  expect(minutes(22.5)).toBe('0.38');
  expect(minutes(0.9)).toBe('0.02');
  expect(minutes(0.7)).toBe('0.01');
  expect(minutes(0.6)).toBe('0.01');
  expect(minutes(0.59)).toBe('<0.01');
  expect(minutes(0)).toBe('0');
  expect(minutes(74074.068)).toBe('1,234.57');
});

test('tokens say when they are an estimate, and when there are none', () => {
  expect(formatMetric('Tokens', { ...noTotals, input: 10600, output: 1200 }, us)).toBe('11,800');
  expect(formatMetric('Tokens', { ...noTotals, input: 10600, output: 1200, estimated: true }, us)).toBe('≈ 11,800');
  expect(formatMetric('Tokens', { ...noTotals, estimated: true }, us)).toBe('—');
  expect(formatMetric('Requests', { ...noTotals, requests: 1234567 }, us)).toBe('1,234,567');
  expect(formatCount(10600, us)).toBe('10,600');
});

test('a share rounds as Swift rounds it', () => {
  const share = (value: number) => formatShare(value, 1, us);
  expect(share(0.125)).toBe('12.5%');
  expect(share(0.1225)).toBe('12.2%');
  expect(share(0.12345)).toBe('12.3%');
  expect(share(0.0825)).toBe('8.2%');
  expect(share(0.085)).toBe('8.5%');
  expect(share(0.3333333)).toBe('33.3%');
  expect(share(0.0015)).toBe('0.2%');
  expect(share(0.0005)).toBe('0%');
  expect(share(0.9995)).toBe('100%');
  expect(share(1)).toBe('100%');
  expect(share(0)).toBe('0%');
  expect(formatShare(0.125, 0, us)).toBe('12%');
  expect(formatShare(0.5, 0, us)).toBe('50%');
  expect(formatShare(0.085, 0, us)).toBe('8%');
});

test('rounding leaves a number that needs none alone', () => {
  expect(roundHalfEven(3.5, 2)).toBe(3.5);
  expect(roundHalfEven(0, 2)).toBe(0);
  expect(roundHalfEven(0.004, 2)).toBe(0);
  expect(roundHalfEven(0.0004, 2)).toBe(0);
  expect(roundHalfEven(0.996, 2)).toBe(1);
});

test('a period is a day, or an hour of a day', () => {
  expect(periodLabel('2026-12-17T00:00:00Z', false, us, 'UTC')).toBe('Dec 17, 2026');
  expect(periodLabel('2026-12-17T09:00:00Z', true, us, 'UTC')).toMatch(/^Dec 17, 2026(,| at) 9:00\sAM$/);
  expect(axisLabel('2026-12-17T00:00:00Z', false, us, 'UTC')).toBe('Dec 17');
  expect(axisLabel('2026-12-17T09:00:00Z', true, us, 'UTC')).toMatch(/^9:00\sAM$/);
});
