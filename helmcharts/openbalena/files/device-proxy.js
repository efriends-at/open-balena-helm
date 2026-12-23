// Public device URLs for openBalena: https://devices.<dnsTld>/<uuid>/... -> port 80 of the device.
//
// openBalena has no public device URL service. This proxy accepts requests for devices.<dnsTld>
// (routed by haproxy), checks that the device has its public URL enabled (tag, see below) and
// is connected to the VPN, and forwards the request through the VPN
// tunnel (HTTP CONNECT <uuid>.balena:80) of the vpn service. The tunnel needs an api key that
// may access the device (an admin's named api key, see devicePublicUrls.apiKeySecret).
//
// Path prefix: /<uuid> is stripped before forwarding (X-Forwarded-Prefix: /<uuid>). Device web
// apps that use absolute paths (/static/...) are handled with a cookie: visiting /<uuid>/ sets
// it, and requests without a uuid in the path go to that device. Location headers are
// rewritten into the prefix. WebSockets (Upgrade) are passed through.
'use strict';
const http = require('http');
const net = require('net');

const API = process.env.API_URL; // https://api.<dnsTld>
const API_KEY = process.env.API_KEY;
const TUNNEL_HOST = process.env.TUNNEL_HOST; // vpn.<ns>.svc.cluster.local
const TUNNEL_PORT = Number(process.env.TUNNEL_PORT || 3128);
const PORT = Number(process.env.PORT || 8092);
// tunnel setup (CONNECT through the vpn) must answer within 20 s; after that a request may go quiet up
// to IDLE_TIMEOUT_SECONDS (device apps that compute for minutes before they answer, e.g. a network scan)
const CONNECT_TIMEOUT_MS = 20000;
const IDLE_TIMEOUT_MS = Number(process.env.IDLE_TIMEOUT_SECONDS || 600) * 1000;
const COOKIE = 'balena_device';
const UUID_RE = /^\/([0-9a-f]{32}|[0-9a-f]{62})(\/.*)?$/;

// openBalena has no "public device URL" flag (is_web_accessible is a constant false shim), so
// the switch is a tag: device tag <TAG>=true, or fleet tag <TAG>=true for all devices of the
// fleet. A device tag wins over the fleet tag (e.g. <TAG>=false on one device).
const TAG = process.env.TAG_KEY || 'public-url';
const truthy = (v) => /^(1|true|yes|on)$/i.test(String(v ?? '').trim());
const cache = new Map(); // uuid -> {at, state}
async function deviceState(uuid) {
	const hit = cache.get(uuid);
	if (hit && Date.now() - hit.at < 15000) return hit.state;
	const tagFilter = encodeURIComponent(`tag_key eq '${TAG}'`);
	const url =
		`${API}/v7/device?$filter=uuid%20eq%20'${uuid}'&$select=is_connected_to_vpn` +
		`&$expand=device_tag($select=value;$filter=${tagFilter}),` +
		`belongs_to__application($select=id;$expand=application_tag($select=value;$filter=${tagFilter}))`;
	const r = await fetch(url, { headers: { authorization: `Bearer ${API_KEY}` }, redirect: 'manual' });
	if (r.status !== 200) throw new Error(`api ${r.status}`);
	const d = (await r.json()).d?.[0];
	let state = 'unknown';
	if (d) {
		const deviceTag = d.device_tag?.[0]?.value;
		const fleetTag = d.belongs_to__application?.[0]?.application_tag?.[0]?.value;
		const enabled = deviceTag != null ? truthy(deviceTag) : truthy(fleetTag);
		state = !enabled ? 'private' : !d.is_connected_to_vpn ? 'offline' : 'ok';
	}
	cache.set(uuid, { at: Date.now(), state });
	return state;
}

// idleMs: after setup, close the tunnel when no data moved for that long (0: never, WebSockets; haproxy
// closes those after 1 h)
function tunnel(uuid, idleMs) {
	return new Promise((resolve, reject) => {
		const s = net.connect(TUNNEL_PORT, TUNNEL_HOST, () => {
			const auth = Buffer.from(`public-url:${API_KEY}`).toString('base64');
			s.write(`CONNECT ${uuid}.balena:80 HTTP/1.0\r\nProxy-Authorization: Basic ${auth}\r\n\r\n`);
		});
		let buf = '';
		const onData = (chunk) => {
			buf += chunk.toString('latin1');
			const end = buf.indexOf('\r\n\r\n');
			if (end < 0) return;
			s.removeListener('data', onData);
			const status = /^HTTP\/1\.[01] (\d{3})/.exec(buf)?.[1];
			if (status !== '200') { s.destroy(); return reject(new Error(`tunnel ${status || 'invalid response'}`)); }
			const rest = Buffer.from(buf.slice(end + 4), 'latin1');
			if (rest.length) s.unshift(rest);
			connected = true;
			s.setTimeout(idleMs);
			resolve(s);
		};
		s.on('data', onData);
		// stay for the socket's whole life: an error nobody listens to ends the process (reject does nothing
		// once the tunnel is open; its user has handlers of its own)
		s.on('error', reject);
		s.on('close', () => reject(new Error('tunnel closed')));
		let connected = false;
		s.setTimeout(CONNECT_TIMEOUT_MS);
		s.on('timeout', () => s.destroy(new Error(connected ? `device idle ${idleMs / 1000} s` : 'tunnel timeout')));
	});
}

