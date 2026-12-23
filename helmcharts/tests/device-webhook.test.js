// node --test helmcharts/tests/*.test.js
'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const { check, deliver, report, sign } = require('../openbalena/files/device-webhook.js');

const MIN = 60_000;
const T0 = Date.parse('2026-12-23T12:00:00Z');
const options = {
	afterMs: { disconnected: 15 * MIN, degraded: 30 * MIN, update_failed: 15 * MIN },
	recoveredAfterMs: 2 * MIN,
	outage: { minDevices: 3, minPercent: 20, windowMs: 10 * MIN },
};
const fleets = new Map([[10, { id: 10, app_name: 'fleet-a', slug: 'org/fleet-a' }]]);
const device = (id, status = 'operational', since = T0, more = {}) => ({
	id,
	uuid: `uuid-${id}`,
	device_name: `device-${id}`,
	overall_status: status,
	is_connected_to_vpn: status === 'operational',
	api_heartbeat_state: status === 'disconnected' ? 'offline' : 'online',
	update_status: 'done',
	last_connectivity_event: new Date(since).toISOString(),
	changed_api_heartbeat_state_on__date: new Date(since).toISOString(),
	belongs_to__application: { __id: 10 },
	...more,
});
// one poll; `delivered` false: the receiver is down
const poll = (state, devices, minute, delivered = true) => {
	const due = check(state, devices, fleets, T0 + minute * MIN, options);
	if (delivered) due.forEach(({ reported }) => reported());
	return due.map(({ event }) => event);
};
const types = (events) => events.map(({ type }) => type);
const started = () => {
	const state = {};
	poll(state, [device(1), device(2)], 0);
	return state;
};

test('an outage is reported once after its time, and its end once it is stable', () => {
	const state = started();
	const off = [device(1, 'disconnected', T0 + MIN), device(2)];
	assert.deepEqual(poll(state, off, 2), []);
	assert.deepEqual(poll(state, off, 15), []);
	const [event] = poll(state, off, 16);
	assert.equal(event.type, 'device.disconnected');
	assert.equal(event.since, '2026-12-23T12:01:00.000Z');
	assert.deepEqual(event.device.fleet, { id: 10, name: 'fleet-a', slug: 'org/fleet-a' });
	assert.deepEqual(poll(state, off, 60), []);
	assert.deepEqual(poll(state, [device(1), device(2)], 61), []);
	const [end] = poll(state, [device(1), device(2)], 63);
	assert.equal(end.type, 'device.reconnected');
	assert.equal(end.until, '2026-12-23T13:01:00.000Z');
	assert.equal(end.durationSeconds, 3600);
	assert.deepEqual(poll(state, [device(1), device(2)], 64), []);
	assert.deepEqual(state.devices, {});
});

test('a short interruption and a short return are not reported', () => {
	const state = started();
	poll(state, [device(1, 'disconnected', T0 + MIN)], 2);
	assert.deepEqual(poll(state, [device(1)], 5), []);
	const off = [device(1, 'disconnected', T0 + 10 * MIN)];
	poll(state, off, 11);
	assert.deepEqual(types(poll(state, off, 25)), ['device.disconnected']);
	assert.deepEqual(poll(state, [device(1)], 26), []);
	assert.deepEqual(poll(state, [device(1, 'disconnected', T0 + 27 * MIN)], 27), []);
	assert.deepEqual(poll(state, [device(1)], 28), []);
	assert.deepEqual(types(poll(state, [device(1)], 30)), ['device.reconnected']);
});

test('without a stored state, devices that are offline already are not news, nor is their return', () => {
	const state = {};
	assert.deepEqual(poll(state, [device(1, 'disconnected', T0 - 60 * MIN)], 0), []);
	poll(state, [device(1)], 1);
	assert.deepEqual(poll(state, [device(1)], 5), []);
	const off = [device(1, 'disconnected', T0 + 6 * MIN)];
	poll(state, off, 7);
	assert.deepEqual(types(poll(state, off, 21)), ['device.disconnected']);
});

test('the state survives a restart: JSON and back', () => {
	let state = started();
	const off = [device(1, 'disconnected', T0 + MIN)];
	poll(state, off, 16);
	state = JSON.parse(JSON.stringify(state));
	assert.deepEqual(poll(state, off, 17), []);
	poll(state, [device(1)], 18);
	state = JSON.parse(JSON.stringify(state));
	assert.deepEqual(types(poll(state, [device(1)], 20)), ['device.reconnected']);
});

