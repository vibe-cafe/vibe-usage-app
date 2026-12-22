#!/usr/bin/env node
/**
 * Runs the published `@vibe-cafe/vibe-usage` CLI with this app's bundled Node.
 *
 * The app used to ship a *vendored* copy of the CLI, patched with Windows fixes
 * so a release never depended on how long an upstream merge took. Those fixes
 * now live upstream (vibe-usage 0.14.1: the cmd.exe `start` login, backslash
 * cwd splitting, and the `%LOCALAPPDATA%` Amp/OpenCode roots), so the copy is
 * gone and this bootstrap replaces it.
 *
 * It always resolves the registry's `latest` dist-tag — never a pinned version.
 * A pin rots silently and freezes users out of every CLI fix, which is the
 * policy the macOS app already follows. The resolved version is cached under
 * the app's own directory, so a run costs one small metadata request and the
 * package is only downloaded when `latest` actually moves.
 *
 * When `latest` cannot be resolved or fetched — the registry is unreachable,
 * answers with an error, or the new package will not download or install — the
 * newest complete version already in the cache runs instead, with one notice
 * line on stderr (`NOTICE_PREFIX`). Users on a flaky route to npm would
 * otherwise lose a whole sync to every dropped connection. This is a fallback,
 * not a pin: every run still asks for `latest` first and moves on as soon as
 * the registry answers. With nothing cached the launcher fails as it always
 * has, with the same messages.
 *
 * The registry is the one the user's `~/.npmrc` names, like `npx` would use
 * (`registryBase()`), so a user who pointed npm at a mirror keeps getting the
 * CLI from that mirror; with no such setting it is registry.npmjs.org.
 *
 * `src/index.js` is imported in-process rather than spawned: the CLI's entry
 * point is `run(process.argv.slice(2))`, so stdout/stderr and the exit code are
 * exactly what the parent already parses.
 *
 * Proxy: the app hands this process the proxy for its hosts as variables. An
 * HTTP proxy comes with `NODE_USE_ENV_PROXY=1`, and `fetch` follows it where
 * the runtime knows that switch (`fetchFollowsHttpProxy()`). An older system
 * Node ignores the switch, and a SOCKS proxy cannot be followed by `fetch`:
 * both would connect directly. In those cases the launcher routes each
 * request itself (`routedGet()`), every redirect again by its own address:
 * through its proxy with an HTTP or SOCKS5 CONNECT that names the host
 * (resolved by the proxy, never here), TLS on top for https; directly only to
 * a host on the bypass list or with no proxy set for its scheme. A proxy it
 * cannot follow (SOCKS4, an address that does not parse, any SOCKS under
 * Bun), an unreachable proxy, a refusal or a failed handshake is a network
 * failure, never a direct connection (SOCKS: vibe-usage-windows#207; HTTP on
 * an older Node: vibe-usage-app#315; the frozen-app exceptions approved by
 * the maintainer on 2026-12-16 and 2026-12-22).
 */
import { createHash } from 'node:crypto';
import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import tls from 'node:tls';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmdirSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { gunzipSync } from 'node:zlib';

const PACKAGE = '@vibe-cafe/vibe-usage';
const SCOPE = '@vibe-cafe';
const DEFAULT_REGISTRY = 'https://registry.npmjs.org';
const ENTRY = 'src/index.js';
/**
 * Prefix of the one line written when a cached version stands in for
 * `latest`. The app strips it before reading the CLI's own output and keeps
 * only the `stage=` word; it must never start with `vibe-usage launcher:`,
 * which means the CLI did not run at all.
 */
const NOTICE_PREFIX = 'vibe-usage launcher notice:';
/**
 * How long `latest` may take. The app ends a sync 120 s after starting this
 * process, so with a cached copy that can stand in the wait is cut short
 * enough to leave the CLI time to scan and upload: at most 10 + 15 s before
 * falling back, against a typical sync of about 20 s. The tarball is ~250 KB —
 * a few seconds on a working route; on a stalled one more waiting does not
 * help. With nothing cached there is no alternative, so the waits stay long.
 */
const METADATA_TIMEOUT_WITH_CACHE_MS = 10_000;
const METADATA_TIMEOUT_MS = 20_000;
const DOWNLOAD_TIMEOUT_WITH_CACHE_MS = 15_000;
const DOWNLOAD_TIMEOUT_MS = 120_000;
const CACHE_VERSIONS = 3;

/** Where the app keeps its own files; falls back to `~/.vibe-usage`. */
function cacheRoot() {
  const configured = process.env.VIBE_USAGE_CONFIG_DIR?.trim();
  return join(configured || join(homedir(), '.vibe-usage'), 'cli-cache');
}

