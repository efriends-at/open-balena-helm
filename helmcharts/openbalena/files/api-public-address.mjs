// k8s addition (api.publicAddress): store each device's public IP in "public address".
//
// open-balena-api works out the IP on every state poll (event 'get-state' of the device-state feature,
// ipAddress = req.ip behind TRUST_PROXY) but nothing in the open source api stores it; balenaCloud does
// that in its own code. Loaded with NODE_OPTIONS=--import into the api's worker processes: once the api
// itself loads the device-state feature, this listens on that same module instance. Only public
// (unicast) addresses are written, so a proxy address (no PROXY protocol on the entry) never lands in
// the field, and only when it changed. Any mismatch with the api's internals = a warning, no effect.
import cluster from 'node:cluster';
import os from 'node:os';
import { registerHooks } from 'node:module';

const APP = '/usr/src/app/';
const FEATURE = `file://${APP}src/features/device-state/index.ts`;
const log = (message) => console.log(`[public-address] ${message}`);

const isApiProcess = () => {
	if (!process.argv[1]?.startsWith(`${APP}index.js`)) return false;
	const workers = parseInt(process.env.NUM_WORKERS ?? '0', 10) || os.cpus().length;
	// with workers the primary only forks; the workers load the api
	return workers > 1 ? cluster.isWorker : true;
};

const start = async (feature) => {
	const [{ sbvrUtils, permissions }, { default: ipaddr }] = await Promise.all([
		import('@balena/pinejs'),
		import('ipaddr.js'),
	]);
	if (typeof feature.events?.on !== 'function' || !sbvrUtils?.api || !permissions?.root) {
		log('WARN: open-balena-api internals changed, public addresses are not stored');
		return;
	}
	const stored = new Map(); // device id -> last address written by this worker
	let failures = 0;
	feature.events.on('get-state', (deviceId, { ipAddress } = {}) => {
		let address;
		try {
			const parsed = ipaddr.process(String(ipAddress ?? ''));
			if (parsed.range() !== 'unicast') return;
			address = parsed.toString();
		} catch {
			return;
		}
		if (stored.get(deviceId) === address) return;
		// pinejs fills sbvrUtils.api.resin once the api has run its models, after this listener exists
		const resin = sbvrUtils.api.resin;
		if (!resin) return;
		stored.set(deviceId, address);
		resin
			.patch({
				resource: 'device',
				id: deviceId,
				passthrough: { req: permissions.root },
				options: { $filter: { $not: { public_address: address } } },
				body: { public_address: address },
			})
			.catch((error) => {
				stored.delete(deviceId);
				if (failures++ < 5) log(`WARN: device ${deviceId}: ${error?.message ?? error}`);
			});
	});
	log('storing device public addresses');
};

if (isApiProcess()) {
	let started = false;
	registerHooks({
		load(url, context, nextLoad) {
			const result = nextLoad(url, context);
			if (!started && url === FEATURE) {
				started = true;
				// the api evaluates the module right after loading it; importing it again waits for that
				setImmediate(() =>
					import(url)
						.then(start)
						.catch((error) => log(`WARN: not active: ${error?.message ?? error}`)),
				);
			}
			return result;
		},
	});
}
