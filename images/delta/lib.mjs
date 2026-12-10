// Pure parts of the delta server (tested in lib.test.mjs).
import crypto from 'node:crypto';

/** registry/repo[:tag][@sha256:digest] -> parts; null if it is not an image reference. */
export const parseRef = (ref) => {
  const m = /^([a-z0-9.-]+(?::[0-9]+)?)\/([a-z0-9._\/-]+?)(?::([\w][\w.-]{0,127}))?(?:@(sha256:[0-9a-f]{64}))?$/.exec(
    ref ?? '',
  );
  if (!m) return null;
  return { registry: m[1], repo: m[2], tag: m[3], digest: m[4] };
};

/** Where the delta src -> dest is stored: a tag in the destination's repository (devices may pull it). */
export const deltaRef = (src, dest) => {
  const d = parseRef(dest);
  const hash = crypto.createHash('sha256').update(`${src}\n${dest}`).digest('hex').slice(0, 16);
  return `${d.registry}/${d.repo}:delta-${hash}`;
};

const b64url = (s) => Buffer.from(s, 'base64url');

/**
 * Verify a registry token issued by the openBalena api (/auth/v1/token, ES256) and that it may pull
 * every repo in `repos`. Returns null when valid, else the reason.
 */
export const checkToken = (token, publicKey, repos, now = Date.now() / 1000) => {
  const parts = (token ?? '').split('.');
  if (parts.length !== 3) return 'malformed token';
  let header, payload;
  try {
    header = JSON.parse(b64url(parts[0]));
    payload = JSON.parse(b64url(parts[1]));
  } catch {
    return 'malformed token';
  }
  if (header.alg !== 'ES256') return `unsupported alg ${header.alg}`;
  const ok = crypto.verify(
    'sha256',
    Buffer.from(`${parts[0]}.${parts[1]}`),
    { key: publicKey, dsaEncoding: 'ieee-p1363' },
    b64url(parts[2]),
  );
  if (!ok) return 'bad signature';
  if (typeof payload.exp === 'number' && payload.exp < now) return 'token expired';
  if (typeof payload.nbf === 'number' && payload.nbf > now + 60) return 'token not yet valid';
  const access = Array.isArray(payload.access) ? payload.access : [];
  for (const repo of repos) {
    const grant = access.find((a) => a?.type === 'repository' && a?.name === repo);
    if (!grant?.actions?.includes('pull')) return `no pull access to ${repo}`;
  }
  return null;
};

/**
 * The Supervisor (User-Agent "Supervisor/...") understands the full protocol: 504 = still building, retry
 * later; other 4xx except 401 = fall back to a regular pull at once. Everyone else (balenaOS' host OS
 * updater: curl --fail under errexit) must get 200 {"name": ...}, an empty name meaning "no delta".
 */
export const isSupervisor = (userAgent) => /^Supervisor\//.test(userAgent ?? '');

/** HTTP answer for a delta state: {status, body}. state: ready | building | failed | invalid | denied. */
export const answer = (supervisor, state, name) => {
  if (state === 'ready') return { status: 200, body: { name } };
  if (!supervisor) return { status: 200, body: { name: '' } };
  if (state === 'building') return { status: 504, body: { message: 'delta is being generated, retry later' } };
  // 403/400 (not 401) make the Supervisor fall back to a regular pull instead of retrying forever
  if (state === 'denied') return { status: 403, body: { message: 'access denied' } };
  return { status: 400, body: { message: state === 'failed' ? 'delta generation failed' : 'no delta possible' } };
};
