// Sets the "What to Test" notes of the TestFlight build release-ios.sh
// just uploaded (release.yml's `ios` job, #466, and
// apple-testflight.yml): the changes since the previous TestFlight build
// that ship in the iPad and iPhone app (#513). Each build's notes end with the
// commit it was built from ("Built from <sha>."), so the next run reads
// the previous build's notes to know where to start; without one it
// starts at the last `v*` tag. Nothing else keeps state.
//
//   VERSION, BUILD_NUMBER       the build, as release-ios.sh set them
//   APPSTORE_API_KEY_P8         App Store Connect API key, base64
//   APPSTORE_API_KEY_ID
//   APPSTORE_API_ISSUER_ID
//
// `node scripts/testflight-notes.mjs --print [<since>]` prints the notes
// for HEAD since <since> (default: the last `v*` tag) without calling
// App Store Connect.
import { execFileSync } from 'node:child_process';
import { createPrivateKey, sign } from 'node:crypto';
import { pathToFileURL } from 'node:url';

const API = 'https://api.appstoreconnect.apple.com/v1';
const BUNDLE_ID = 'com.ganymede-server.Ganymede';
const LOCALE = 'en-US';
// App Store Connect's limit for the notes (`whatsNew`).
export const MAX_LENGTH = 4000;
const MARKER = /^Built from ([0-9a-f]{7,40})\.$/m;

/** The commit a build's notes say it was built from, or null. */
export function builtFrom(notes) {
  return MARKER.exec(notes ?? '')?.[1] ?? null;
}

/**
 * Whether a change with these changed files ships in the iPad and iPhone
 * app: the web app's sources and assets, the bundled example notebooks,
 * the Swift app's sources, resources and project, and the dependencies.
 * Tests, CI, scripts and docs don't (#513).
 */
export function shipsInApp(files) {
  return files.some(
    f =>
      !/(^|\/)(test|tests|Tests|__tests__)\/|\.test\.[cm]?[jt]sx?$/.test(f) &&
      // The macOS app's resources and its Quick Look extensions.
      !/^apple\/(Resources\/macOS|Sources\/QuickLook)\//.test(f) &&
      // A package's docs and build scripts (packages/device, #560).
      !/^packages\/[^/]+\/(docs|scripts)\/|^packages\/.*\.md$/.test(f) &&
      /^(src|public|examples|packages)\/|^(index|kernel|preview)\.html$|^vite\.config\.ts$|^package(-lock)?\.json$|^apple\/(Sources|Resources)\/|^apple\/(project\.yml|Package\.resolved)$/.test(
        f,
      ),
  );
}

/**
 * The subjects of the changes a tester can see: changes that ship in the
 * app (shipsInApp), without dependency bumps, release commits, and
 * changes to the Mac app only (titles starting "Mac"). `files` is null when the changed files
 * are unknown, and the change is kept.
 */
export function appChanges(changes) {
  return changes
    .filter(({ subject, files }) => {
      if (/^Bump /.test(subject) || /^Release v?\d/.test(subject)) return false;
      // "Mac: ...", "Mac app ...", but not "Mac and iPad: ...".
      if (/^Mac\b(?!\s*(and|&|\/|,))/.test(subject)) return false;
      return files === null || shipsInApp(files);
    })
    .map(c => c.subject);
}

/**
 * The notes: a heading naming where the list starts, one line per
 * subject, and the commit marker. The list is cut to fit MAX_LENGTH.
 */
export function formatNotes({ since, subjects, head }) {
  const changes = subjects.map(s => `- ${s}`);
  const heading = since ? `Changes since ${since}:` : 'Changes:';
  const footer = `Built from ${head.slice(0, 12)}.`;
  if (!changes.length) changes.push('- No changes to the app.');

  const fits = lines => [heading, ...lines, '', footer].join('\n').length <= MAX_LENGTH;
  const more = shown => `- and ${changes.length - shown.length} more`;
  let shown = changes;
  if (!fits(shown)) {
    do shown = shown.slice(0, -1);
    while (shown.length && !fits([...shown, more(shown)]));
    shown = [...shown, more(shown)];
  }
  return [heading, ...shown, '', footer].join('\n');
}

