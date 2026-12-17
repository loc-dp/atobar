import { beforeEach, describe, expect, it, vi } from 'vitest';
import { writeFileSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { downloadHref, getRelease, hasDmg, RELEASES_URL, REPO_URL, resetReleaseCache, sumsHref } from '../src/lib/release';

const API = 'https://api.github.com/repos/loc-dp/atobar/releases/latest';
const LATEST_DMG = 'https://github.com/loc-dp/atobar/releases/latest/download/AtoBar.dmg';
const HASH = 'a'.repeat(64);
const HASH2 = 'b'.repeat(64);

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
}

function release(assets: unknown[] = []) {
  return {
    tag_name: 'v1.2.3',
    published_at: '2026-12-01T10:00:00Z',
    html_url: 'https://github.com/loc-dp/atobar/releases/tag/v1.2.3',
    assets,
  };
}

const dmg = (extra: Record<string, unknown> = {}) => ({
  name: 'AtoBar.dmg',
  size: 4_200_000,
  download_count: 7,
  browser_download_url: 'https://github.com/loc-dp/atobar/releases/download/v1.2.3/AtoBar.dmg',
  ...extra,
});

beforeEach(() => resetReleaseCache());

describe('getRelease', () => {
  it('returns null on 404 without throwing', async () => {
    const fetchImpl = vi.fn(async () => json({ message: 'Not Found' }, 404)) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, {})).toBeNull();
    expect(fetchImpl).toHaveBeenCalledTimes(1);
  });

  it('returns null on other non-2xx responses (rate limit)', async () => {
    const fetchImpl = vi.fn(async () => json({ message: 'rate limited' }, 403)) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, {})).toBeNull();
  });

  it('returns null without calling fetch when ATOBAR_OFFLINE=1', async () => {
    const fetchImpl = vi.fn() as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, { ATOBAR_OFFLINE: '1' })).toBeNull();
    expect(fetchImpl).not.toHaveBeenCalled();
  });

  it('returns null when fetch throws', async () => {
    const fetchImpl = vi.fn(async () => {
      throw new TypeError('network down');
    }) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, {})).toBeNull();
  });

  it('returns null when the JSON has no tag_name', async () => {
    const fetchImpl = vi.fn(async () => json({ assets: [] })) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, {})).toBeNull();
  });

  it('returns null when the body is not JSON', async () => {
    const fetchImpl = vi.fn(async () => new Response('<html>', { status: 200 })) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, {})).toBeNull();
  });

  it('fills every field from a release with an AtoBar.dmg asset and digest', async () => {
    const fetchImpl = vi.fn(async () => json(release([dmg({ digest: `sha256:${HASH}` })]))) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, {})).toEqual({
      version: '1.2.3',
      date: '2026-12-01T10:00:00Z',
      downloadUrl: LATEST_DMG,
      dmgSizeBytes: 4_200_000,
      downloadCount: 7,
      sha256: HASH,
      releaseUrl: 'https://github.com/loc-dp/atobar/releases/tag/v1.2.3',
      hasSums: false,
    });
    expect(fetchImpl).toHaveBeenCalledTimes(1);
  });

  it('falls back to the releases page and null sha when there is no DMG asset', async () => {
    const fetchImpl = vi.fn(async () => json(release([{ name: 'notes.txt', size: 1 }]))) as unknown as typeof fetch;
    const info = await getRelease(fetchImpl, {});
    expect(info).not.toBeNull();
    expect(info!.downloadUrl).toBe(info!.releaseUrl);
    expect(info!.sha256).toBeNull();
    expect(info!.dmgSizeBytes).toBeNull();
    expect(info!.downloadCount).toBeNull();
  });

  it('parses the sha from SHA256SUMS.txt when the digest is absent', async () => {
    const sums = `${HASH2}  Other.zip\n${HASH}  AtoBar.dmg\n`;
    const fetchImpl = vi.fn(async (url: RequestInfo | URL) => {
      if (String(url) === API) {
        return json(
          release([
            dmg(),
            { name: 'SHA256SUMS.txt', size: 100, browser_download_url: 'https://example.test/SHA256SUMS.txt' },
          ]),
        );
      }
      expect(String(url)).toBe('https://example.test/SHA256SUMS.txt');
      return new Response(sums, { status: 200 });
    }) as unknown as typeof fetch;
    const info = await getRelease(fetchImpl, {});
    expect(info!.sha256).toBe(HASH);
    expect(info!.downloadUrl).toBe(LATEST_DMG);
  });

  it('keeps sha256 null when SHA256SUMS.txt cannot be read or has no DMG line', async () => {
    const assets = [
      dmg(),
      { name: 'SHA256SUMS.txt', browser_download_url: 'https://example.test/SHA256SUMS.txt' },
    ];
    const failing = vi.fn(async (url: RequestInfo | URL) => {
      if (String(url) === API) return json(release(assets));
      throw new Error('boom');
    }) as unknown as typeof fetch;
    expect((await getRelease(failing, {}))!.sha256).toBeNull();

    resetReleaseCache();
    const noLine = vi.fn(async (url: RequestInfo | URL) => {
      if (String(url) === API) return json(release(assets));
      return new Response(`${HASH2}  Other.zip\n`, { status: 200 });
    }) as unknown as typeof fetch;
    expect((await getRelease(noLine, {}))!.sha256).toBeNull();
  });

  it('ignores a malformed digest', async () => {
    const fetchImpl = vi.fn(async () => json(release([dmg({ digest: 'sha256:xyz' })]))) as unknown as typeof fetch;
    expect((await getRelease(fetchImpl, {}))!.sha256).toBeNull();
  });

  it('sends the token only to the API call and never includes it in the result', async () => {
    const fetchImpl = vi.fn(async () => json(release([dmg({ digest: `sha256:${HASH}` })]))) as unknown as typeof fetch;
    const info = await getRelease(fetchImpl, { GITHUB_TOKEN: 'secret-token' });
    const [url, init] = (fetchImpl as unknown as ReturnType<typeof vi.fn>).mock.calls[0] as [string, RequestInit];
    expect(url).toBe(API);
    expect((init.headers as Record<string, string>).Authorization).toBe('Bearer secret-token');
    expect(JSON.stringify(info)).not.toContain('secret-token');
  });

  it('sends no Authorization header without a token', async () => {
    const fetchImpl = vi.fn(async () => json(release())) as unknown as typeof fetch;
    await getRelease(fetchImpl, {});
    const init = (fetchImpl as unknown as ReturnType<typeof vi.fn>).mock.calls[0][1] as RequestInit;
    expect((init.headers as Record<string, string>).Authorization).toBeUndefined();
  });

  it('memoises per build and can be reset', async () => {
    const fetchImpl = vi.fn(async () => json(release())) as unknown as typeof fetch;
    const a = await getRelease(fetchImpl, {});
    const b = await getRelease(fetchImpl, {});
    expect(b).toEqual(a);
    expect(fetchImpl).toHaveBeenCalledTimes(1);
    resetReleaseCache();
    await getRelease(fetchImpl, {});
    expect(fetchImpl).toHaveBeenCalledTimes(2);
  });
});