function fail(message) {
  process.stderr.write(`vibe-usage launcher: ${message}\n`);
  process.exit(1);
}

/**
 * An unquoted npmrc value ends at the first `#` or `;` not escaped with `\`
 * (an inline comment); `\#`, `\;` and `\\` stand for the character itself.
 * The same walk as npm's `ini` parser, so `registry=https://… # 国内镜像` reads
 * as the address alone.
 */
function stripInlineComment(value) {
  let out = '';
  for (let i = 0; i < value.length; i++) {
    const c = value[i];
    if (c === '\\' && i + 1 < value.length) {
      const next = value[++i];
      out += next === '#' || next === ';' || next === '\\' ? next : c + next;
    } else if (c === '#' || c === ';') {
      break;
    } else {
      out += c;
    }
  }
  return out.trim();
}

/** `key=value` lines of an npmrc; the last assignment of a key wins, as in npm. */
function parseNpmrc(text) {
  const settings = new Map();
  for (const raw of text.replace(/^\uFEFF/, '').split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith('#') || line.startsWith(';')) continue;
    const eq = line.indexOf('=');
    if (eq <= 0) continue;
    let value = line.slice(eq + 1).trim();
    if (value.length >= 2 && (value[0] === '"' || value[0] === "'") && value.at(-1) === value[0]) {
      value = value.slice(1, -1);
    } else {
      value = stripInlineComment(value);
    }
    settings.set(line.slice(0, eq).trim(), value);
  }
  return settings;
}

const CREDENTIAL_FIELDS = new Set(['_auth', '_authToken', '_password', 'username', 'certfile', 'keyfile']);

/**
 * Whether the npmrc holds credentials for `host` (`//host/…:_authToken=…`), or
 * an unscoped one, which npm applies to the configured registry.
 */
function hasCredentials(settings, host) {
  for (const key of settings.keys()) {
    const separator = key.lastIndexOf(':');
    if (!CREDENTIAL_FIELDS.has(key.slice(separator + 1))) continue;
    if (separator < 0) return true;
    const scope = key.slice(0, separator);
    if (!scope.startsWith('//')) continue;
    try {
      if (new URL(`https:${scope}`).host === host) return true;
    } catch {
      // Not a registry key.
    }
  }
  return false;
}

/**
 * The registry to ask, read from `~/.npmrc` the way `npx` reads it:
 * `@vibe-cafe:registry`, else `registry`. Many users point npm at a mirror
 * (registry.npmmirror.com in mainland China) because their direct route to
 * registry.npmjs.org is slow or drops; asking the mirror they chose keeps their
 * first sync, when nothing is cached yet, from depending on that route. It is
 * the same trust `npx` already gives the setting.
 *
 * Only a plain `https:` URL is followed. The launcher sends no credentials, so a
 * registry the file holds credentials for (a private company registry) would
 * only answer 401 and is skipped; so are URLs with embedded credentials and
 * plain `http:`, whose answer anyone on the route could replace — including the
 * integrity it carries. Environment variables are not expanded the way npm
 * expands them: a value containing `${` counts as invalid and means the
 * official registry. Anything skipped, unreadable or absent means
 * registry.npmjs.org, as before. Proxy settings in the file are not read.
 */
function registryBase() {
  let settings;
  try {
    settings = parseNpmrc(readFileSync(join(homedir(), '.npmrc'), 'utf8'));
  } catch {
    return DEFAULT_REGISTRY;
  }
  const configured = settings.get(`${SCOPE}:registry`) ?? settings.get('registry');
  if (!configured || configured.includes('${')) return DEFAULT_REGISTRY;
  let url;
  try {
    url = new URL(configured);
  } catch {
    return DEFAULT_REGISTRY;
  }
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) {
    return DEFAULT_REGISTRY;
  }
  if (hasCredentials(settings, url.host)) return DEFAULT_REGISTRY;
  return `${url.origin}${url.pathname}`.replace(/\/+$/, '');
}

/**
 * A failure the launcher can name. `stage` is one of `network`, `registry`,
 * `download`, `install` (the same words the app's sync history uses); the
 * message is what `fail()` prints when no cached version can stand in, and the
 * app's sync history classifies those messages by their fixed beginnings.
 * Errors from Node itself keep their own text and get their stage from the
 * step that threw them (`resolvePackageDir`).
 */
class LauncherError extends Error {
  constructor(stage, message) {
    super(message);
    this.stage = stage;
  }
}