test('what was not delivered comes again with the same id, unless it is over', () => {
	const state = started();
	const off = [device(1, 'disconnected', T0 + MIN)];
	const [first] = poll(state, off, 16, false);
	const [second] = poll(state, off, 17, false);
	assert.equal(first.id, second.id);
	assert.deepEqual(poll(state, [device(1)], 18), []);
	assert.deepEqual(poll(state, [device(1)], 30), []);
});

test('error states: degraded and failed updates; a degraded device that goes offline has not recovered', () => {
	const state = started();
	const bad = [device(1, 'reduced-functionality', T0 + MIN), device(2, 'operational', T0, { update_status: 'aborted', last_update_status_event: new Date(T0 + 20 * MIN).toISOString() })];
	poll(state, bad, 2);
	assert.deepEqual(types(poll(state, bad, 36)).sort(), ['device.degraded', 'device.update_failed']);
	const off = [device(1, 'disconnected', T0 + 40 * MIN), device(2)];
	assert.deepEqual(poll(state, off, 41), []);
	const [recovered] = poll(state, off, 44);
	assert.deepEqual([recovered.type, recovered.condition, recovered.device.id], ['device.recovered', 'update_failed', 2]);
	assert.deepEqual(types(poll(state, off, 56)), ['device.disconnected']);
	poll(state, [device(1), device(2)], 57);
	assert.deepEqual(types(poll(state, [device(1), device(2)], 60)).sort(), ['device.reconnected', 'device.recovered']);
});

test('many devices at once are one outage; those still offline afterwards are reported one by one', () => {
	const state = started();
	const all = (status, n) => [1, 2, 3, 4, 5].map((id) => (id <= n ? device(id, status, T0 + id * MIN) : device(id)));
	poll(state, all('disconnected', 4), 5);
	const events = poll(state, all('disconnected', 4), 20);
	assert.deepEqual(types(events), ['outage.started']);
	assert.equal(events[0].devices, 4);
	assert.deepEqual(poll(state, all('disconnected', 4), 21), []);
	const after = poll(state, all('disconnected', 1), 22);
	assert.deepEqual(types(after), ['outage.ended', 'device.disconnected']);
	assert.equal(after[1].device.id, 1);
	assert.deepEqual(poll(state, all('disconnected', 1), 30), []);
});

test('a short mass disconnect, e.g. a restart of the vpn, is not reported', () => {
	const state = started();
	const all = [1, 2, 3, 4].map((id) => device(id, 'disconnected', T0 + MIN));
	assert.deepEqual(poll(state, all, 5), []);
	assert.deepEqual(poll(state, [1, 2, 3, 4].map((id) => device(id)), 6), []);
	assert.deepEqual(state.outages, {});
});

test('devices failing far apart are no outage; deleted devices are forgotten', () => {
	const state = started();
	const off = [1, 2, 3].map((id) => device(id, 'disconnected', T0 + id * 20 * MIN));
	// first seen all at once, e.g. after a pause of this service: the times of the api count
	assert.deepEqual(types(poll(state, off, 90)), Array(3).fill('device.disconnected'));
	assert.deepEqual(poll(state, [device(1, 'disconnected', T0 + 20 * MIN)], 91), []);
	assert.deepEqual(Object.keys(state.devices), ['1']);
});

test('delivery: 2xx and 404 are done, 404 without a word; everything else is retried', async () => {
	const lines = [];
	const log = { log: (line) => lines.push(line), error: (line) => lines.push(line) };
	const event = { id: 'x', type: 'device.disconnected', device: { name: 'device-1' } };
	let request;
	const answer = (status) => async (_url, init) => ((request = init), new Response(null, { status }));
	const send = (fetchImpl) => deliver(event, { url: 'http://receiver', secret: 's3', log, fetchImpl });
	assert.equal(await send(answer(404)), true);
	assert.deepEqual(lines, []);
	assert.equal(await send(answer(204)), true);
	assert.equal(request.headers['x-openbalena-signature'], sign('s3', request.headers['x-openbalena-timestamp'], request.body));
	assert.equal(await send(answer(500)), false);
	assert.equal(await send(answer(302)), false);
	assert.equal(await send(async () => Promise.reject(new Error('refused'))), false);
	assert.equal(lines.length, 4);
});

test('events that are switched off count as reported; three failures in a row end the round', async () => {
	const seen = [];
	const due = ['a', 'off', 'a', 'a', 'a'].map((type, i) => ({ event: { type }, reported: () => seen.push(i) }));
	let sent = 0;
	await report(due, new Set(['a']), async () => (sent++, false));
	assert.deepEqual([sent, seen], [4, [1]]);
});
