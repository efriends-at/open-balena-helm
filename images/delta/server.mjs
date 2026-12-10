// Delta server for openBalena: balena-engine (v3) deltas, as balenaCloud's delta.<tld>.
//
// GET /api/v3/delta?src=<image>&dest=<image>, Authorization: Bearer <registry token of the device>
//   ready    -> 200 {"name": "<registry>/<dest repo>:delta-<hash>"}  (the device pulls that image)
//   missing  -> generation starts in the background; Supervisor: 504 (retries later),
//               others (host OS updater): 200 {"name": ""} = no delta, regular pull
//   failed   -> Supervisor: 400 (regular pull); retried after FAILURE_TTL
// Generation: pull src + dest from the registry as "builder", balena-engine /images/delta, push the
// delta into the dest repository, remove the local images. One build at a time.
import fs from 'node:fs';
import http from 'node:http';
import crypto from 'node:crypto';
import { answer, checkToken, deltaRef, isSupervisor, parseRef } from './lib.mjs';

const env = (name, fallback) => {
  const v = process.env[name] ?? fallback;
  if (v == null || v === '') throw new Error(`${name} is required`);
  return v;
};
const TLD = env('BALENA_TLD');
const REGISTRY = env('REGISTRY_HOST', `registry2.${TLD}`);
const BUILDER_TOKEN = env('TOKEN_AUTH_BUILDER_TOKEN');
const PUBKEY_FILE = env('TOKEN_AUTH_PUB_FILE', `/certs/private/api.${TLD}.pem`);
const ENGINE_SOCKET = env('ENGINE_SOCKET', '/var/run/balena-engine.sock');
const PORT = Number(env('PORT', '8080'));
const BUILD_TIMEOUT_MS = Number(env('BUILD_TIMEOUT_SECONDS', '1800')) * 1000;
const FAILURE_TTL_MS = Number(env('FAILURE_TTL_SECONDS', '3600')) * 1000;

const log = (...a) => console.log(new Date().toISOString(), ...a);
const registryAuth = Buffer.from(
  JSON.stringify({ username: 'builder', password: BUILDER_TOKEN, serveraddress: REGISTRY }),
)
  .toString('base64')
  .replace(/\+/g, '-')
  .replace(/\//g, '_'); // URL-safe WITH padding, as the docker CLI (Go base64.URLEncoding) sends it

// ---- balena-engine API over the unix socket ----

/** Request the engine; resolves {status, body}. JSON-lines streams (pull/push/delta) are checked for errors. */
const engine = (method, path, { auth = false, stream = false, signal } = {}) =>
  new Promise((resolve, reject) => {
    const req = http.request(
      {
        socketPath: ENGINE_SOCKET,
        method,
        path,
        signal,
        headers: auth ? { 'X-Registry-Auth': registryAuth } : {},
      },
      (res) => {
        let buf = '';
        let last = null;
        let error = null;
        res.setEncoding('utf8');
        res.on('data', (chunk) => {
          if (!stream) return void (buf += chunk);
          buf += chunk;
          let nl;
          while ((nl = buf.indexOf('\n')) >= 0) {
            const line = buf.slice(0, nl).trim();
            buf = buf.slice(nl + 1);
            if (!line) continue;
            try {
              const msg = JSON.parse(line);
              last = msg;
              if (msg.error || msg.errorDetail) error = msg.errorDetail?.message ?? msg.error;
            } catch {
              /* partial or non-JSON line */
            }
          }
        });
        res.on('end', () => {
          if (res.statusCode >= 400) return reject(new Error(`${method} ${path}: ${res.statusCode} ${buf.trim()}`));
          if (error) return reject(new Error(`${method} ${path}: ${error}`));
          resolve({ status: res.statusCode, body: stream ? last : buf });
        });
        res.on('error', reject);
      },
    );
    req.on('error', reject);
    req.end();
  });

const q = encodeURIComponent;

/** Pull like the docker CLI: repository in fromImage, digest or tag separately (a full ref there gives 404). */
const pull = (ref, signal) => {
  const r = parseRef(ref);
  const tag = r.digest ?? r.tag ?? 'latest';
  return engine('POST', `/images/create?fromImage=${q(`${r.registry}/${r.repo}`)}&tag=${q(tag)}`, {
    auth: true,
    stream: true,
    signal,
  });
};
const removeImage = (ref) => engine('DELETE', `/images/${q(ref)}?force=true`).catch(() => {});
const existsInRegistry = (ref) =>
  engine('GET', `/distribution/${q(ref)}/json`, { auth: true }).then(
    () => true,
    () => false,
  );

// ---- build queue ----

/** deltaRef -> {state: 'building'|'failed', at, error} (ready deltas are looked up in the registry) */
const jobs = new Map();
const queue = [];
let running = false;

const build = async ({ src, dest, ref }) => {
  const started = Date.now();
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), BUILD_TIMEOUT_MS);
  const { tag } = parseRef(ref);
  try {
    log(`build ${ref}: pull ${src}`);
    await pull(src, ac.signal);
    log(`build ${ref}: pull ${dest}`);
    await pull(dest, ac.signal);
    log(`build ${ref}: delta`);
    await engine('POST', `/images/delta?src=${q(src)}&dest=${q(dest)}&t=${q(ref)}`, {
      stream: true,
      signal: ac.signal,
    });
    log(`build ${ref}: push`);
    const name = ref.slice(0, ref.length - tag.length - 1);
    await engine('POST', `/images/${q(name)}/push?tag=${q(tag)}`, { auth: true, stream: true, signal: ac.signal });
    jobs.delete(ref);
    log(`build ${ref}: done in ${Math.round((Date.now() - started) / 1000)}s`);
  } catch (e) {
    const error = ac.signal.aborted ? `timeout after ${BUILD_TIMEOUT_MS / 1000}s` : e.message;
    jobs.set(ref, { state: 'failed', at: Date.now(), error });
    log(`build ${ref}: FAILED: ${error}`);
  } finally {
    clearTimeout(timer);
    // no local cache: the next delta pulls again (fast, same cluster), disk stays bounded
    await Promise.all([removeImage(ref), removeImage(src), removeImage(dest)]);
  }
};