/**
 * `dist.tarball` as a URL to fetch. An absolute URL is used as it is. Some
 * registries answer the single-version endpoint with a path instead
 * (Nexus, e.g. repo.huaweicloud.com/repository/npm:
 * `/@vibe-cafe/vibe-usage/-/vibe-usage-0.15.15.tgz`, while its packument has
 * the full URL). Such a path is joined onto the registry the way npm's own
 * `npm-registry-fetch` joins a URL that does not parse: the registry with its
 * path kept, one leading `/` dropped. URL resolution against the registry
 * would drop the `/repository/npm` prefix and reach the wrong file. The
 * result stays on the registry's host, the route the app resolved the proxy
 * for.
 */
function tarballUrl(tarball, registry) {
  try {
    new URL(tarball);
    return tarball;
  } catch {
    return `${registry}/${tarball.trim().replace(/^\//, '')}`;
  }
}

/** The first proxy variable set, lowercase first as Node reads them; an empty value counts as unset. */
function firstSet(names) {
  for (const name of names) {
    const value = process.env[name]?.trim();
    if (value) return value;
  }
  return '';
}

/**
 * Whether `url` is on the bypass list, as the CLI reads it (`noProxyMatches()`
 * in its src/env-proxy.js): `*`; an exact host; `.example.com` /
 * `*.example.com` for subdomains; an entry with a port only for that port.
 */
function bypassed(url) {
  const host = url.hostname.toLowerCase().replace(/^\[|\]$/g, '');
  const port = url.port || (url.protocol === 'https:' ? '443' : '80');
  return firstSet(['no_proxy', 'NO_PROXY']).split(/[,\s]+/).filter(Boolean).some(raw => {
    if (raw === '*') return true;
    const entry = raw.toLowerCase();
    const bracketed = entry.match(/^\[([^\]]+)\](?::(\d+))?$/);
    const withPort = entry.match(/^([^:]+):(\d+)$/);
    const [name, entryPort] = bracketed ? [bracketed[1], bracketed[2] || ''] : withPort ? [withPort[1], withPort[2]] : [entry, ''];
    if (entryPort && entryPort !== port) return false;
    const suffix = name.startsWith('*.') ? name.slice(1) : name.startsWith('.') ? name : null;
    return suffix ? host.endsWith(suffix) : host === name;
  });
}

/**
 * Whether this runtime's `fetch` follows an HTTP proxy from the variables the
 * app sets: Bun does, and Node with `NODE_USE_ENV_PROXY=1` from 22.21 and 24.5
 * (never in 20 or 23). The same cutoff as the CLI's
 * `nodeHonoursEnvProxyFlag()`; `fetch` alone already did in 24.0–24.4, which
 * take the launcher's own way through the same proxy.
 */
function fetchFollowsHttpProxy() {
  if (process.versions.bun) return true;
  const [major, minor] = process.versions.node.split('.').map(Number);
  return major > 24 || (major === 24 && minor >= 5) || (major === 22 && minor >= 21);
}

/**
 * The proxy set for `protocol`, or ''. It is picked the way the CLI picks it:
 * for https `https_proxy`, `HTTPS_PROXY`, `all_proxy`, `ALL_PROXY`, then
 * `http_proxy`, `HTTP_PROXY`; for http the http ones and `ALL_PROXY`.
 */
function proxyValue(protocol) {
  return firstSet(protocol === 'https:'
    ? ['https_proxy', 'HTTPS_PROXY', 'all_proxy', 'ALL_PROXY', 'http_proxy', 'HTTP_PROXY']
    : ['http_proxy', 'HTTP_PROXY', 'all_proxy', 'ALL_PROXY']);
}

/** Whether `fetch` would not follow the proxy `value`, so the launcher has to. */
function leftToLauncher(value) {
  return value !== '' && (/^socks/i.test(value) || !fetchFollowsHttpProxy());
}

const PROXY_PORTS = { http: 80, https: 443, socks5: 1080, socks5h: 1080 };

/**
 * The proxy the launcher has to go through itself for `url`, or `null` to
 * leave it to `fetch`: no proxy, an HTTP proxy `fetch` follows, or a host on
 * the bypass list. A value without a scheme is an HTTP proxy. Anything but
 * HTTP and SOCKS5 throws: it is not followed, and nothing goes direct either.
 * The messages never quote the address, which can hold a password.
 */