function route(req) {
	const [path, query = ''] = req.url.split(/\?(.*)/s);
	const m = UUID_RE.exec(path);
	if (m) return { uuid: m[1], fromPath: true, rest: (m[2] || '/') + (query ? `?${query}` : ''), bare: m[2] == null };
	const c = /(?:^|;\s*)balena_device=([0-9a-f]{32}|[0-9a-f]{62})/.exec(req.headers.cookie || '');
	if (c) return { uuid: c[1], fromPath: false, rest: req.url };
}

function page(res, code, text) {
	res.writeHead(code, { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store' });
	res.end(`${text}\n`);
}

async function prepare(req) {
	const r = route(req);
	if (!r) return { error: [404, 'Unknown device. Use https://' + req.headers.host + '/<device uuid>/'] };
	const state = await deviceState(r.uuid);
	if (state === 'unknown' || state === 'private') return { error: [404, 'Device not found or public URL not enabled.'] };
	if (state === 'offline') return { error: [503, 'Device is offline.'] };
	return { r };
}

function forwardHeaders(req, r) {
	const h = { ...req.headers };
	h.host = `${r.uuid}.balena`;
	h['x-forwarded-proto'] = 'https';
	h['x-forwarded-host'] = req.headers.host;
	h['x-forwarded-prefix'] = `/${r.uuid}`;
	const xff = req.headers['x-forwarded-for'];
	h['x-forwarded-for'] = xff ? `${xff}, ${req.socket.remoteAddress}` : req.socket.remoteAddress;
	return h;
}

http
	.createServer(async (req, res) => {
		if (req.url === '/__healthz') return page(res, 200, 'ok');
		try {
			const { r, error } = await prepare(req);
			if (error) return page(res, ...error);
			if (r.bare) {
				res.writeHead(301, { location: `/${r.uuid}/` });
				return res.end();
			}
			const sock = await tunnel(r.uuid, IDLE_TIMEOUT_MS);
			const up = http.request({
				method: req.method,
				path: r.rest,
				headers: forwardHeaders(req, r),
				createConnection: () => sock,
			});
			up.on('response', (ur) => {
				const headers = { ...ur.headers };
				const loc = headers.location;
				if (typeof loc === 'string' && loc.startsWith('/') && !loc.startsWith('//') && !loc.startsWith(`/${r.uuid}/`)) {
					headers.location = `/${r.uuid}${loc}`;
				}
				if (r.fromPath) {
					const cookie = `${COOKIE}=${r.uuid}; Path=/; Secure; HttpOnly; SameSite=Lax`;
					headers['set-cookie'] = [].concat(headers['set-cookie'] || [], cookie);
				}
				res.writeHead(ur.statusCode, ur.statusMessage, headers);
				ur.pipe(res);
			});
			up.on('error', (e) => { if (!res.headersSent) page(res, 502, 'Device did not answer.'); console.error(r.uuid, e.message); });
			req.pipe(up);
		} catch (e) {
			console.error(e.message);
			if (!res.headersSent) page(res, 502, 'Device not reachable.');
		}
	})
	.on('upgrade', async (req, client, head) => {
		// from the start: the browser can be gone before the tunnel is open
		client.on('error', () => client.destroy());
		try {
			const { r, error } = await prepare(req);
			if (error || r.bare) return client.end(`HTTP/1.1 ${error ? error[0] : 404} \r\n\r\n`);
			const sock = await tunnel(r.uuid, 0);
			if (client.destroyed) return sock.destroy();
			const h = forwardHeaders(req, r);
			let raw = `${req.method} ${r.rest} HTTP/1.1\r\n`;
			for (const [k, v] of Object.entries(h)) for (const vv of [].concat(v)) raw += `${k}: ${vv}\r\n`;
			sock.write(raw + '\r\n');
			if (head?.length) sock.write(head);
			sock.pipe(client).pipe(sock);
			sock.on('error', () => client.destroy());
			client.on('error', () => sock.destroy());
		} catch (e) {
			console.error(e.message);
			client.end('HTTP/1.1 502 Bad Gateway\r\n\r\n');
		}
	})
	.listen(PORT, () => console.log(`device public URL proxy on :${PORT}`));
