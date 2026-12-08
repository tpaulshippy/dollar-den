// FakeD1 fidelity tests: production D1 executes batch() transactionally, so
// the fake must too -- otherwise tests could pass with partial writes that
// production would roll back.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { makeEnv } from './helpers.js';

describe('FakeD1 batch atomicity', () => {
  it('rolls back earlier statements when a later one fails', async () => {
    const env = makeEnv();
    await assert.rejects(
      env.DB.batch([
        env.DB.prepare(
          'INSERT INTO devices (device_id, public_key) VALUES (?, ?)',
        ).bind('a', 'pub-a'),
        // Duplicate primary key: must abort the whole batch in D1 too.
        env.DB.prepare(
          'INSERT INTO devices (device_id, public_key) VALUES (?, ?)',
        ).bind('a', 'pub-b'),
      ]),
    );
    const rows = (await env.DB.prepare('SELECT * FROM devices').all()).results;
    assert.deepEqual(rows, []);
  });

  it('commits all statements on success', async () => {
    const env = makeEnv();
    await env.DB.batch([
      env.DB.prepare(
        'INSERT INTO devices (device_id, public_key) VALUES (?, ?)',
      ).bind('a', 'pub-a'),
      env.DB.prepare(
        'INSERT INTO devices (device_id, public_key) VALUES (?, ?)',
      ).bind('b', 'pub-b'),
    ]);
    const rows = (
      await env.DB.prepare('SELECT * FROM devices ORDER BY device_id').all()
    ).results;
    assert.equal(rows.length, 2);
  });
});