function proxyFor(url) {
  const value = proxyValue(url.protocol);
  if (!leftToLauncher(value) || bypassed(url)) return null;
  let proxy;
  try {
    proxy = new URL(value.includes('://') ? value : `http://${value}`);
  } catch {
    throw new Error('the proxy address does not parse; not sent, to avoid a direct connection');
  }
  const scheme = proxy.protocol.replace(/:$/, '');
  if (!Object.hasOwn(PROXY_PORTS, scheme) || !proxy.hostname) {
    throw new Error(`cannot follow the ${scheme} proxy (only HTTP and SOCKS5); not sent, to avoid a direct connection`);
  }
  // The macOS app runs this same file under Bun when it finds no Node.js;
  // Bun's http client cannot be handed a tunnel (the CLI does not follow
  // SOCKS under Bun either).
  if (process.versions.bun) {
    throw new Error('cannot follow a SOCKS proxy under Bun; not sent, to avoid a direct connection');
  }
  return {
    scheme,
    host: proxy.hostname.replace(/^\[|\]$/g, ''),
    port: Number(proxy.port) || PROXY_PORTS[scheme],
    username: decodeURIComponent(proxy.username),
    password: decodeURIComponent(proxy.password),
  };
}

/**
 * A tunnel to `host:port` through `proxy`: HTTP CONNECT (RFC 9110), or SOCKS5
 * (RFC 1928, RFC 1929). An `https://` proxy (what the Windows app passes for a
 * PAC's `HTTPS host:port`) speaks HTTP CONNECT on TLS.
 */
function proxyConnect(proxy, host, port, track) {
  return new Promise((resolve, reject) => {
    if (Buffer.byteLength(host) > 255) return reject(new Error(`cannot name ${host} to the proxy`));
    const overHttp = proxy.scheme.startsWith('http');
    const overTls = proxy.scheme === 'https';
    const socket = overTls
      ? tls.connect({ host: proxy.host, port: proxy.port, servername: net.isIP(proxy.host) ? undefined : proxy.host })
      : net.connect({ host: proxy.host, port: proxy.port });
    track(socket);
    const methods = proxy.username ? [0x00, 0x02] : [0x00];
    let buffered = Buffer.alloc(0);
    let step = overHttp ? 'http' : 'methods';
    const cleanup = () => {
      socket.off('data', onData);
      socket.off('error', onError);
      socket.off('close', onClose);
    };
    const fail = message => {
      cleanup();
      socket.destroy();
      reject(new Error(`${overHttp ? 'HTTP' : 'SOCKS'} proxy ${proxy.host}:${proxy.port} ${message}`));
    };
    const onError = err => {
      cleanup();
      reject(err);
    };
    const onClose = () => fail('closed the connection');
    const done = () => {
      cleanup();
      socket.pause();
      // A late error on a socket no one listens to must not end the launcher.
      socket.on('error', () => {});
      resolve(socket);
    };
    const sendHttpConnect = () => {
      const authority = `${net.isIPv6(host) ? `[${host}]` : host}:${port}`;
      const credentials = Buffer.from(`${proxy.username}:${proxy.password}`).toString('base64');
      const authorization = proxy.username ? `Proxy-Authorization: Basic ${credentials}\r\n` : '';
      socket.write(`CONNECT ${authority} HTTP/1.1\r\nHost: ${authority}\r\n${authorization}\r\n`);
    };
    const sendConnect = () => {
      // The host's name, resolved by the proxy (ATYP 3); an IPv4 address as one.
      const name = Buffer.from(host);
      const address = net.isIPv4(host) ? [0x01, ...host.split('.').map(Number)] : [0x03, name.length, ...name];
      socket.write(Buffer.from([0x05, 0x01, 0x00, ...address, port >> 8, port & 0xff]));
      step = 'reply';
    };
    const take = n => {
      if (buffered.length < n) return null;
      const out = buffered.subarray(0, n);
      buffered = buffered.subarray(n);
      return out;
    };
    const advance = () => {
      while (true) {
        if (step === 'http') {
          const end = buffered.indexOf('\r\n\r\n');
          if (end < 0) return;
          const status = /^HTTP\/1\.\d (\d{3})/.exec(buffered.toString('latin1', 0, end))?.[1];
          if (!status) return fail('answered with a malformed reply');
          if (!status.startsWith('2')) return fail(`refused the connection to ${host}:${port} (status ${status})`);
          if (buffered.length > end + 4) return fail('sent data before the request');
          return done();
        } else if (step === 'methods') {
          const answer = take(2);
          if (!answer) return;
          if (answer[0] !== 0x05) return fail('is not a SOCKS5 proxy');
          if (answer[1] === 0x00) {
            sendConnect();
          } else if (answer[1] === 0x02 && proxy.username) {
            const user = Buffer.from(proxy.username);
            const password = Buffer.from(proxy.password);
            socket.write(Buffer.from([0x01, user.length, ...user, password.length, ...password]));
            step = 'auth';
          } else {
            return fail('accepts none of the offered sign-in methods');
          }
        } else if (step === 'auth') {
          const answer = take(2);
          if (!answer) return;
          if (answer[1] !== 0x00) return fail('refused the user name and password');
          sendConnect();
        } else {
          if (buffered.length < 5) return;
          if (buffered[0] !== 0x05) return fail('answered with a malformed reply');
          if (buffered[1] !== 0x00) return fail(`refused the connection to ${host}:${port} (reply ${buffered[1]})`);
          const size = { 1: 10, 3: 7 + buffered[4], 4: 22 }[buffered[3]];
          if (!size) return fail('answered with a malformed reply');
          if (buffered.length < size) return;
          if (buffered.length > size) return fail('sent data before the request');
          return done();
        }
      }
    };
    const onData = chunk => {
      buffered = Buffer.concat([buffered, chunk]);
      advance();
    };
    socket.once(overTls ? 'secureConnect' : 'connect', () => {
      if (overHttp) sendHttpConnect();
      else socket.write(Buffer.from([0x05, methods.length, ...methods]));
    });
    socket.on('data', onData);
    socket.on('error', onError);
    socket.on('close', onClose);
  });
}