function git(args, cwd) {
  return execFileSync('git', args, {
    cwd,
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'ignore'],
  }).trim();
}

/** Whether `sha` is a commit in this clone and an ancestor of HEAD. */
function isAncestor(sha) {
  try {
    execFileSync('git', ['merge-base', '--is-ancestor', sha, 'HEAD'], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

/**
 * The newest `v*` tag before HEAD. Described from HEAD^ so that on a
 * release tag run the tag on HEAD itself doesn't count.
 */
export function lastTag(cwd) {
  try {
    return git(['describe', '--tags', '--abbrev=0', '--match', 'v*', 'HEAD^'], cwd);
  } catch {
    return null;
  }
}

/**
 * One change per entry on main's first-parent history, from `git log
 * --format=%H%x1f%s%x1f%b%x1e` output: its commit and subject, a squash
 * commit's subject, or for a "Merge pull request #N from ..." commit its
 * PR title (the body's first line) and number, as cliff.toml does.
 */
export function parseLog(out) {
  return out
    .split('\x1e')
    .map(entry => entry.trim())
    .filter(Boolean)
    .map(entry => {
      const [sha, subject, body = ''] = entry.split('\x1f');
      const merge = /^Merge pull request #(\d+) /.exec(subject);
      const title = body.trim().split('\n')[0]?.trim();
      return { sha, subject: merge && title ? `${title} (#${merge[1]})` : subject };
    });
}

/**
 * The files of a change that belong to the apps, in the paths shipsInApp
 * reads: `apps/web/x` as `x` and `apps/apple/x` as `apple/x`. The repository
 * also holds the server and its docs (#1191); a change to those alone is
 * not a change to the app, and gets an empty list.
 */
export function appPaths(files) {
  return files.flatMap(f => {
    if (f.startsWith('apps/web/')) return [f.slice('apps/web/'.length)];
    if (f.startsWith('apps/apple/')) return [`apple/${f.slice('apps/apple/'.length)}`];
    return [];
  });
}

/**
 * The files a first-parent change touched: a squash commit's, or
 * everything a merge commit brought in. Null when git can't say (a root
 * commit).
 */
export function changedFiles(sha, cwd) {
  try {
    return appPaths(
      git(
        ['-c', 'core.quotePath=false', 'diff', '--no-renames', '--name-only', `${sha}^1`, sha],
        cwd,
      )
        .split('\n')
        .filter(Boolean),
    );
  } catch {
    return null;
  }
}

// A merge of main into a branch, as git words it. "Merge pull request"
// entries don't match.
const MAIN_MERGE = /^Merge (branch 'main'|remote-tracking branch 'origin\/main')(?= |$)/;

/**
 * Changes from `base` (exclusive) to HEAD, newest first; the last 30
 * without a base. A merge of main into a branch is replaced by main's own
 * first-parent changes that it brought in, so a branch build's notes name
 * them; each commit is listed once.
 */
export function changesSince(base, cwd) {
  const limit = base ? [] : ['-30'];
  const log = range =>
    parseLog(
      git(['log', '--first-parent', '--format=%H%x1f%s%x1f%b%x1e', ...limit, ...range], cwd),
    );
  const isMerge = sha => git(['rev-list', '--parents', '-1', sha], cwd).split(' ').length > 2;
  const seen = new Set();
  const changes = [];
  const add = commits => {
    for (const { sha, subject } of commits) {
      if (seen.has(sha)) continue;
      seen.add(sha);
      if (MAIN_MERGE.test(subject) && isMerge(sha)) {
        // Without a base, only what the merge brought in: main's older
        // commits are reached below it.
        add(log([`${base ?? `${sha}^1`}..${sha}^2`]));
      } else {
        changes.push({ subject, files: changedFiles(sha, cwd) });
      }
    }
  };
  add(log([base ? `${base}..HEAD` : 'HEAD']));
  return base ? changes : changes.slice(0, 30);
}

/**
 * An App Store Connect API token (ES256 JWT). It lasts 10 minutes, half
 * Apple's 20-minute limit, so a runner clock ahead of Apple's still
 * passes; a fresh one is signed for every call.
 */
export function token({ keyP8, keyId, issuerId, now = Date.now() }) {
  const key = createPrivateKey(Buffer.from(keyP8, 'base64').toString('utf8'));
  const iat = Math.floor(now / 1000);
  const part = obj => Buffer.from(JSON.stringify(obj)).toString('base64url');
  const input = `${part({ alg: 'ES256', kid: keyId, typ: 'JWT' })}.${part({
    iss: issuerId,
    iat,
    exp: iat + 600,
    aud: 'appstoreconnect-v1',
  })}`;
  const sig = sign('sha256', Buffer.from(input), { key, dsaEncoding: 'ieee-p1363' });
  return `${input}.${sig.toString('base64url')}`;
}

/** A client for the few App Store Connect calls this needs. */
export function client({
  keyP8,
  keyId,
  issuerId,
  fetch = globalThis.fetch,
  retries = [5_000, 10_000, 20_000],
  wait = ms => new Promise(r => setTimeout(r, ms)),
}) {
  // Each call times out after 30 seconds. A network error, a timeout, a
  // 429 or a 5xx is retried up to 3 times, 5, 10 and 20 seconds apart, so
  // one hiccup during the wait doesn't lose the notes.
  async function call(method, path, body) {
    for (let attempt = 0; ; attempt++) {
      let res;
      try {
        res = await fetch(`${API}${path}`, {
          method,
          headers: {
            authorization: `Bearer ${token({ keyP8, keyId, issuerId })}`,
            ...(body ? { 'content-type': 'application/json' } : {}),
          },
          body: body ? JSON.stringify(body) : undefined,
          signal: AbortSignal.timeout(30_000),
        });
      } catch (err) {
        if (attempt < retries.length) {
          await wait(retries[attempt]);
          continue;
        }
        throw new Error(`${method} ${path}: ${err.message}`, { cause: err });
      }
      const text = await res.text();
      if ((res.status === 429 || res.status >= 500) && attempt < retries.length) {
        await wait(retries[attempt]);
        continue;
      }
      if (!res.ok) throw new Error(`${method} ${path}: ${res.status} ${text}`);
      return text ? JSON.parse(text) : null;
    }
  }

  return {
    async appId() {
      const q = new URLSearchParams({ 'filter[bundleId]': BUNDLE_ID });
      const { data } = await call('GET', `/apps?${q}`);
      const app = data.find(a => a.attributes?.bundleId === BUNDLE_ID);
      if (!app) throw new Error(`no app with bundle ID ${BUNDLE_ID}`);
      return app.id;
    },

    /** The build with this version and build number, or null. */
    async build(appId, version, buildNumber) {
      const q = new URLSearchParams({
        'filter[app]': appId,
        'filter[preReleaseVersion.version]': version,
        'filter[version]': buildNumber,
      });
      const { data } = await call('GET', `/builds?${q}`);
      return data[0] ?? null;
    },

    /** Recent builds, newest upload first, each with its notes. */
    async recentBuilds(appId) {
      const q = new URLSearchParams({
        'filter[app]': appId,
        sort: '-uploadedDate',
        limit: '20',
        include: 'betaBuildLocalizations',
      });
      const { data, included = [] } = await call('GET', `/builds?${q}`);
      const notes = new Map(
        included
          .filter(r => r.type === 'betaBuildLocalizations')
          .map(r => [r.id, r.attributes?.whatsNew ?? '']),
      );
      return data.map(b => ({
        id: b.id,
        number: b.attributes.version,
        uploaded: b.attributes.uploadedDate,
        notes: (b.relationships?.betaBuildLocalizations?.data ?? [])
          .map(r => notes.get(r.id) ?? '')
          .join('\n'),
      }));
    },

    /**
     * Sets the "What to Test" notes for LOCALE, creating the localization
     * if needed. The API calls them `whatsNew` (#498). The answer must
     * carry notes, so a field the API dropped fails here; the text isn't
     * compared, since the API may normalize whitespace or line endings.
     */
    async setWhatToTest(buildId, whatsNew) {
      const { data } = await call('GET', `/builds/${buildId}/betaBuildLocalizations`);
      const existing = data.find(l => l.attributes.locale === LOCALE);
      const written = existing
        ? await call('PATCH', `/betaBuildLocalizations/${existing.id}`, {
            data: { type: 'betaBuildLocalizations', id: existing.id, attributes: { whatsNew } },
          })
        : await call('POST', '/betaBuildLocalizations', {
            data: {
              type: 'betaBuildLocalizations',
              attributes: { locale: LOCALE, whatsNew },
              relationships: { build: { data: { type: 'builds', id: buildId } } },
            },
          });
      if (!written?.data?.attributes?.whatsNew) {
        throw new Error(`build ${buildId}: App Store Connect kept no notes`);
      }
    },
  };
}

/**
 * Where the notes start: the commit in the newest earlier build's notes
 * that this clone has as an ancestor of HEAD, else the last `v*` tag.
 */
export function previousPoint(
  builds,
  current,
  { isAncestor: ancestor = isAncestor, tag = lastTag } = {},
) {
  for (const b of builds) {
    if (b.id === current.id) continue;
    // The dates carry local offsets, so compare them as times.
    const now = Date.parse(current.attributes?.uploadedDate ?? '');
    if (now && Date.parse(b.uploaded) > now) continue;
    const sha = builtFrom(b.notes);
    if (sha && ancestor(sha)) return { base: sha, since: `build ${b.number} (${sha.slice(0, 7)})` };
  }
  const t = tag();
  return t ? { base: t, since: t } : { base: null, since: null };
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function main() {
  const args = process.argv.slice(2);
  const head = git(['rev-parse', 'HEAD']);
  if (args[0] === '--print') {
    const since = args[1] ?? lastTag();
    console.log(formatNotes({ since, subjects: appChanges(changesSince(since)), head }));
    return;
  }

  const env = name => {
    const v = process.env[name];
    if (!v) throw new Error(`${name} is not set`);
    return v;
  };
  const version = env('VERSION');
  const buildNumber = process.env.BUILD_NUMBER || '1';
  const asc = client({
    keyP8: env('APPSTORE_API_KEY_P8'),
    keyId: env('APPSTORE_API_KEY_ID'),
    issuerId: env('APPSTORE_API_ISSUER_ID'),
  });

  const appId = await asc.appId();
  // App Store Connect lists the upload within minutes and processes it
  // for TestFlight in a few more; the notes are set once it is processed.
  const deadline = Date.now() + 40 * 60 * 1000;
  let build;
  for (;;) {
    build = await asc.build(appId, version, buildNumber);
    const state = build?.attributes?.processingState;
    if (state && state !== 'PROCESSING') break;
    if (Date.now() > deadline)
      throw new Error(`build ${version} (${buildNumber}) not processed after 40 minutes`);
    console.log(`waiting for ${version} (${buildNumber}): ${state ?? 'not listed yet'}`);
    await sleep(30_000);
  }
  if (build.attributes.processingState !== 'VALID') {
    throw new Error(`build ${version} (${buildNumber}) is ${build.attributes.processingState}`);
  }

  const { base, since } = previousPoint(await asc.recentBuilds(appId), build);
  const notes = formatNotes({ since, subjects: appChanges(changesSince(base)), head });
  console.log(notes);
  await asc.setWhatToTest(build.id, notes);
  console.log(`Set What to Test on ${version} (${buildNumber}).`);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  main().catch(err => {
    console.error(`::error::${err.message}`);
    process.exit(1);
  });
}
