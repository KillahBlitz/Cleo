import test from 'node:test';
import assert from 'node:assert/strict';
import { ObjectId } from 'mongodb';
import { rankedBidders } from '../../server/utils/bids.ts';

test('ranking keeps the highest bid per person and preserves contact snapshots and declined bidders', () => {
  const ana = new ObjectId(), luis = new ObjectId();
  const bid = (userId, amount, name) => ({ id: new ObjectId(), amountCents: amount, bidder: { userId, name, phone: '+525500000001' } });
  const bids = [bid(ana, 100, 'Ana'), bid(luis, 300, 'Luis'), bid(ana, 500, 'Ana actualizada')];
  const original = [...bids];
  const ranking = rankedBidders(bids, [ana]);
  assert.deepEqual(ranking.map(entry => [entry.userId, entry.amountCents, entry.declined]), [[String(ana), 500, true], [String(luis), 300, false]]);
  assert.equal(ranking[0].name, 'Ana actualizada');
  assert.equal(ranking[0].phone, '+525500000001');
  assert.deepEqual(bids, original, 'Ranking must not reorder or remove historical bids');
});

test('an auction without bids has no winner', () => assert.deepEqual(rankedBidders([]), []));
