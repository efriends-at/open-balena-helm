// Webhook for device outages: polls the api and POSTs an event when a device is offline, back again or in
// an error state. openBalena itself has no such hook. Settings: deviceWebhook in values.yaml.
//
// The state of the device in the api counts, not the single VPN events: those also report disconnects of
// devices that are already connected to another vpn pod. A condition is reported once it has lasted for
// its time, and its end once it has been gone for RECOVERED_AFTER_SECONDS.
//
// An event counts as reported when the receiver answers 2xx, or 404 (no such endpoint: ignored on
// purpose). Anything else is tried again with the next poll, with the same event id.
//
// Many devices with the same condition at about the same time are one outage, probably of the server or
// the network: one outage.started instead of an event per device. Devices that are still affected when
// the outage is over are reported one by one.
'use strict';
const crypto = require('crypto');

const KINDS = {
	disconnected: {
		event: 'device.disconnected',
		end: 'device.reconnected',
		holds: (d) => d.overall_status === 'disconnected',
	},
	degraded: {
		event: 'device.degraded',
		end: 'device.recovered',
		holds: (d) => d.overall_status === 'reduced-functionality',
		// a device that went on to lose its connection has not recovered
		lasts: (d) => d.overall_status === 'disconnected',
	},
	update_failed: {
		event: 'device.update_failed',
		end: 'device.recovered',
		holds: (d) => d.update_status === 'aborted' || d.update_status === 'rejected',
	},
};

const time = (value) => (value ? new Date(value).getTime() || 0 : 0);
const iso = (ms) => new Date(ms).toISOString();

/** When the api says the condition began, for one that is seen for the first time. */
function beganAt(kind, device, now) {
	const at =
		kind === 'update_failed'
			? time(device.last_update_status_event)
			: Math.max(time(device.last_connectivity_event), time(device.changed_api_heartbeat_state_on__date));
	return at > 0 && at < now ? at : now;
}

/** The entries that began together with at least `min` others within `windowMs`. */
function clustered(entries, min, windowMs) {
	const sorted = [...entries].sort((a, b) => a.since - b.since);
	const found = new Set();
	for (let i = 0; i + min <= sorted.length; i++) {
		if (sorted[i + min - 1].since - sorted[i].since > windowMs) continue;
		for (let j = i; j < i + min; j++) found.add(sorted[j]);
	}
	return found;
}

function deviceEvent(type, kind, device, fleet, since, until) {
	return {
		id: crypto.createHash('sha256').update(`${type}:${kind}:${device.id}:${since}`).digest('hex').slice(0, 32),
		type,
		condition: kind,
		since: iso(since),
		...(until ? { until: iso(until), durationSeconds: Math.round((until - since) / 1000) } : {}),
		device: {
			id: device.id,
			uuid: device.uuid,
			name: device.device_name,
			fleet: fleet ? { id: fleet.id, name: fleet.app_name, slug: fleet.slug } : null,
			status: device.overall_status,
			vpnConnected: device.is_connected_to_vpn === true,
			heartbeat: device.api_heartbeat_state,
			updateStatus: device.update_status ?? null,
		},
	};
}

function outageEvent(type, kind, since, devices, until) {
	return {
		id: crypto.createHash('sha256').update(`${type}:${kind}:${since}`).digest('hex').slice(0, 32),
		type,
		condition: kind,
		since: iso(since),
		...(until ? { until: iso(until), durationSeconds: Math.round((until - since) / 1000) } : {}),
		devices,
	};
}

/**
 * Brings `state` up to date with the devices and returns what is to be reported: { event, reported() }.
 * reported() is called once the event is delivered; until then the next poll returns it again.
 */