/** TLS for `host` on a tunnel, verified as Node verifies any https request. */
function startTls(socket, host, track) {
  return new Promise((resolve, reject) => {
    const secure = tls.connect({ socket, host, servername: net.isIP(host) ? undefined : host, ALPNProtocols: ['http/1.1'] });
    track(secure);
    secure.once('secureConnect', () => {
      secure.off('error', reject);
      secure.on('error', () => {});
      resolve(secure);
    });
    secure.once('error', reject);
  });
}

/** One GET to `target` through `proxy`, within `ms`: `{ status, headers, body }`. */
function proxyRequest(target, proxy, ms) {
  return new Promise((resolve, reject) => {
    let current;
    const track = socket => {
      current = socket;
    };
    const timer = setTimeout(() => {
      current?.destroy();
      reject(Object.assign(new Error('The operation was aborted due to timeout'), { name: 'TimeoutError' }));
    }, ms);
    const settle = (fn, value) => {
      clearTimeout(timer);
      fn(value);
    };
    (async () => {
      const secure = target.protocol === 'https:';
      const host = target.hostname.replace(/^\[|\]$/g, '');
      const port = Number(target.port) || (secure ? 443 : 80);
      let socket = await proxyConnect(proxy, host, port, track);
      if (secure) socket = await startTls(socket, host, track);
      // No agent: the request runs on this socket alone, and closes it. The
      // headers `fetch` sends that matter here; no compression asked for.
      const request = (secure ? https : http).request(target, {
        createConnection: () => socket,
        defaultPort: secure ? 443 : 80,
        headers: { 'User-Agent': 'node', Accept: '*/*' },
      });
      // The tunnel was paused after the handshake; TLS takes it over for
      // https, plain http has to be let read again.
      request.on('socket', taken => taken.resume());
      request.on('response', response => {
        const chunks = [];
        response.on('data', chunk => chunks.push(chunk));
        response.on('end', () => settle(resolve, { status: response.statusCode, headers: response.headers, body: Buffer.concat(chunks) }));
        response.on('error', err => settle(reject, err));
      });
      request.on('error', err => settle(reject, err));
      request.end();
    })().catch(err => {
      current?.destroy();
      settle(reject, err);
    });
  });
}

/**
 * `fetch`, closing the connections it opened if it fails. On a timeout Node's
 * `fetch` drops the request but not the CONNECT it sent for it: behind a proxy
 * that never answers, that connection would keep this process alive for five
 * minutes, long after the CLI is done (vibe-usage-windows#214). It is closed
 * with an error because after a plain close Node 22.23 and 24.5 ask the proxy
 * again for the request already given up. Nothing else in this process
 * connects during the call, so only its own connections are closed; Bun
 * reports none here and closes them itself.
 */
async function fetchOrClose(url, init) {
  const open = new Set();
  const opened = ({ socket }) => {
    open.add(socket);
    socket.once('close', () => open.delete(socket));
  };
  subscribe('net.client.socket', opened);
  try {
    return await fetch(url, init);
  } catch (err) {
    for (const socket of open) {
      socket.on('error', () => {});
      socket.destroy(new Error('the launcher gave up on this request'));
    }
    throw err;
  } finally {
    unsubscribe('net.client.socket', opened);
  }
}

const REDIRECTS = new Set([301, 302, 303, 307, 308]);
const MAX_REDIRECTS = 3;

/**
 * GET `url`, following up to three redirects, within `timeoutMs` in all. Each
 * hop goes where its own address says: through its proxy, or by `fetch`, which
 * is not let follow a redirect to a host it would then reach directly.
 */
