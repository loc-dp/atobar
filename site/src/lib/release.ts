/**
 * Build-time read of the latest GitHub release. Every failure path resolves to
 * `null` so the site still builds with no release, offline, or when rate-limited.
 * The token (if any) is only ever sent to the API call and is never logged or returned.
 * Tests can build against a saved API reply instead of the network: ATOBAR_RELEASE_FIXTURE names a
 * JSON file shaped like GitHub's /releases/latest response (see tests/fixtures/release.json).
 * It is ignored when GITHUB_ACTIONS is set, so the deployed site can never be built from it.
 */
import { readFileSync } from 'node:fs';

export type ReleaseInfo = {
  version: string;
  date: string;
  downloadUrl: string;
  dmgSizeBytes: number | null;
  downloadCount: number | null;
  sha256: string | null;
  releaseUrl: string;
  /** The release carries a SHA256SUMS.txt asset. */
  hasSums: boolean;
};

type Env = Record<string, string | undefined>;

type Asset = {
  name?: unknown;
  size?: unknown;
  download_count?: unknown;
  digest?: unknown;
  browser_download_url?: unknown;
};

const REPO = 'loc-dp/atobar';
const API_URL = `https://api.github.com/repos/${REPO}/releases/latest`;
/** The repository page on GitHub. */
export const REPO_URL = `https://github.com/${REPO}`;
/** The Releases page: where Download points when there is no release to link to. */
export const RELEASES_URL = `${REPO_URL}/releases`;
const DMG_NAME = 'AtoBar.dmg';
const SUMS_NAME = 'SHA256SUMS.txt';
const LATEST_DMG_URL = `${RELEASES_URL}/latest/download/${DMG_NAME}`;
const TIMEOUT_MS = 10_000;
const SHA256 = /^[0-9a-f]{64}$/i;

const str = (v: unknown): string | null => (typeof v === 'string' && v !== '' ? v : null);
const num = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null);

function shaFromDigest(digest: unknown): string | null {
  const m = typeof digest === 'string' ? /^sha256:([0-9a-f]{64})$/i.exec(digest) : null;
  return m ? m[1].toLowerCase() : null;
}

function shaFromSums(text: string): string | null {
  for (const line of text.split(/\r?\n/)) {
    const m = /^([0-9a-f]{64})\s+\*?(.+?)\s*$/i.exec(line);
    if (m && SHA256.test(m[1]) && m[2] === DMG_NAME) return m[1].toLowerCase();
  }
  return null;
}

async function shaFromSumsAsset(asset: Asset | undefined, fetchImpl: typeof fetch): Promise<string | null> {
  const url = str(asset?.browser_download_url);
  if (!url) return null;
  try {
    const res = await fetchImpl(url, { signal: AbortSignal.timeout(TIMEOUT_MS) });
    return res.ok ? shaFromSums(await res.text()) : null;
  } catch {
    return null;
  }
}

/** A fetch that answers the API call from a saved reply, and nothing else (no network). */
function fixtureFetch(path: string): typeof fetch {
  const body = readFileSync(path, 'utf8');
  return (async (input: RequestInfo | URL) =>
    String(input) === API_URL
      ? new Response(body, { status: 200, headers: { 'content-type': 'application/json' } })
      : new Response('', { status: 404 })) as typeof fetch;
}

/** Pure, uncached lookup. Prefer `getRelease`. */
export async function fetchRelease(fetchImpl: typeof fetch, env: Env): Promise<ReleaseInfo | null> {
  if (env.ATOBAR_OFFLINE === '1') return null;
  try {
    // Never in CI: a stray fixture must not put fake release data on the deployed site.
    if (env.ATOBAR_RELEASE_FIXTURE && !env.GITHUB_ACTIONS) fetchImpl = fixtureFetch(env.ATOBAR_RELEASE_FIXTURE);
    const headers: Record<string, string> = {
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
    };
    if (env.GITHUB_TOKEN) headers.Authorization = `Bearer ${env.GITHUB_TOKEN}`;

    const res = await fetchImpl(API_URL, { headers, signal: AbortSignal.timeout(TIMEOUT_MS) });
    if (!res.ok) return null;

    const data = (await res.json()) as Record<string, unknown> | null;
    const tag = str(data?.tag_name);
    if (!data || !tag) return null;

    const assets = (Array.isArray(data.assets) ? data.assets : []) as Asset[];
    const dmg = assets.find((a) => a?.name === DMG_NAME);
    const sums = assets.find((a) => a?.name === SUMS_NAME);
    const releaseUrl = str(data.html_url) ?? `${RELEASES_URL}/tag/${encodeURIComponent(tag)}`;

    const sha256 = dmg ? (shaFromDigest(dmg.digest) ?? (await shaFromSumsAsset(sums, fetchImpl))) : null;

    return {
      version: tag.replace(/^v(?=\d)/i, ''),
      date: str(data.published_at) ?? str(data.created_at) ?? '',
      downloadUrl: dmg ? LATEST_DMG_URL : releaseUrl,
      dmgSizeBytes: dmg ? num(dmg.size) : null,
      downloadCount: dmg ? num(dmg.download_count) : null,
      sha256,
      releaseUrl,
      hasSums: !!sums,
    };
  } catch {
    return null;
  }
}

/** Where every Download button points: the DMG when a release exists, else the Releases page. */
export function downloadHref(release: ReleaseInfo | null): string {
  return release?.downloadUrl ?? RELEASES_URL;
}

/** True when the release has AtoBar.dmg, so Download fetches the file itself. */
export function hasDmg(release: ReleaseInfo | null): release is ReleaseInfo {
  return release?.downloadUrl === LATEST_DMG_URL;
}

/** The latest SHA256SUMS.txt beside the DMG, or null when the release has no DMG or no checksum file. */
export function sumsHref(release: ReleaseInfo | null): string | null {
  return hasDmg(release) && release.hasSums ? `${RELEASES_URL}/latest/download/${SUMS_NAME}` : null;
}

let memo: Promise<ReleaseInfo | null> | undefined;

/** Memoised per build: the first call decides, later calls reuse its promise. */
export function getRelease(
  fetchImpl: typeof fetch = fetch,
  env: Env = process.env,
): Promise<ReleaseInfo | null> {
  memo ??= fetchRelease(fetchImpl, env);
  return memo;
}

/** Test hook: forget the memoised lookup. */
export function resetReleaseCache(): void {
  memo = undefined;
}
