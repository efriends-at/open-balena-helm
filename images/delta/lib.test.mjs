import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { test } from 'node:test';
import { answer, checkToken, deltaRef, isSupervisor, parseRef } from './lib.mjs';

const D = 'sha256:' + 'a'.repeat(64);

test('parseRef', () => {
  assert.deepEqual(parseRef(`registry2.ob.example/v2/abc123@${D}`), {
    registry: 'registry2.ob.example', repo: 'v2/abc123', tag: undefined, digest: D,
  });
  assert.equal(parseRef('registry2.ob.example/v2/abc:latest').tag, 'latest');
  assert.equal(parseRef('localhost:5000/x/y').registry, 'localhost:5000');
  assert.equal(parseRef('noregistry'), null);
  assert.equal(parseRef('r.example/UPPER'), null);
  assert.equal(parseRef(undefined), null);
});

test('deltaRef lives in the destination repo and is stable', () => {
  const src = `r.example/v2/aaa@${D}`;
  const dest = `r.example/v2/bbb@${D}`;
  const ref = deltaRef(src, dest);
  assert.match(ref, /^r\.example\/v2\/bbb:delta-[0-9a-f]{16}$/);
  assert.equal(ref, deltaRef(src, dest));
  assert.notEqual(ref, deltaRef(`r.example/v2/ccc@${D}`, dest));
});

const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' });
const sign = (payload, alg = 'ES256', key = privateKey) => {
  const h = Buffer.from(JSON.stringify({ alg, typ: 'JWT' })).toString('base64url');
  const p = Buffer.from(JSON.stringify(payload)).toString('base64url');
  const s = crypto.sign('sha256', Buffer.from(`${h}.${p}`), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  return `${h}.${p}.${s}`;
};
const access = [
  { type: 'repository', name: 'v2/src', actions: ['pull'] },
  { type: 'repository', name: 'v2/dst', actions: ['pull'] },
];
const now = 1_800_000_000;

test('checkToken accepts the api registry token with pull on both repos', () => {
  assert.equal(checkToken(sign({ exp: now + 60, access }), publicKey, ['v2/src', 'v2/dst'], now), null);
});

test('checkToken rejects bad tokens', () => {
  const other = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey;
  assert.equal(checkToken(sign({ access }, 'ES256', other), publicKey, ['v2/src'], now), 'bad signature');
  assert.equal(checkToken(sign({ exp: now - 1, access }), publicKey, ['v2/src'], now), 'token expired');
  assert.equal(checkToken(sign({ access }), publicKey, ['v2/other'], now), 'no pull access to v2/other');
  assert.equal(checkToken(sign({ access }, 'HS256'), publicKey, ['v2/src'], now), 'unsupported alg HS256');
  assert.equal(checkToken('x.y', publicKey, [], now), 'malformed token');
  assert.equal(checkToken(undefined, publicKey, [], now), 'malformed token');
  const noPull = [{ type: 'repository', name: 'v2/src', actions: ['push'] }];
  assert.equal(checkToken(sign({ access: noPull }), publicKey, ['v2/src'], now), 'no pull access to v2/src');
});

test('Supervisor gets the full protocol, other clients always 200', () => {
  assert.equal(isSupervisor('Supervisor/18.2.2 (Linux; balenaOS 6.10.24; prod)'), true);
  assert.equal(isSupervisor('curl/8.5.0'), false);
  assert.equal(isSupervisor(undefined), false);
  for (const sup of [true, false]) assert.deepEqual(answer(sup, 'ready', 'n'), { status: 200, body: { name: 'n' } });
  assert.equal(answer(true, 'building').status, 504);
  assert.equal(answer(true, 'failed').status, 400);
  assert.equal(answer(true, 'invalid').status, 400);
  assert.equal(answer(true, 'denied').status, 403);
  for (const s of ['building', 'failed', 'invalid', 'denied'])
    assert.deepEqual(answer(false, s), { status: 200, body: { name: '' } });
});