function check(state, devices, fleets, now, options) {
	// without a state it is unknown what was reported: what already lasts is not news
	const first = !state.devices;
	state.devices ??= {};
	state.outages ??= {};
	const due = [];
	const open = Object.fromEntries(Object.keys(KINDS).map((kind) => [kind, []]));

	const ids = new Set(devices.map((device) => String(device.id)));
	for (const id of Object.keys(state.devices)) if (!ids.has(id)) delete state.devices[id];

	for (const device of devices) {
		const entries = (state.devices[device.id] ??= {});
		const fleet = fleets.get(device.belongs_to__application?.__id);
		for (const [kind, { event, end, holds, lasts }] of Object.entries(KINDS)) {
			const after = options.afterMs[kind];
			let entry = entries[kind];
			if (holds(device)) {
				entry ??= entries[kind] = { since: beganAt(kind, device, now) };
				delete entry.goneSince;
				if (first && now - entry.since >= after) entry.reported = 'silent';
				if (!entry.reported) {
					open[kind].push({
						since: entry.since,
						due: now - entry.since >= after,
						event: deviceEvent(event, kind, device, fleet, entry.since),
						reported: () => (entry.reported = true),
					});
				}
			} else if (entry && !entry.reported) {
				delete entries[kind];
			} else if (entry && !lasts?.(device)) {
				entry.goneSince ??= now;
				if (now - entry.goneSince < options.recoveredAfterMs) continue;
				if (entry.reported === 'silent') delete entries[kind];
				else
					due.push({
						event: deviceEvent(end, kind, device, fleet, entry.since, entry.goneSince),
						reported: () => delete entries[kind],
					});
			}
		}
		if (!Object.keys(entries).length) delete state.devices[device.id];
	}

	const min = Math.max(2, options.outage.minDevices, Math.ceil((devices.length * options.outage.minPercent) / 100));
	for (const [kind, entries] of Object.entries(open)) {
		const together = clustered(entries, min, options.outage.windowMs);
		const outage = state.outages[kind];
		if (together.size) {
			const since = outage?.since ?? Math.min(...[...together].map((entry) => entry.since));
			// short ones (a restart of the vpn) are no outage either
			if (!outage && [...together].some((entry) => entry.due)) {
				due.push({
					event: outageEvent('outage.started', kind, since, together.size),
					reported: () => (state.outages[kind] = { since }),
				});
			}
		} else if (outage) {
			due.push({
				event: outageEvent('outage.ended', kind, outage.since, entries.length, now),
				reported: () => delete state.outages[kind],
			});
		}
		due.push(...entries.filter((entry) => entry.due && !together.has(entry)));
	}
	return due;
}

function sign(secret, timestamp, body) {
	return `sha256=${crypto.createHmac('sha256', secret).update(`${timestamp}.${body}`).digest('hex')}`;
}

/** true: done with this event */
async function deliver(event, { url, secret, log = console, fetchImpl = fetch }) {
	const body = JSON.stringify(event);
	const timestamp = String(Math.floor(Date.now() / 1000));
	const about = `${event.type} ${event.device?.name ?? `${event.devices} devices`} (${event.id})`;
	try {
		const response = await fetchImpl(url, {
			method: 'POST',
			headers: {
				'content-type': 'application/json',
				'user-agent': 'openbalena-device-webhook',
				'x-openbalena-timestamp': timestamp,
				...(secret ? { 'x-openbalena-signature': sign(secret, timestamp, body) } : {}),
			},
			body,
			redirect: 'manual',
			signal: AbortSignal.timeout(10000),
		});
		await response.body?.cancel();
		if (response.status === 404) return true;
		if (response.ok) {
			log.log(`sent ${about}`);
			return true;
		}
		log.error(`not delivered, will retry: ${about}: HTTP ${response.status}`);
	} catch (e) {
		log.error(`not delivered, will retry: ${about}: ${e.cause?.code || e.message}`);
	}
	return false;
}

/** Sends the due events; gives up until the next poll after a few failures in a row. */
async function report(due, events, send) {
	let failures = 0;
	for (const { event, reported } of due) {
		if (events.has(event.type) && !(await send(event))) {
			if (++failures === 3) return;
			continue;
		}
		failures = 0;
		reported();
	}
}