const runQueue = async () => {
  if (running) return;
  running = true;
  while (queue.length) await build(queue.shift());
  running = false;
};

const enqueue = (src, dest, ref) => {
  jobs.set(ref, { state: 'building', at: Date.now() });
  queue.push({ src, dest, ref });
  log(`queued ${ref} (${src} -> ${dest}), ${queue.length} waiting`);
  runQueue();
};

// ---- HTTP ----

const readPublicKey = () => crypto.createPublicKey(fs.readFileSync(PUBKEY_FILE));

const deltaState = async (src, dest, authorization) => {
  const s = parseRef(src);
  const d = parseRef(dest);
  if (!s || !d || s.registry !== REGISTRY || d.registry !== REGISTRY) return { state: 'invalid', why: 'not our registry' };
  const token = /^Bearer\s+(\S+)$/i.exec(authorization ?? '')?.[1];
  const denied = token ? checkToken(token, readPublicKey(), [s.repo, d.repo]) : 'no token';
  if (denied) return { state: 'denied', why: denied };

  const ref = deltaRef(src, dest);
  const job = jobs.get(ref);
  if (job?.state === 'building') return { state: 'building', ref };
  if (job?.state === 'failed' && Date.now() - job.at < FAILURE_TTL_MS) return { state: 'failed', ref, why: job.error };
  if (await existsInRegistry(ref)) return { state: 'ready', ref };
  enqueue(src, dest, ref);
  return { state: 'building', ref };
};

const send = (res, status, body) => {
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(body));
};

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://delta');
  if (url.pathname === '/ping') {
    return engine('GET', '/_ping').then(
      () => res.end('OK'),
      (e) => send(res, 503, { message: `engine: ${e.message}` }),
    );
  }
  try {
    const supervisor = isSupervisor(req.headers['user-agent']);
    if (req.method !== 'GET' || !/^\/api\/v\d+\/delta$/.test(url.pathname)) return send(res, 404, { message: 'not found' });
    const src = url.searchParams.get('src');
    const dest = url.searchParams.get('dest');
    if (url.pathname !== '/api/v3/delta') {
      log(`v2 delta requested (${req.headers['user-agent']}): only v3 is supported, set BALENA_SUPERVISOR_DELTA_VERSION=3`);
      const a = answer(supervisor, 'invalid');
      return send(res, a.status, a.body);
    }
    const r = await deltaState(src, dest, req.headers.authorization);
    const a = answer(supervisor, r.state, r.ref);
    log(`${a.status} ${r.state}${r.why ? ` (${r.why})` : ''} ${supervisor ? 'supervisor' : req.headers['user-agent']} ${src} -> ${dest}`);
    send(res, a.status, a.body);
  } catch (e) {
    log(`error: ${e.message}`);
    // our own errors: never 502/504 (the Supervisor would wait forever); it falls back on 400
    const a = answer(isSupervisor(req.headers['user-agent']), 'failed');
    send(res, a.status, a.body);
  }
});

server.listen(PORT, () =>
  log(`delta server on :${PORT}, registry ${REGISTRY}, engine ${ENGINE_SOCKET}`),
);
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => server.close(() => process.exit(0)));