describe('downloadHref', () => {
  it('points at the Releases page when there is no release', () => {
    expect(REPO_URL).toBe('https://github.com/loc-dp/atobar');
    expect(RELEASES_URL).toBe('https://github.com/loc-dp/atobar/releases');
    expect(downloadHref(null)).toBe(RELEASES_URL);
  });

  it('uses the release’s download URL when there is one', () => {
    const url = 'https://github.com/loc-dp/atobar/releases/latest/download/AtoBar.dmg';
    expect(
      downloadHref({
        version: '2.0.0',
        date: '',
        downloadUrl: url,
        dmgSizeBytes: null,
        downloadCount: null,
        sha256: null,
        releaseUrl: 'https://github.com/loc-dp/atobar/releases/tag/v2.0.0',
      }),
    ).toBe(url);
  });
});

describe('sumsHref and hasDmg', () => {
  const base = {
    version: '2.0.0',
    date: '',
    dmgSizeBytes: null,
    downloadCount: null,
    sha256: null,
    releaseUrl: 'https://github.com/loc-dp/atobar/releases/tag/v2.0.0',
    hasSums: true,
  };

  it('offers no checksum link when there is no release', () => {
    expect(sumsHref(null)).toBeNull();
    expect(hasDmg(null)).toBe(false);
  });

  it('links the latest SHA256SUMS.txt when the release has the DMG and the checksum file', () => {
    expect(sumsHref({ ...base, downloadUrl: LATEST_DMG })).toBe(
      'https://github.com/loc-dp/atobar/releases/latest/download/SHA256SUMS.txt',
    );
    expect(hasDmg({ ...base, downloadUrl: LATEST_DMG })).toBe(true);
  });

  it('offers no checksum link when the release has no SHA256SUMS.txt', () => {
    expect(sumsHref({ ...base, hasSums: false, downloadUrl: LATEST_DMG })).toBeNull();
  });

  it('offers no checksum link, and no DMG, when the release has no DMG', () => {
    expect(sumsHref({ ...base, downloadUrl: base.releaseUrl })).toBeNull();
    expect(hasDmg({ ...base, downloadUrl: base.releaseUrl })).toBe(false);
  });

  it('records whether the release carries SHA256SUMS.txt', async () => {
    const sums = { name: 'SHA256SUMS.txt', browser_download_url: 'https://example.test/SHA256SUMS.txt' };
    const withSums = vi.fn(async () => json(release([dmg({ digest: `sha256:${HASH}` }), sums]))) as unknown as typeof fetch;
    expect((await getRelease(withSums, {}))!.hasSums).toBe(true);
    resetReleaseCache();
    const without = vi.fn(async () => json(release([dmg({ digest: `sha256:${HASH}` })]))) as unknown as typeof fetch;
    expect((await getRelease(without, {}))!.hasSums).toBe(false);
  });
});

describe('ATOBAR_RELEASE_FIXTURE', () => {
  it('reads the release from the saved reply and never calls fetch', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'atobar-release-'));
    const file = join(dir, 'release.json');
    writeFileSync(file, JSON.stringify(release([dmg({ digest: `sha256:${HASH}` })])));
    const fetchImpl = vi.fn() as unknown as typeof fetch;
    const info = await getRelease(fetchImpl, { ATOBAR_RELEASE_FIXTURE: file });
    expect(fetchImpl).not.toHaveBeenCalled();
    expect(info!.version).toBe('1.2.3');
    expect(info!.sha256).toBe(HASH);
  });

  it('is ignored when GITHUB_ACTIONS is set, so CI always asks the API', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'atobar-release-'));
    const file = join(dir, 'release.json');
    writeFileSync(file, JSON.stringify(release([dmg({ digest: `sha256:${HASH}` })])));
    const fetchImpl = vi.fn(async () => new Response('', { status: 404 })) as unknown as typeof fetch;
    expect(await getRelease(fetchImpl, { ATOBAR_RELEASE_FIXTURE: file, GITHUB_ACTIONS: 'true' })).toBeNull();
    expect(fetchImpl).toHaveBeenCalledTimes(1);
  });

  it('still yields to ATOBAR_OFFLINE=1', async () => {
    expect(await getRelease(vi.fn() as unknown as typeof fetch, { ATOBAR_OFFLINE: '1', ATOBAR_RELEASE_FIXTURE: '/nope.json' })).toBeNull();
  });
});
