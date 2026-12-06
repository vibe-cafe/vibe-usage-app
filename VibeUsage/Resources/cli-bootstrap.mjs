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
 */
import { createHash } from 'node:crypto';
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

/** Anything thrown here without a `stage` is a network failure. */
async function fetchLatest(timeoutMs) {
  const registry = registryBase();
  const res = await fetch(`${registry}/${PACKAGE}/latest`, { signal: AbortSignal.timeout(timeoutMs) });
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
  const res = await fetch(tarball, { signal: AbortSignal.timeout(timeoutMs) });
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