module.exports = { check, clustered, deliver, report, sign };

async function main() {
	const env = process.env;
	const seconds = (name) => {
		const value = Number(env[name]);
		if (!(value >= 0)) throw new Error(`${name} is not a number`);
		return value * 1000;
	};
	const list = (name) => (env[name] || '').split(',').map((s) => s.trim()).filter(Boolean);
	const options = {
		afterMs: {
			disconnected: seconds('DISCONNECTED_AFTER_SECONDS'),
			degraded: seconds('DEGRADED_AFTER_SECONDS'),
			update_failed: seconds('UPDATE_FAILED_AFTER_SECONDS'),
		},
		recoveredAfterMs: seconds('RECOVERED_AFTER_SECONDS'),
		outage: {
			minDevices: Number(env.OUTAGE_MIN_DEVICES),
			minPercent: Number(env.OUTAGE_MIN_PERCENT),
			windowMs: seconds('OUTAGE_WINDOW_SECONDS'),
		},
	};
	const interval = Math.max(10000, seconds('INTERVAL_SECONDS'));
	const events = new Set(list('EVENTS'));
	const only = new Set(list('FLEETS'));
	const except = new Set(list('EXCLUDE_FLEETS'));
	const named = (set, fleet) => set.has(fleet.slug) || set.has(fleet.app_name);

	// the redis client of the api image; the state outlives restarts of this pod there
	const redis = require('/usr/src/app/node_modules/redis').createClient({
		socket: { host: env.REDIS_HOST, port: Number(env.REDIS_PORT || 6379) },
	});
	redis.on('error', (e) => console.error('redis:', e.message));
	await redis.connect();
	const KEY = 'device-webhook:state';

	const get = async (path) => {
		const response = await fetch(`${env.API_URL}/v7/${path}`, {
			headers: { authorization: `Bearer ${env.API_KEY}` },
			signal: AbortSignal.timeout(30000),
		});
		if (!response.ok) throw new Error(`api ${response.status}`);
		return (await response.json()).d;
	};

	let state = JSON.parse((await redis.get(KEY)) || '{}');
	let known = 0;
	let lastRun = Date.now();
	const poll = async () => {
		const fleets = new Map((await get('application?$select=id,app_name,slug')).map((fleet) => [fleet.id, fleet]));
		const all = await get(
			'device?$select=id,uuid,device_name,overall_status,is_connected_to_vpn,api_heartbeat_state,update_status,' +
				'last_connectivity_event,changed_api_heartbeat_state_on__date,last_update_status_event,belongs_to__application',
		);
		// e.g. an api key without access: not the end of all outages
		if (!all.length && known) throw new Error('the api returned no devices');
		known = all.length;
		const devices = all.filter((device) => {
			const fleet = fleets.get(device.belongs_to__application?.__id);
			return fleet && (!only.size || named(only, fleet)) && !named(except, fleet);
		});
		const due = check(state, devices, fleets, Date.now(), options);
		await report(due, events, (event) => deliver(event, { url: env.WEBHOOK_URL, secret: env.WEBHOOK_SECRET }));
		await redis.set(KEY, JSON.stringify(state));
	};

	require('http')
		.createServer((_req, res) => {
			res.writeHead(Date.now() - lastRun < 5 * interval + 120000 ? 200 : 503);
			res.end();
		})
		.listen(Number(env.PORT || 8093));
	console.log(`checking the devices every ${interval / 1000} s, events: ${[...events].join(', ')}`);

	for (;;) {
		try {
			await poll();
		} catch (e) {
			console.error('poll failed:', e.cause?.code || e.message);
		}
		// also after a failed poll: a restart would not help when the api is down
		lastRun = Date.now();
		await new Promise((resolve) => setTimeout(resolve, interval));
	}
}

if (require.main === module) {
	process.on('SIGTERM', () => process.exit(0));
	main().catch((e) => {
		console.error(e.message);
		process.exit(1);
	});
}
