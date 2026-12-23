// node --test helmcharts/tests/*.test.js
// The proxy runs as its own process here: a connection that breaks at any point must not end it.
'use strict';
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const http = require('node:http');
const net = require('node:net');
const path = require('node:path');
const test = require('node:test');

const UUID = 'a'.repeat(32);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const listen = (server) => new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server.address().port)));

// `onTunnel(socket)` plays the vpn's tunnel and the device behind it, from the CONNECT request on
async function start(t, { apiDelayMs = 0, onTunnel }) {
	const api = http.createServer(async (_req, res) => {
		await sleep(apiDelayMs);
		res.end(JSON.stringify({ d: [{ is_connected_to_vpn: 1, device_tag: [{ value: 'true' }] }] }));
	});
	const vpn = net.createServer((socket) => {
		socket.on('error', () => {});
		socket.once('data', () => onTunnel(socket));
	});
	const probe = net.createServer();
	const port = await listen(probe);
	await new Promise((resolve) => probe.close(resolve));
	const proxy = spawn(process.execPath, [path.join(__dirname, '../openbalena/files/device-proxy.js')], {
		env: {
			API_URL: `http://127.0.0.1:${await listen(api)}`,
			API_KEY: 'test',
			TUNNEL_HOST: '127.0.0.1',
			TUNNEL_PORT: String(await listen(vpn)),
			PORT: String(port),
		},
	});
	let output = '';
	proxy.stderr.on('data', (chunk) => (output += chunk));
	t.after(() => {
		proxy.kill();
		api.close();
		api.closeAllConnections();
		vpn.close();
	});
	await new Promise((resolve) => proxy.stdout.once('data', resolve));
	const alive = async () => {
		await sleep(200);
		assert.equal(proxy.exitCode, null, output);
		assert.equal((await fetch(`http://127.0.0.1:${port}/__healthz`)).status, 200);
	};
	const upgrade = () => {
		const client = net.connect(port, '127.0.0.1');
		client.on('error', () => {});
		client.write(`GET /${UUID}/ws HTTP/1.1\r\nHost: devices\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n`);
		return client;
	};
	return { port, alive, upgrade };
}

const established = 'HTTP/1.0 200 Connection established\r\n\r\n';

test('a browser that is gone while the device is looked up', async (t) => {
	let tunnelClosed;
	const closed = new Promise((resolve) => (tunnelClosed = resolve));
	const { alive, upgrade } = await start(t, {
		apiDelayMs: 200,
		onTunnel: (socket) => {
			socket.on('close', tunnelClosed);
			socket.write(established);
		},
	});
	const client = upgrade();
	await sleep(100);
	client.resetAndDestroy();
	await sleep(200);
	await alive();
	// no tunnel stays open for it; the timer keeps a failure from hanging the test
	assert.notEqual(await Promise.race([closed.then(() => 'closed'), sleep(1000).then(() => 'open')]), 'open');
});

test('a browser that is gone while the tunnel is set up', async (t) => {
	const { alive, upgrade } = await start(t, {
		onTunnel: (socket) => setTimeout(() => socket.write(established), 300),
	});
	const client = upgrade();
	await sleep(150);
	client.resetAndDestroy();
	await sleep(300);
	await alive();
});

test('a WebSocket whose browser or device breaks off', async (t) => {
	let device;
	const { alive, upgrade } = await start(t, {
		onTunnel: (socket) => {
			device = socket;
			socket.write(established);
		},
	});
	upgrade();
	await sleep(200);
	device.resetAndDestroy();
	await alive();
	const client = upgrade();
	await sleep(200);
	client.resetAndDestroy();
	await alive();
});

test('a tunnel that breaks right after it is open', async (t) => {
	const { alive, upgrade, port } = await start(t, {
		onTunnel: (socket) => socket.write(established, () => socket.resetAndDestroy()),
	});
	for (let i = 0; i < 10; i++) upgrade();
	await Promise.all(Array.from({ length: 10 }, () => fetch(`http://127.0.0.1:${port}/${UUID}/`).catch(() => {})));
	await alive();
});

test('a tunnel that is closed without an answer is reported at once', async (t) => {
	const { alive, port } = await start(t, { onTunnel: (socket) => socket.end() });
	const response = await fetch(`http://127.0.0.1:${port}/${UUID}/`, { signal: AbortSignal.timeout(3000) });
	assert.equal(response.status, 502);
	await alive();
});

test('a request reaches the device', async (t) => {
	const { port } = await start(t, {
		onTunnel: (socket) => {
			socket.once('data', () => socket.end('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi'));
			socket.write(established);
		},
	});
	const response = await fetch(`http://127.0.0.1:${port}/${UUID}/`);
	assert.equal(await response.text(), 'hi');
});