async function routedGet(url, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  let target = new URL(url);
  for (let hop = 0; ; hop++) {
    const proxy = proxyFor(target);
    const left = Math.max(deadline - Date.now(), 0);
    let response, location;
    if (proxy) {
      const { status, headers, body } = await proxyRequest(target, proxy, left);
      response = new Response([204, 205, 304].includes(status) ? null : body, { status });
      location = headers.location;
    } else {
      response = await fetchOrClose(target, { redirect: 'manual', signal: AbortSignal.timeout(left) });
      location = response.headers.get('location');
    }
    if (!REDIRECTS.has(response.status) || !location) return response;
    if (hop === MAX_REDIRECTS) throw new Error(`too many redirects for ${url}`);
    target = new URL(location, target);
    if (target.protocol !== 'https:' && target.protocol !== 'http:') throw new Error(`redirected to ${target.protocol} for ${url}`);
  }
}

/**
 * `fetch`, or `routedGet()` when a proxy is set that `fetch` would not follow.
 * A failure there reads like `fetch`'s own (`fetch failed: …`, the cause kept;
 * a timeout stays a `TimeoutError`), so the apps file it under network
 * problems as they do a blocked registry.
 */
async function get(url, timeoutMs) {
  if (!['https:', 'http:'].some(protocol => leftToLauncher(proxyValue(protocol)))) {
    return fetchOrClose(url, { signal: AbortSignal.timeout(timeoutMs) });
  }
  try {
    return await routedGet(url, timeoutMs);
  } catch (err) {
    if (err?.name === 'TimeoutError' || err?.message === 'fetch failed') throw err;
    throw new TypeError(`fetch failed: ${err?.message || err}`, { cause: err });
  }
}

/** Anything thrown here without a `stage` is a network failure. */
async function fetchLatest(timeoutMs) {
  const registry = registryBase();
  const res = await get(`${registry}/${PACKAGE}/latest`, timeoutMs);
  if (!res.ok) throw new LauncherError('registry', `registry returned ${res.status} for ${PACKAGE}@latest`);
  let manifest;
  try {
    manifest = await res.json();
  } catch (err) {
    // A captive portal or proxy page can answer 200 with HTML: a registry
    // problem for the fallback, while with nothing cached the original error
    // is still what gets printed. A dropped connection fails the body read
    // itself and stays a network failure.
    throw err?.name === 'SyntaxError' ? Object.assign(err, { stage: 'registry' }) : err;
  }
  if (typeof manifest?.version !== 'string' || typeof manifest?.dist?.tarball !== 'string') {
    throw new LauncherError('registry', `registry answered without a version/tarball for ${PACKAGE}@latest`);
  }
  return {
    version: manifest.version,
    tarball: tarballUrl(manifest.dist.tarball, registry),
    integrity: manifest.dist.integrity,
  };
}

/** `<cache>/<version>/package` when that version is fully installed. */
function cachedPackage(version) {
  const dir = join(cacheRoot(), version);
  return existsSync(join(dir, 'complete')) && existsSync(join(dir, 'package', ENTRY))
    ? join(dir, 'package')
    : null;
}

const SEMVER = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/;

/** Highest first; a release beats a prerelease of the same number. */
function compareVersions(a, b) {
  const [, ...pa] = SEMVER.exec(a);
  const [, ...pb] = SEMVER.exec(b);
  for (let i = 0; i < 3; i++) {
    const diff = Number(pb[i]) - Number(pa[i]);
    if (diff !== 0) return diff;
  }
  if (!pa[3] !== !pb[3]) return pa[3] ? 1 : -1;
  return (pb[3] ?? '').localeCompare(pa[3] ?? '');
}

/**
 * Complete cache entries, newest first. Ignore staging and partial installs.
 */
function cachedVersions() {
  let names;
  try {
    names = readdirSync(cacheRoot());
  } catch {
    return [];
  }
  return names
    .filter(name => SEMVER.test(name))
    .sort(compareVersions)
    .filter(name => cachedPackage(name));
}

// Sync, quota and config commands are independent processes. Publish the
// selected version before checking its files, and keep it until Node exits:
// the CLI can import modules long after its entry point has loaded.
function runningVersions() {
  const versions = new Set();
  for (const name of readdirSync(cacheRoot())) {
    const match = /^\.running-([1-9]\d*)-(.+)$/.exec(name);
    if (!match) continue;
    try {
      process.kill(Number(match[1]), 0);
    } catch (err) {
      if (err.code === 'ESRCH') {
        rmSync(join(cacheRoot(), name), { force: true });
        continue;
      }
      if (err.code !== 'EPERM') throw err;
    }
    versions.add(match[2]);
  }
  return versions;
}

