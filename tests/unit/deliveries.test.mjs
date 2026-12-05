import test from 'node:test';
import assert from 'node:assert/strict';
import { DELIVERY_TIMES, deliveryStart, deliveryDate, validDeliveryDate, deliveryEndTime, deliveryMonthDays } from '../../shared/utils/deliveries.ts';

test('delivery slots cover 10:00 through 17:30 and end at 18:00', () => {
  assert.equal(DELIVERY_TIMES.length, 16);
  assert.equal(DELIVERY_TIMES[0], '10:00');
  assert.equal(DELIVERY_TIMES.at(-1), '17:30');
  assert.equal(deliveryEndTime(DELIVERY_TIMES.at(-1)), '18:00');
});

test('CDMX dates and times are independent of the runner time zone', () => {
  assert.equal(deliveryStart('2026-12-05', '10:00').toISOString(), '2026-12-05T16:00:00.000Z');
  assert.equal(deliveryDate(new Date('2026-12-05T03:00:00Z')), '2026-12-04');
});

test('calendar rejects nonexistent dates and handles leap years', () => {
  for (const date of ['2026-02-29', '2026-04-31', '2026-13-01', '05/12/2026', null]) assert.equal(validDeliveryDate(date), false);
  assert.equal(validDeliveryDate('2028-02-29'), true);
  assert.equal(deliveryMonthDays('2028-02'), 29);
  assert.equal(deliveryMonthDays('2026-02'), 28);
});