function holdVersion(version) {
  if (!SEMVER.test(version)) return true; // Only version-named entries can be pruned.
  const marker = join(cacheRoot(), `.running-${process.pid}-${version}`);
  try {
    mkdirSync(cacheRoot(), { recursive: true });
    writeFileSync(marker, '');
  } catch (err) {
    // A read-only cache can still run and cannot be pruned by this user.
    return ['EROFS', 'EACCES', 'EPERM'].includes(err.code);
  }
  process.once('exit', () => {
    try { rmSync(marker, { force: true }); } catch {}
  });
  // Each cleaner creates an empty destination parent before reading the run
  // markers. If it already read them, removing that parent vetoes its rename.
  // If the rename won, the parent is nonempty and the cache lookup sees a miss.
  let entries;
  try {
    entries = readdirSync(cacheRoot(), { withFileTypes: true });
  } catch {
    return false;
  }
  for (const entry of entries) {
    if (!entry.isDirectory() || !entry.name.startsWith('.pruning-')) continue;
    try {
      rmdirSync(join(cacheRoot(), entry.name, version));
    } catch (err) {
      if (!['ENOENT', 'ENOTEMPTY', 'EEXIST'].includes(err.code)) return false;
    }
  }
  return true;
}

function pruneCache(installed) {
  let retired;
  try {
    const old = cachedVersions().filter(version => version !== installed).slice(CACHE_VERSIONS - 1);
    if (!old.length) return;
    retired = mkdtempSync(join(cacheRoot(), '.pruning-'));
    for (const version of old) mkdirSync(join(retired, version));
    const inUse = runningVersions();
    for (const version of old) {
      if (inUse.has(version)) continue;
      try {
        renameSync(join(cacheRoot(), version), join(retired, version, 'old'));
      } catch {
        // A new reader vetoed the move, another cleaner won, or a file is locked.
      }
    }
  } catch {
    // Cache housekeeping is best effort. Run the installed CLI even if it fails.
  } finally {
    if (retired) {
      try { rmSync(retired, { recursive: true, force: true }); } catch {}
    }
  }
}

/** One line, no stack: the notice is for people reading the sync log. */
function shortReason(err) {
  const message = String(err?.message || err).split('\n')[0];
  const code = err?.cause?.code;
  return (code && !message.includes(code) ? `${message}: ${code}` : message).slice(0, 200);
}

/**
 * `latest` is out of reach at `stage`: run the newest cached version, or fail
 * with the same text as before when there is none.
 */
function fallBackToCache(stage, err) {
  for (const version of cachedVersions()) {
    if (!holdVersion(version)) continue;
    const dir = cachedPackage(version);
    if (!dir) continue;
    process.stderr.write(
      `${NOTICE_PREFIX} stage=${stage}; running cached ${PACKAGE}@${version} because latest is unavailable (${shortReason(err)})\n`,
    );
    return dir;
  }
  fail(err instanceof LauncherError ? err.message : err?.stack || String(err));
}

/** Minimal ustar reader — enough for an `npm pack` tarball, no dependency. */
function extractTar(gz, destination) {
  const buffer = gunzipSync(gz);
  let offset = 0;
  let longName = null;
  while (offset + 512 <= buffer.length) {
    const header = buffer.subarray(offset, offset + 512);
    // Two zero blocks end the archive; anything else here is padding.
    if (header.every(byte => byte === 0)) break;
    const read = (start, length) => header.subarray(start, start + length).toString('utf8').replace(/\0.*$/, '');
    const size = parseInt(read(124, 12).trim() || '0', 8) || 0;
    const type = read(156, 1);
    const prefix = read(345, 155);
    const name = longName ?? (prefix ? `${prefix}/${read(0, 100)}` : read(0, 100));
    longName = null;
    const body = buffer.subarray(offset + 512, offset + 512 + size);
    offset += 512 + Math.ceil(size / 512) * 512;

    if (type === 'L') { // GNU long name: the body names the next entry.
      longName = body.toString('utf8').replace(/\0.*$/, '');
      continue;
    }
    if (type === 'x' || type === 'g' || type === 'K') continue; // pax metadata
    if (!name || name.includes('..') || name.startsWith('/')) continue;
    const target = join(destination, name);
    if (type === '5' || name.endsWith('/')) {
      mkdirSync(target, { recursive: true });
    } else if (type === '0' || type === '\0' || type === '') {
      mkdirSync(dirname(target), { recursive: true });
      writeFileSync(target, body);
    }
  }
}

/** The verified tarball bytes; any failure here is the `download` stage. */
async function downloadTarball(version, tarball, integrity, timeoutMs) {
  const hashes = typeof integrity === 'string' ? integrity.split(/\s+/).filter(hash => hash.startsWith('sha512-')) : [];
  if (hashes.length === 0) {
    throw new LauncherError('download', `download failed (missing sha512 integrity) for ${PACKAGE}@${version}`);
  }
  const res = await get(tarball, timeoutMs);
  if (!res.ok) throw new LauncherError('download', `download failed (${res.status}) for ${PACKAGE}@${version}`);
  const bytes = Buffer.from(await res.arrayBuffer());
  const digest = createHash('sha512').update(bytes).digest('base64');
  if (!hashes.includes(`sha512-${digest}`)) {
    throw new LauncherError('download', `integrity mismatch for ${PACKAGE}@${version}`);
  }
  return bytes;
}

/** Unpacks into the cache; any failure here is the `install` stage. */
function install(version, bytes) {
  const target = join(cacheRoot(), version);
  // A sync from the scheduler, a manual sync and a quota fetch can all start at
  // once, so the tree is built in a private staging directory and moved into
  // place with a single atomic rename. Extracting straight into `target` would
  // let one process delete the version directory while another is writing it.
  const staging = join(
    cacheRoot(),
    `.staging-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2)}`,
  );
  mkdirSync(cacheRoot(), { recursive: true });
  rmSync(staging, { recursive: true, force: true });
  mkdirSync(staging, { recursive: true });
  try {
    // `npm pack` names every entry `package/…`, so the archive itself provides
    // that level — extracting into an extra `package/` would nest it twice.
    extractTar(bytes, staging);
    if (!existsSync(join(staging, 'package', ENTRY))) {
      throw new LauncherError('install', `${PACKAGE}@${version} did not contain ${ENTRY}`);
    }
    // Written before the rename, so a version directory that exists is complete.
    writeFileSync(join(staging, 'complete'), version);
    try {
      renameSync(staging, target);
    } catch (err) {
      // Losing the race is not an error: the winner's copy is byte-identical
      // (same tarball, same verified digest) and already complete.
      if (!existsSync(join(target, 'complete'))) {
        throw new LauncherError('install', `could not install ${PACKAGE}@${version}: ${err?.message || err}`);
      }
    }
  } finally {
    rmSync(staging, { recursive: true, force: true });
  }
  return join(target, 'package');
}

/**
 * The package directory to run. Only resolving and fetching `latest` may fall
 * back to the cache — never the CLI run itself, which must happen once.
 */
async function resolvePackageDir() {
  const hasCache = cachedVersions().length > 0;
  let latest;
  try {
    latest = await fetchLatest(hasCache ? METADATA_TIMEOUT_WITH_CACHE_MS : METADATA_TIMEOUT_MS);
  } catch (err) {
    return fallBackToCache(err?.stage ?? 'network', err);
  }
  const { version, tarball, integrity } = latest;
  if (cachedPackage(version) && holdVersion(version)) {
    const cached = cachedPackage(version);
    if (cached) return cached;
  }
  let bytes;
  try {
    bytes = await downloadTarball(
      version,
      tarball,
      integrity,
      hasCache ? DOWNLOAD_TIMEOUT_WITH_CACHE_MS : DOWNLOAD_TIMEOUT_MS,
    );
  } catch (err) {
    return fallBackToCache(err?.stage ?? 'download', err);
  }
  try {
    if (!holdVersion(version)) {
      throw new LauncherError('install', `could not install ${PACKAGE}@${version}: could not hold cache version in use`);
    }
    const dir = install(version, bytes);
    pruneCache(version);
    return dir;
  } catch (err) {
    return fallBackToCache(err?.stage ?? 'install', err);
  }
}

/**
 * The launcher's own work (resolving, downloading, installing and loading the
 * CLI) fails through `fail()`, whose prefix tells the app that the CLI never
 * ran. Once `run()` has started, an exception is the CLI's own: it is printed
 * the way Node prints an uncaught error, without the launcher prefix, so the
 * app records an ordinary CLI failure with its exit code instead of a startup
 * failure (vibe-cafe/vibe-usage-windows#34). The CLI may already have scanned
 * or uploaded by then.
 */
async function main() {
  const packageDir = await resolvePackageDir();
  const { run } = await import(pathToFileURL(join(packageDir, ENTRY)).href);
  try {
    await run(process.argv.slice(2));
  } catch (err) {
    process.stderr.write(`${err?.stack || String(err)}\n`);
    process.exit(1);
  }
}

main().catch(err => fail(err?.stack || String(err)));
