import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { clampComparisonPosition, resolveTheme } from "../lib/preview-model.js";

import {
  DEFAULT_CACHE_TTL_MS,
  DEFAULT_RATE_LIMIT_BACKOFF_MS,
  DEFAULT_STALE_TTL_MS,
  MAX_RATE_LIMIT_BACKOFF_MS,
  RATE_LIMIT_STORAGE_KEY,
  fetchJsonWithTimeout,
  getCacheStorage,
  isRateLimited,
  parseRateLimitBackoffMs,
  readCacheEntry,
  recordRateLimit,
  writeCacheEntry,
} from "../lib/github-client.js";

import {
  REPO_OWNER,
  REPO_NAME,
  RELEASES_FALLBACK_URL,
  RELEASES_LIST_URL,
  RELEASES_API_URL,
  RELEASE_CACHE_KEY,
  RELEASE_CACHE_TTL_MS,
  RELEASE_FETCH_TIMEOUT_MS,
  SAFE_DMG_ASSET_NAME_RE,
  isSafeDmgAssetName,
  isTrustedDownloadUrl,
  sanitizeVersion,
  resolveLatestRelease,
  formatBytes,
  readCachedRelease,
  writeCachedRelease,
  formatReleasePresentation,
} from "../lib/release-resolver.js";

import {
  REPO_API_URL,
  REPO_STATS_CACHE_KEY,
  REPO_STATS_CACHE_TTL_MS,
  HOMEBREW_COMMUNITY_STARS,
  HOMEBREW_SELF_SUBMIT_STARS,
  resolveRepoStats,
  readCachedRepoStats,
  writeCachedRepoStats,
  formatHomebrewStarProgress,
} from "../lib/repo-stats.js";

import {
  initBeforeAfterSlider,
  initCopyButtons,
  initLatestRelease,
  initRepoStars,
  initThemeSwitcher,
} from "../app.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SITE_DIR = path.resolve(__dirname, "..");

function createMemoryStorage() {
  const backing = new Map();
  return {
    backing,
    getItem: (key) => (backing.has(key) ? backing.get(key) : null),
    setItem: (key, value) => backing.set(key, String(value)),
    removeItem: (key) => backing.delete(key),
  };
}

function createClassList(initial = []) {
  const classes = new Set(initial);
  return {
    contains: (name) => classes.has(name),
    add: (name) => classes.add(name),
    remove: (name) => classes.delete(name),
    toggle: (name, force) => {
      const shouldAdd = force === undefined ? !classes.has(name) : Boolean(force);
      if (shouldAdd) {
        classes.add(name);
      } else {
        classes.delete(name);
      }
      return shouldAdd;
    },
  };
}

function createEventTarget() {
  const listeners = new Map();
  return {
    addEventListener(type, fn) {
      if (!listeners.has(type)) {
        listeners.set(type, []);
      }
      listeners.get(type).push(fn);
    },
    async dispatch(type, event = {}) {
      for (const fn of listeners.get(type) || []) {
        await fn(event);
      }
    },
  };
}

function createTimerMock() {
  let nextId = 1;
  const active = new Map();
  return {
    active,
    setTimeout(fn, ms) {
      const id = nextId++;
      active.set(id, { fn, ms });
      return id;
    },
    clearTimeout(id) {
      active.delete(id);
    },
    flushAll() {
      const entries = Array.from(active.entries());
      active.clear();
      for (const [, entry] of entries) {
        entry.fn();
      }
    },
  };
}

function createValidReleasePayload(overrides = {}) {
  return {
    tag_name: "v1.2.0",
    draft: false,
    prerelease: false,
    body: "Long release notes body that should not be cached",
    author: { login: "tsndr", avatar_url: "https://avatars.githubusercontent.com/u/1" },
    html_url: "https://github.com/tsndr/Maskerade/releases/tag/v1.2.0",
    assets: [
      {
        name: "Maskerade-1.2.0.dmg",
        size: 4404019,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
      },
    ],
    ...overrides,
  };
}

test("clampComparisonPosition clamps numbers and handles non-finite inputs", () => {
  assert.equal(clampComparisonPosition(-25), 0);
  assert.equal(clampComparisonPosition(0), 0);
  assert.equal(clampComparisonPosition(42.5), 42.5);
  assert.equal(clampComparisonPosition(100), 100);
  assert.equal(clampComparisonPosition(150), 100);
  assert.equal(clampComparisonPosition("64"), 64);
  assert.equal(clampComparisonPosition(NaN), 50);
  assert.equal(clampComparisonPosition(Infinity), 50);
  assert.equal(clampComparisonPosition(-Infinity), 50);
  assert.equal(clampComparisonPosition(null), 50);
  assert.equal(clampComparisonPosition(undefined), 50);
  assert.equal(clampComparisonPosition(false), 50);
  assert.equal(clampComparisonPosition(""), 50);
  assert.equal(clampComparisonPosition("not-a-number"), 50);
});

test("resolveTheme handles light, dark, auto, and unknown preferences", () => {
  assert.equal(resolveTheme("light", true), "light");
  assert.equal(resolveTheme("light", false), "light");
  assert.equal(resolveTheme("dark", true), "dark");
  assert.equal(resolveTheme("dark", false), "dark");
  assert.equal(resolveTheme("auto", true), "dark");
  assert.equal(resolveTheme("auto", false), "light");
  assert.equal(resolveTheme("sepia", true), "dark");
  assert.equal(resolveTheme(undefined, false), "light");
});

test("github-client storage selection prefers localStorage and falls back to sessionStorage", () => {
  const local = createMemoryStorage();
  const session = createMemoryStorage();

  assert.equal(getCacheStorage({ localStorage: local, sessionStorage: session }), local);

  const throwingLocal = {
    getItem() {
      throw new Error("denied");
    },
    setItem() {
      throw new Error("denied");
    },
  };
  assert.equal(getCacheStorage({ localStorage: throwingLocal, sessionStorage: session }), session);

  const throwingWindow = {
    get localStorage() {
      throw new Error("SecurityError");
    },
    get sessionStorage() {
      throw new Error("SecurityError");
    },
  };
  assert.equal(getCacheStorage(throwingWindow), null);
  assert.equal(getCacheStorage(null), null);
});

test("github-client rate-limit header parsing, backoff recording, and timeout aborts", async () => {
  const t0 = 1_700_000_000_000;

  assert.equal(parseRateLimitBackoffMs({ "Retry-After": "120" }, t0), 120_000);
  const futureHttpDate = new Date(t0 + 90_000).toUTCString();
  assert.equal(parseRateLimitBackoffMs({ "retry-after": futureHttpDate }, t0), 90_000);

  const resetEpochSec = Math.floor((t0 + 300_000) / 1000);
  assert.equal(
    parseRateLimitBackoffMs(new Headers({ "X-RateLimit-Reset": String(resetEpochSec) }), t0),
    300_000,
  );

  // Far-future header is capped at MAX_RATE_LIMIT_BACKOFF_MS.
  assert.equal(
    parseRateLimitBackoffMs({ "Retry-After": "999999" }, t0),
    MAX_RATE_LIMIT_BACKOFF_MS,
  );
  // Missing or invalid headers fall back to default 10 min backoff.
  assert.equal(parseRateLimitBackoffMs(null, t0), DEFAULT_RATE_LIMIT_BACKOFF_MS);
  assert.equal(parseRateLimitBackoffMs({ "Retry-After": "invalid" }, t0), DEFAULT_RATE_LIMIT_BACKOFF_MS);

  const storage = createMemoryStorage();
  assert.equal(isRateLimited(storage, t0), false);
  assert.equal(recordRateLimit(storage, 60_000, t0), true);
  assert.ok(storage.backing.has(RATE_LIMIT_STORAGE_KEY));
  assert.equal(isRateLimited(storage, t0 + 59_999), true);
  assert.equal(isRateLimited(storage, t0 + 60_000), false);

  // Cache entry fresh vs stale window.
  writeCacheEntry(storage, "k", { n: 1 }, t0);
  const fresh = readCacheEntry(storage, "k", (v) => v, { now: t0 + 1000 });
  assert.equal(fresh.isFresh, true);
  const stale = readCacheEntry(storage, "k", (v) => v, {
    now: t0 + DEFAULT_CACHE_TTL_MS + 1000,
  });
  assert.equal(stale.isFresh, false);
  const expired = readCacheEntry(storage, "k", (v) => v, {
    now: t0 + DEFAULT_STALE_TTL_MS,
  });
  assert.equal(expired, null);

  // Timeout abort triggers AbortController.abort().
  const timers = createTimerMock();
  let aborted = false;
  const resultPromise = fetchJsonWithTimeout("https://api.github.com/test", {
    timeoutMs: 500,
    setTimeoutImpl: timers.setTimeout,
    clearTimeoutImpl: timers.clearTimeout,
    fetchImpl: (_url, opts) =>
      new Promise((_resolve, reject) => {
        opts.signal.addEventListener("abort", () => {
          aborted = true;
          reject(new Error("AbortError"));
        });
      }),
  });
  timers.flushAll();
  const result = await resultPromise;
  assert.equal(aborted, true);
  assert.equal(result.ok, false);
  assert.equal(result.status, 0);
  assert.equal(timers.active.size, 0);
});

test("release-resolver constants, strict URL validation, and asset filename validation", () => {
  assert.equal(REPO_OWNER, "tsndr");
  assert.equal(REPO_NAME, "Maskerade");
  assert.equal(RELEASES_FALLBACK_URL, "https://github.com/tsndr/Maskerade/releases/latest");
  assert.equal(
    RELEASES_API_URL,
    "https://api.github.com/repos/tsndr/Maskerade/releases/latest",
  );

  // Valid URLs
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg",
    ),
    true,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/TSNDR/maskerade/releases/download/v1.0.0/Maskerade.dmg",
      "download",
    ),
    true,
  );
  assert.equal(isTrustedDownloadUrl(RELEASES_FALLBACK_URL, "release"), true);
  assert.equal(isTrustedDownloadUrl(RELEASES_LIST_URL, "release"), true);
  assert.equal(
    isTrustedDownloadUrl("https://github.com/tsndr/Maskerade/releases/tag/v1.2.0", "release"),
    true,
  );

  // Kind separation
  assert.equal(isTrustedDownloadUrl(RELEASES_FALLBACK_URL, "download"), false);
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg",
      "release",
    ),
    false,
  );

  // Invalid URLs: query, hash, trailing slash, empty segments, bad subpaths, traversal, wrong host/repo
  const rejectedUrls = [
    "http://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    "https://evil.github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    "https://github.com.evil.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    "https://github.com/other/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    "https://user:pass@github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/../v1.0.0/Maskerade.dmg",
    "https://github.com/tsndr/Maskerade/releases/download/%2e%2e/Maskerade.dmg",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg?raw=1",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg?",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg#frag",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg#",
    "https://github.com/tsndr/Maskerade/releases/",
    "https://github.com/tsndr/Maskerade/releases/latest/",
    "https://github.com/tsndr/Maskerade/releases//latest",
    "https://github.com/tsndr/Maskerade/releases/edit/v1.0.0",
    "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0/extra",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0",
    "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/-evil.dmg",
    "javascript:alert(1)",
    "",
    null,
  ];
  for (const url of rejectedUrls) {
    assert.equal(isTrustedDownloadUrl(url), false, `Expected URL to be rejected: ${url}`);
  }

  // Shared DMG filename regex and validator
  assert.equal(SAFE_DMG_ASSET_NAME_RE.test("Maskerade-1.0.0.dmg"), true);
  assert.equal(isSafeDmgAssetName("Maskerade-1.0.0.dmg"), true);
  assert.equal(isSafeDmgAssetName("Maskerade_1.2.3.DMG"), true);
  for (const badName of [
    "-Maskerade-1.0.0.dmg",
    "--version.dmg",
    ".hidden.dmg",
    "Maskerade 1.0.0.dmg",
    "Maskerade;rm.dmg",
    "Maskerade$(id).dmg",
    "foo..bar.dmg",
    "dir/Maskerade.dmg",
    "Maskerade-1.0.0.zip",
    "",
    null,
  ]) {
    assert.equal(isSafeDmgAssetName(badName), false, `Expected asset name to be rejected: ${badName}`);
  }
});

test("sanitizeVersion normalizes valid semver tags and rejects invalid tags", () => {
  assert.equal(sanitizeVersion("v1.0.0"), "v1.0.0");
  assert.equal(sanitizeVersion("1.2.3"), "v1.2.3");
  assert.equal(sanitizeVersion("  v1.2.3-beta.1  "), "v1.2.3-beta.1");
  assert.equal(sanitizeVersion("2.0.0-rc.1+build.42"), "v2.0.0-rc.1+build.42");

  for (const invalid of ["v1.0", "v01.2.3", "latest", "v1.0.0<script>", "", null, 123]) {
    assert.equal(sanitizeVersion(invalid), null);
  }
});

test("resolveLatestRelease resolves trusted DMG asset and rejects unsafe assets, drafts, and malformed payloads", () => {
  const payload = createValidReleasePayload({
    assets: [
      {
        name: "Maskerade-1.2.0.zip",
        size: 3800000,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.zip",
      },
      {
        name: "-evil-flag.dmg",
        size: 1000,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/-evil-flag.dmg",
      },
      {
        name: "Maskerade-1.2.0.dmg",
        size: 4404019,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
      },
    ],
  });

  assert.deepEqual(resolveLatestRelease(payload), {
    version: "v1.2.0",
    downloadUrl:
      "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
    releaseUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.2.0",
    assetName: "Maskerade-1.2.0.dmg",
    sizeBytes: 4404019,
    isDirectDownload: true,
  });

  const untrustedPayload = createValidReleasePayload({
    html_url: "https://evil.example.com/release",
    assets: [
      {
        name: "Maskerade-1.2.0.dmg",
        size: 4404019,
        browser_download_url: "https://evil.example.com/Maskerade-1.2.0.dmg",
      },
      {
        name: "Maskerade-js.dmg",
        size: 1000,
        browser_download_url: "javascript:alert(1)",
      },
    ],
  });
  assert.deepEqual(resolveLatestRelease(untrustedPayload), {
    version: "v1.2.0",
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: RELEASES_FALLBACK_URL,
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  });

  const draft = resolveLatestRelease(createValidReleasePayload({ draft: true }));
  const prerelease = resolveLatestRelease(createValidReleasePayload({ prerelease: true }));
  for (const rejected of [draft, prerelease, resolveLatestRelease(null), resolveLatestRelease({})]) {
    assert.deepEqual(rejected, {
      version: null,
      downloadUrl: RELEASES_FALLBACK_URL,
      releaseUrl: RELEASES_FALLBACK_URL,
      assetName: null,
      sizeBytes: null,
      isDirectDownload: false,
    });
  }
});

test("formatBytes and formatReleasePresentation format values cleanly", () => {
  assert.equal(formatBytes(512), "512 B");
  assert.equal(formatBytes(1536), "1.5 KB");
  assert.equal(formatBytes(4404019), "4.2 MB");
  assert.equal(formatBytes(1073741824), "1.0 GB");
  for (const invalid of [0, -100, NaN, Infinity, "4096", null]) {
    assert.equal(formatBytes(invalid), null);
  }

  assert.deepEqual(
    formatReleasePresentation({
      version: "v1.0.0",
      downloadUrl:
        "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg",
      releaseUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
      assetName: "Maskerade-1.0.0.dmg",
      sizeBytes: 4404019,
      isDirectDownload: true,
    }),
    {
      installButtonLabel: "Download DMG",
      metaText: "v1.0.0 · 4.2 MB · Universal DMG · macOS 26.0+",
      notesUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
      notesLabel: "Release notes",
    },
  );

  assert.deepEqual(
    formatReleasePresentation({
      version: null,
      downloadUrl: RELEASES_FALLBACK_URL,
      releaseUrl: RELEASES_FALLBACK_URL,
      assetName: null,
      sizeBytes: null,
      isDirectDownload: false,
    }),
    {
      installButtonLabel: "View on GitHub Releases",
      metaText: "GitHub Releases · macOS 26.0+",
      notesUrl: RELEASES_LIST_URL,
      notesLabel: "All releases",
    },
  );
});

test("release cache stores only minimal sanitized fields, enforces TTL/stale window, and re-validates on read", () => {
  assert.equal(RELEASE_CACHE_TTL_MS, 10 * 60 * 1000);
  assert.equal(RELEASE_FETCH_TIMEOUT_MS, 6000);

  const storage = createMemoryStorage();
  const payload = createValidReleasePayload();
  const t0 = 1_700_000_000_000;

  assert.equal(writeCachedRelease(storage, payload, t0), true);
  const rawStored = storage.getItem(RELEASE_CACHE_KEY);
  assert.ok(rawStored);
  assert.doesNotMatch(rawStored, /Long release notes body/);
  assert.doesNotMatch(rawStored, /avatar_url/);

  const parsedStored = JSON.parse(rawStored);
  assert.deepEqual(Object.keys(parsedStored.data).sort(), [
    "assetName",
    "downloadUrl",
    "isDirectDownload",
    "releaseUrl",
    "sizeBytes",
    "version",
  ]);

  const fresh = readCachedRelease(storage, t0 + 60_000);
  assert.equal(fresh.version, "v1.2.0");
  assert.equal(fresh.isDirectDownload, true);

  assert.equal(readCachedRelease(storage, t0 + RELEASE_CACHE_TTL_MS), null);
  assert.equal(
    readCachedRelease(storage, t0 + RELEASE_CACHE_TTL_MS, RELEASE_CACHE_TTL_MS, { allowStale: true })
      .version,
    "v1.2.0",
  );
  assert.equal(readCachedRelease(storage, t0 - 1), null);

  // Tampered cache entry with untrusted URL is downgraded/rejected on read.
  storage.setItem(
    RELEASE_CACHE_KEY,
    JSON.stringify({
      fetchedAt: t0,
      data: {
        version: null,
        downloadUrl: "https://evil.example.com/bad.dmg",
        releaseUrl: "https://evil.example.com/release",
        assetName: "bad.dmg",
        sizeBytes: 100,
        isDirectDownload: true,
      },
    }),
  );
  assert.equal(readCachedRelease(storage, t0 + 1000), null);
});

test("repo-stats validates payloads, stores minimal cache, and formats Homebrew milestones", () => {
  assert.equal(REPO_API_URL, "https://api.github.com/repos/tsndr/Maskerade");
  assert.equal(HOMEBREW_COMMUNITY_STARS, 75);
  assert.equal(HOMEBREW_SELF_SUBMIT_STARS, 225);
  assert.equal(REPO_STATS_CACHE_TTL_MS, 10 * 60 * 1000);

  assert.deepEqual(resolveRepoStats({ stargazers_count: 0 }), { stars: 0 });
  assert.deepEqual(resolveRepoStats({ stargazers_count: 42 }), { stars: 42 });
  for (const invalid of [null, undefined, [], {}, { stargazers_count: -1 }, { stargazers_count: 1.5 }]) {
    assert.equal(resolveRepoStats(invalid), null);
  }

  assert.deepEqual(formatHomebrewStarProgress(74), {
    stars: 74,
    target: 75,
    percent: 98.7,
    badgeText: "74 / 75 stars",
    progressText: "1 more star to unlock official Homebrew Cask",
    reachedCommunityGoal: false,
  });

  assert.deepEqual(formatHomebrewStarProgress(90), {
    stars: 90,
    target: 225,
    percent: 40,
    badgeText: "90 / 225 stars",
    progressText: "75-star threshold reached! Eligible for Homebrew Cask",
    reachedCommunityGoal: true,
  });

  assert.deepEqual(formatHomebrewStarProgress(1200), {
    stars: 1200,
    target: 225,
    percent: 100,
    badgeText: "1,200 stars",
    progressText: "Homebrew star goal reached. Thanks for the support!",
    reachedCommunityGoal: true,
  });

  const storage = createMemoryStorage();
  const t0 = 1_700_000_000_000;
  assert.equal(
    writeCachedRepoStats(storage, { stargazers_count: 33, description: "Extra raw field" }, t0),
    true,
  );
  const rawStored = storage.getItem(REPO_STATS_CACHE_KEY);
  assert.doesNotMatch(rawStored, /Extra raw field/);
  assert.deepEqual(JSON.parse(rawStored).data, { stars: 33 });
  assert.deepEqual(readCachedRepoStats(storage, t0 + 60_000), { stars: 33 });
  assert.equal(readCachedRepoStats(storage, t0 + REPO_STATS_CACHE_TTL_MS), null);
});

test("initThemeSwitcher toggles between dark and light and tracks system auto mode", () => {
  const buttonTarget = createEventTarget();
  const buttonAttrs = new Map();
  const toggleButton = {
    ...buttonTarget,
    setAttribute: (k, v) => buttonAttrs.set(k, v),
  };

  const mediaTarget = createEventTarget();
  const mediaQuery = {
    matches: true,
    addEventListener: mediaTarget.addEventListener,
  };

  const rootDataset = { themePref: "auto", theme: "dark" };
  const storage = createMemoryStorage();
  const doc = {
    documentElement: { dataset: rootDataset },
    querySelector: (selector) => (selector === "[data-theme-toggle]" ? toggleButton : null),
  };
  const win = { matchMedia: () => mediaQuery };

  initThemeSwitcher({ document: doc, window: win, storage });
  assert.equal(rootDataset.theme, "dark");
  assert.equal(buttonAttrs.get("aria-label"), "Switch to light mode");

  mediaQuery.matches = false;
  mediaTarget.dispatch("change");
  assert.equal(rootDataset.theme, "light");
  assert.equal(buttonAttrs.get("aria-label"), "Switch to dark mode");

  buttonTarget.dispatch("click");
  assert.equal(rootDataset.theme, "dark");
  assert.equal(rootDataset.themePref, "dark");
  assert.equal(storage.getItem("maskerade-theme"), "dark");

  buttonTarget.dispatch("click");
  assert.equal(rootDataset.theme, "light");
  assert.equal(rootDataset.themePref, "auto");
  assert.equal(storage.getItem("maskerade-theme"), null);
});

test("initCopyButtons handles success, failure, unavailable clipboard, live announcements, and timer reset", async () => {
  function makeButton(copyText) {
    const target = createEventTarget();
    return {
      ...target,
      textContent: "Copy",
      dataset: { copyText },
      classList: createClassList(),
    };
  }

  // Success + repeated click timer reset
  {
    const btn = makeButton("shasum -a 256 -c -- Maskerade-1.2.0.dmg.sha256");
    const liveRegion = { textContent: "" };
    const timers = createTimerMock();
    const written = [];

    initCopyButtons({
      document: {
        querySelector: (sel) => (sel === "[data-live-status]" ? liveRegion : null),
        querySelectorAll: (sel) => (sel === "[data-copy-text]" ? [btn] : []),
      },
      navigator: {
        clipboard: {
          async writeText(text) {
            written.push(text);
          },
        },
      },
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
    });

    await btn.dispatch("click");
    assert.deepEqual(written, ["shasum -a 256 -c -- Maskerade-1.2.0.dmg.sha256"]);
    assert.equal(btn.textContent, "Copied");
    assert.equal(btn.classList.contains("is-copied"), true);
    assert.equal(liveRegion.textContent, "Copied to clipboard");
    assert.equal(timers.active.size, 1);

    const firstTimerId = Array.from(timers.active.keys())[0];
    await btn.dispatch("click");
    assert.equal(timers.active.has(firstTimerId), false, "Prior reset timer should be cleared");
    assert.equal(timers.active.size, 1);

    timers.flushAll();
    assert.equal(btn.textContent, "Copy");
    assert.equal(btn.classList.contains("is-copied"), false);
  }

  // Clipboard write failure
  {
    const btn = makeButton("cmd");
    const liveRegion = { textContent: "" };
    const timers = createTimerMock();

    initCopyButtons({
      document: {
        querySelector: () => liveRegion,
        querySelectorAll: () => [btn],
      },
      navigator: {
        clipboard: {
          async writeText() {
            throw new Error("NotAllowedError");
          },
        },
      },
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
    });

    await btn.dispatch("click");
    assert.equal(btn.textContent, "Failed");
    assert.equal(btn.classList.contains("is-copied"), false);
    assert.equal(liveRegion.textContent, "Copy failed");
    timers.flushAll();
    assert.equal(btn.textContent, "Copy");
  }

  // Clipboard unavailable
  {
    const btn = makeButton("cmd");
    const liveRegion = { textContent: "" };
    const timers = createTimerMock();

    initCopyButtons({
      document: {
        querySelector: () => liveRegion,
        querySelectorAll: () => [btn],
      },
      navigator: {},
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
    });

    await btn.dispatch("click");
    assert.equal(btn.textContent, "Unavailable");
    assert.equal(liveRegion.textContent, "Clipboard unavailable");
    timers.flushAll();
    assert.equal(btn.textContent, "Copy");
  }
});

test("initLatestRelease handles cache hit, fetch success, stale fallback, 403/429 backoff, timeout abort, malformed 200, and filename validation", async () => {
  function createReleaseDom() {
    const downloadLinks = [{ href: RELEASES_FALLBACK_URL }, { href: RELEASES_FALLBACK_URL }];
    const versionBadges = [{ textContent: "", hidden: true }];
    const installDownloadText = { textContent: "Download for macOS" };
    const releaseMeta = { textContent: "GitHub Releases · macOS 26.0+" };
    const releaseNotesLink = { href: RELEASES_LIST_URL, textContent: "All releases" };
    const checksumCode = { textContent: "shasum -a 256 -c -- Maskerade-<version>.dmg.sha256" };
    const checksumCopyBtn = {
      dataset: { copyText: "shasum -a 256 -c -- Maskerade-<version>.dmg.sha256" },
    };

    const doc = {
      querySelectorAll(sel) {
        if (sel === "[data-download-link]") return downloadLinks;
        if (sel === "[data-release-version]") return versionBadges;
        return [];
      },
      querySelector(sel) {
        if (sel === "[data-release-notes-link]") return releaseNotesLink;
        if (sel === "[data-checksum-code]") return checksumCode;
        if (sel === "[data-checksum-copy]") return checksumCopyBtn;
        return null;
      },
      getElementById(id) {
        if (id === "install-download-text") return installDownloadText;
        if (id === "release-meta") return releaseMeta;
        return null;
      },
    };
    return {
      doc,
      downloadLinks,
      versionBadges,
      installDownloadText,
      releaseMeta,
      releaseNotesLink,
      checksumCode,
      checksumCopyBtn,
    };
  }

  const t0 = 1_700_000_000_000;

  // 1. Fetch success + checksum uses `--`
  {
    const dom = createReleaseDom();
    const storage = createMemoryStorage();
    let fetchCalls = 0;
    await initLatestRelease({
      document: dom.doc,
      storage,
      now: () => t0,
      fetch: async () => {
        fetchCalls++;
        return {
          ok: true,
          status: 200,
          headers: new Headers(),
          json: async () => createValidReleasePayload(),
        };
      },
    });
    assert.equal(fetchCalls, 1);
    assert.equal(
      dom.downloadLinks[0].href,
      "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
    );
    assert.equal(dom.versionBadges[0].textContent, "v1.2.0");
    assert.equal(dom.versionBadges[0].hidden, false);
    assert.equal(dom.installDownloadText.textContent, "Download DMG");
    assert.equal(dom.releaseNotesLink.textContent, "Release notes");
    assert.equal(dom.checksumCode.textContent, "shasum -a 256 -c -- Maskerade-1.2.0.dmg.sha256");
    assert.equal(
      dom.checksumCopyBtn.dataset.copyText,
      "shasum -a 256 -c -- Maskerade-1.2.0.dmg.sha256",
    );

    // 2. Fresh cache hit does not call fetch
    const dom2 = createReleaseDom();
    await initLatestRelease({
      document: dom2.doc,
      storage,
      now: () => t0 + 60_000,
      fetch: async () => {
        fetchCalls++;
        throw new Error("should not fetch on fresh cache");
      },
    });
    assert.equal(fetchCalls, 1);
    assert.equal(dom2.versionBadges[0].textContent, "v1.2.0");

    // 3. Stale fallback when offline/network fails (within 24h)
    const dom3 = createReleaseDom();
    await initLatestRelease({
      document: dom3.doc,
      storage,
      now: () => t0 + RELEASE_CACHE_TTL_MS + 60_000,
      fetch: async () => {
        fetchCalls++;
        throw new Error("Network offline");
      },
    });
    assert.equal(fetchCalls, 2);
    assert.equal(dom3.versionBadges[0].textContent, "v1.2.0");
    assert.equal(dom3.installDownloadText.textContent, "Download DMG");
  }

  // 4. 403 / 429 rate-limit backoff records backoff and skips network during backoff window
  {
    const dom = createReleaseDom();
    const storage = createMemoryStorage();
    writeCachedRelease(storage, createValidReleasePayload({ tag_name: "v1.1.0" }), t0);

    let fetchCalls = 0;
    const tStale = t0 + RELEASE_CACHE_TTL_MS + 5000;
    await initLatestRelease({
      document: dom.doc,
      storage,
      now: () => tStale,
      fetch: async () => {
        fetchCalls++;
        return {
          ok: false,
          status: 429,
          headers: new Headers({ "Retry-After": "180" }),
        };
      },
    });
    assert.equal(fetchCalls, 1);
    assert.equal(dom.versionBadges[0].textContent, "v1.1.0");

    // Subsequent call within 180s backoff window serves stale cache without fetching
    const dom2 = createReleaseDom();
    await initLatestRelease({
      document: dom2.doc,
      storage,
      now: () => tStale + 30_000,
      fetch: async () => {
        fetchCalls++;
        throw new Error("should be skipped during backoff");
      },
    });
    assert.equal(fetchCalls, 1);
    assert.equal(dom2.versionBadges[0].textContent, "v1.1.0");

    // 403 with X-RateLimit-Reset also records backoff and skips network during backoff window
    const storage403 = createMemoryStorage();
    let calls403 = 0;
    const resetEpoch = Math.floor((t0 + 240_000) / 1000);
    const res403 = await initLatestRelease({
      document: createReleaseDom().doc,
      storage: storage403,
      now: () => t0,
      fetch: async () => {
        calls403++;
        return {
          ok: false,
          status: 403,
          headers: new Headers({ "X-RateLimit-Reset": String(resetEpoch) }),
        };
      },
    });
    assert.equal(res403, null);
    assert.equal(calls403, 1);
    await initLatestRelease({
      document: createReleaseDom().doc,
      storage: storage403,
      now: () => t0 + 60_000,
      fetch: async () => {
        calls403++;
        throw new Error("should skip fetch during 403 backoff");
      },
    });
    assert.equal(calls403, 1);
  }

  // 5. Timeout abort preserves static fallback
  {
    const dom = createReleaseDom();
    const storage = createMemoryStorage();
    const timers = createTimerMock();
    let aborted = false;

    const p = initLatestRelease({
      document: dom.doc,
      storage,
      now: () => t0,
      timeoutMs: 100,
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
      fetch: (_url, opts) =>
        new Promise((_resolve, reject) => {
          opts.signal.addEventListener("abort", () => {
            aborted = true;
            reject(new Error("AbortError"));
          });
        }),
    });
    timers.flushAll();
    const res = await p;
    assert.equal(aborted, true);
    assert.equal(res, null);
    assert.equal(dom.installDownloadText.textContent, "Download for macOS");
  }

  // 6. Malformed or draft 200 payload does NOT clobber static download button label
  {
    for (const badPayload of [{}, { draft: true, tag_name: "v2.0.0" }, { tag_name: "invalid" }]) {
      const dom = createReleaseDom();
      const storage = createMemoryStorage();
      const res = await initLatestRelease({
        document: dom.doc,
        storage,
        now: () => t0,
        fetch: async () => ({
          ok: true,
          status: 200,
          headers: new Headers(),
          json: async () => badPayload,
        }),
      });
      assert.equal(res, null);
      assert.equal(dom.installDownloadText.textContent, "Download for macOS");
      assert.equal(dom.downloadLinks[0].href, RELEASES_FALLBACK_URL);
      assert.equal(dom.versionBadges[0].hidden, true);
    }
  }

  // 7. Unsafe asset filename (leading dash) is rejected and does not overwrite checksum command
  {
    const dom = createReleaseDom();
    const storage = createMemoryStorage();
    await initLatestRelease({
      document: dom.doc,
      storage,
      now: () => t0,
      fetch: async () => ({
        ok: true,
        status: 200,
        headers: new Headers(),
        json: async () =>
          createValidReleasePayload({
            assets: [
              {
                name: "-evil.dmg",
                size: 1234,
                browser_download_url:
                  "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/-evil.dmg",
              },
            ],
          }),
      }),
    });
    assert.equal(
      dom.checksumCode.textContent,
      "shasum -a 256 -c -- Maskerade-<version>.dmg.sha256",
    );
    assert.equal(dom.installDownloadText.textContent, "View on GitHub Releases");
  }
});

test("initRepoStars handles cache hit, fetch, 0 stars vs >=75 threshold, and progressbar ARIA attributes", async () => {
  function createStarsDom() {
    const valueEl = { textContent: "" };
    const unitEl = { textContent: " stars" };
    const starBadge = {
      hidden: true,
      textContent: "",
      querySelector(sel) {
        if (sel === "[data-star-count-value]") return valueEl;
        if (sel === "[data-star-count-unit]") return unitEl;
        return null;
      },
    };
    const homebrewBadge = {
      textContent: "75-star goal",
      classList: createClassList(["badge-amber"]),
    };
    const homebrewProgressWrap = { hidden: true };
    const progressAttrs = new Map();
    const homebrewProgressBar = {
      setAttribute: (k, v) => progressAttrs.set(k, v),
    };
    const fillProps = new Map();
    const homebrewFill = {
      style: { setProperty: (k, v) => fillProps.set(k, v) },
    };
    const homebrewProgressText = { textContent: "" };

    const doc = {
      querySelectorAll: (sel) => (sel === "[data-star-count]" ? [starBadge] : []),
      querySelector(sel) {
        if (sel === "[data-homebrew-badge]") return homebrewBadge;
        if (sel === "[data-homebrew-progress]") return homebrewProgressWrap;
        if (sel === "[data-homebrew-progressbar]") return homebrewProgressBar;
        if (sel === "[data-homebrew-fill]") return homebrewFill;
        if (sel === "[data-homebrew-progress-text]") return homebrewProgressText;
        return null;
      },
    };
    return {
      doc,
      starBadge,
      valueEl,
      unitEl,
      homebrewBadge,
      homebrewProgressWrap,
      progressAttrs,
      fillProps,
      homebrewProgressText,
    };
  }

  const t0 = 1_700_000_000_000;

  // 0 stars: hides star pill, reveals progress bar with valuenow=0 / valuemax=75
  {
    const dom = createStarsDom();
    const storage = createMemoryStorage();
    await initRepoStars({
      document: dom.doc,
      storage,
      now: () => t0,
      fetch: async () => ({
        ok: true,
        status: 200,
        headers: new Headers(),
        json: async () => ({ stargazers_count: 0 }),
      }),
    });
    assert.equal(dom.starBadge.hidden, true);
    assert.equal(dom.homebrewProgressWrap.hidden, false);
    assert.equal(dom.progressAttrs.get("aria-valuenow"), "0");
    assert.equal(dom.progressAttrs.get("aria-valuemax"), "75");
    assert.equal(dom.fillProps.get("--progress-scale"), "0");
    assert.equal(dom.homebrewBadge.classList.contains("badge-amber"), true);
    assert.equal(dom.homebrewBadge.classList.contains("badge-green"), false);
  }

  // >= 75 stars: shows pill, switches badge to green, raises valuemax to 225, caches minimal stats
  {
    const dom = createStarsDom();
    const storage = createMemoryStorage();
    let fetchCalls = 0;
    await initRepoStars({
      document: dom.doc,
      storage,
      now: () => t0,
      fetch: async () => {
        fetchCalls++;
        return {
          ok: true,
          status: 200,
          headers: new Headers(),
          json: async () => ({ stargazers_count: 90 }),
        };
      },
    });
    assert.equal(fetchCalls, 1);
    assert.equal(dom.starBadge.hidden, false);
    assert.equal(dom.valueEl.textContent, "90");
    assert.equal(dom.unitEl.textContent, " stars");
    assert.equal(dom.homebrewBadge.textContent, "90 / 225 stars");
    assert.equal(dom.homebrewBadge.classList.contains("badge-green"), true);
    assert.equal(dom.homebrewBadge.classList.contains("badge-amber"), false);
    assert.equal(dom.progressAttrs.get("aria-valuenow"), "90");
    assert.equal(dom.progressAttrs.get("aria-valuemax"), "225");
    assert.equal(dom.fillProps.get("--progress-scale"), "0.4");

    // Fresh cache hit skips fetch
    const dom2 = createStarsDom();
    await initRepoStars({
      document: dom2.doc,
      storage,
      now: () => t0 + 30_000,
      fetch: async () => {
        fetchCalls++;
        throw new Error("should use cache");
      },
    });
    assert.equal(fetchCalls, 1);
    assert.equal(dom2.valueEl.textContent, "90");
  }
});

test("initBeforeAfterSlider handles pointer drag with rAF coalescing and rect caching, keyboard navigation, badge fading, and backdrop switching", () => {
  const rootClassList = createClassList();
  const capturedOrder = [];
  const frameStyleProps = new Map();
  const frameTarget = createEventTarget();
  let rectCalls = 0;
  let currentRect = { left: 100, width: 200 };

  const frame = {
    ...frameTarget,
    dataset: { heroWallpaper: "twilight" },
    style: { setProperty: (k, v) => frameStyleProps.set(k, v) },
    getBoundingClientRect() {
      rectCalls++;
      return currentRect;
    },
    setPointerCapture(pointerId) {
      capturedOrder.push({
        pointerId,
        hadDragClass: rootClassList.contains("is-compare-dragging"),
      });
    },
  };

  const hero = { dataset: { heroMood: "twilight" } };
  const sliderAttrs = new Map();
  const slider = {
    ...createEventTarget(),
    setAttribute: (k, v) => sliderAttrs.set(k, v),
  };

  const leftBadge = { classList: createClassList() };
  const rightBadge = { classList: createClassList() };

  function makeBackdropBtn(preset) {
    const target = createEventTarget();
    const attrs = new Map([["aria-pressed", String(preset === "twilight")]]);
    return {
      ...target,
      dataset: { heroBackdrop: preset },
      attrs,
      setAttribute: (k, v) => attrs.set(k, v),
    };
  }
  const backdropBtns = [
    makeBackdropBtn("twilight"),
    makeBackdropBtn("daylight"),
    makeBackdropBtn("solar"),
    makeBackdropBtn("invalid"),
  ];

  const winTarget = createEventTarget();
  const doc = {
    documentElement: { classList: rootClassList },
    getElementById(id) {
      if (id === "top") return hero;
      if (id === "compare-frame") return frame;
      if (id === "compare-slider") return slider;
      if (id === "compare-badge-left") return leftBadge;
      if (id === "compare-badge-right") return rightBadge;
      return null;
    },
    querySelectorAll: (sel) => (sel === "[data-hero-backdrop]" ? backdropBtns : []),
  };

  const rafQueue = new Map();
  let nextRafId = 1;
  const requestAnimationFrame = (cb) => {
    const id = nextRafId++;
    rafQueue.set(id, cb);
    return id;
  };
  const cancelAnimationFrame = (id) => {
    rafQueue.delete(id);
  };
  const flushRaf = () => {
    const callbacks = Array.from(rafQueue.values());
    rafQueue.clear();
    for (const cb of callbacks) {
      cb();
    }
  };

  initBeforeAfterSlider({
    document: doc,
    window: winTarget,
    requestAnimationFrame,
    cancelAnimationFrame,
  });

  // Initial state
  assert.equal(frameStyleProps.get("--split"), "52.00%");
  assert.equal(sliderAttrs.get("aria-valuenow"), "52");
  assert.equal(sliderAttrs.get("aria-valuetext"), "52 percent unmasked, 48 percent masked");
  assert.equal(leftBadge.classList.contains("is-faded"), false);
  assert.equal(rightBadge.classList.contains("is-faded"), false);

  // Secondary mouse click ignored
  let prevented = false;
  frame.dispatch("pointerdown", {
    button: 2,
    pointerType: "mouse",
    pointerId: 1,
    clientX: 150,
    preventDefault: () => {
      prevented = true;
    },
  });
  assert.equal(rootClassList.contains("is-compare-dragging"), false);
  assert.equal(prevented, false);

  // Primary drag caches rect on pointerdown and coalesces pointermove via rAF
  frame.dispatch("pointerdown", {
    button: 0,
    pointerType: "mouse",
    pointerId: 2,
    clientX: 150,
    preventDefault: () => {
      prevented = true;
    },
  });
  assert.equal(prevented, true);
  assert.equal(rootClassList.contains("is-compare-dragging"), true);
  assert.deepEqual(capturedOrder, [{ pointerId: 2, hadDragClass: true }]);
  assert.equal(rectCalls, 1);
  assert.equal(frameStyleProps.get("--split"), "25.00%");

  frame.dispatch("pointermove", { pointerId: 2, clientX: 200 });
  frame.dispatch("pointermove", { pointerId: 2, clientX: 260 });
  assert.equal(rafQueue.size, 1, "Multiple pointermoves should coalesce into one rAF");
  assert.equal(frameStyleProps.get("--split"), "25.00%", "Should not apply until rAF runs");
  flushRaf();
  assert.equal(rectCalls, 1, "pointermove should reuse cached frameRect");
  assert.equal(frameStyleProps.get("--split"), "80.00%");
  assert.equal(rightBadge.classList.contains("is-faded"), true);

  // Window resize during drag refreshes cached rect
  currentRect = { left: 0, width: 400 };
  winTarget.dispatch("resize");
  assert.equal(rectCalls, 2);

  // Pending rAF on pointerup flushes final coordinate cleanly
  frame.dispatch("pointermove", { pointerId: 2, clientX: 40 });
  frame.dispatch("pointerup", { pointerId: 2 });
  assert.equal(rootClassList.contains("is-compare-dragging"), false);
  assert.equal(frameStyleProps.get("--split"), "10.00%");
  assert.equal(leftBadge.classList.contains("is-faded"), true);
  assert.equal(rightBadge.classList.contains("is-faded"), false);

  // pointercancel, lostpointercapture, blur clear dragging state
  for (const endAction of [
    () => frame.dispatch("pointercancel", { pointerId: 3 }),
    () => frame.dispatch("lostpointercapture", { pointerId: 3 }),
    () => winTarget.dispatch("blur"),
  ]) {
    frame.dispatch("pointerdown", {
      button: 0,
      pointerType: "mouse",
      pointerId: 3,
      clientX: 200,
      preventDefault: () => {},
    });
    assert.equal(rootClassList.contains("is-compare-dragging"), true);
    endAction();
    assert.equal(rootClassList.contains("is-compare-dragging"), false);
  }

  // Touch drag does not preventDefault
  let touchPrevented = false;
  frame.dispatch("pointerdown", {
    button: 0,
    pointerType: "touch",
    pointerId: 4,
    clientX: 200,
    preventDefault: () => {
      touchPrevented = true;
    },
  });
  assert.equal(touchPrevented, false);
  frame.dispatch("pointerup", { pointerId: 4 });

  // Keyboard navigation: Home, End, ArrowLeft/Right/Up/Down, PageUp/PageDown, Shift step
  function pressKey(key, shiftKey = false) {
    let keyPrevented = false;
    slider.dispatch("keydown", {
      key,
      shiftKey,
      preventDefault: () => {
        keyPrevented = true;
      },
    });
    return keyPrevented;
  }

  assert.equal(pressKey("Home"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "0");
  assert.equal(leftBadge.classList.contains("is-faded"), true);

  assert.equal(pressKey("ArrowRight"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "3");

  assert.equal(pressKey("ArrowUp"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "6");

  assert.equal(pressKey("ArrowUp", true), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "16");

  assert.equal(pressKey("PageUp"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "26");
  assert.equal(leftBadge.classList.contains("is-faded"), false);

  assert.equal(pressKey("ArrowDown"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "23");

  assert.equal(pressKey("ArrowLeft"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "20");
  assert.equal(leftBadge.classList.contains("is-faded"), true);

  assert.equal(pressKey("PageDown"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "10");

  assert.equal(pressKey("End"), true);
  assert.equal(sliderAttrs.get("aria-valuenow"), "100");
  assert.equal(sliderAttrs.get("aria-valuetext"), "100 percent unmasked, 0 percent masked");
  assert.equal(rightBadge.classList.contains("is-faded"), true);

  // Backdrop switching
  backdropBtns[1].dispatch("click");
  assert.equal(frame.dataset.heroWallpaper, "daylight");
  assert.equal(hero.dataset.heroMood, "daylight");
  assert.equal(backdropBtns[0].attrs.get("aria-pressed"), "false");
  assert.equal(backdropBtns[1].attrs.get("aria-pressed"), "true");

  backdropBtns[3].dispatch("click");
  assert.equal(frame.dataset.heroWallpaper, "daylight", "Invalid backdrop preset must be ignored");
});

test("site static security, integrity, and accessibility checks", () => {
  const indexPath = path.join(SITE_DIR, "index.html");
  const html = fs.readFileSync(indexPath, "utf8");

  // Every local src/href/srcset reference in index.html must resolve to an existing file in site/.
  const localRefs = new Set();
  const refPattern = /(?:src|href|srcset)\s*=\s*["']([^"']+)["']/gi;
  for (const match of html.matchAll(refPattern)) {
    const rawValue = match[1];
    for (const part of rawValue.split(",")) {
      const candidate = part.trim().split(/\s+/)[0];
      if (
        !candidate ||
        candidate.startsWith("#") ||
        candidate.startsWith("http://") ||
        candidate.startsWith("https://") ||
        candidate.startsWith("//") ||
        candidate.startsWith("mailto:") ||
        candidate.startsWith("data:")
      ) {
        continue;
      }
      localRefs.add(candidate.replace(/^\.\//, "").split(/[?#]/, 1)[0]);
    }
  }
  assert.ok(localRefs.has("styles.css"), "Expected styles.css reference");
  assert.ok(localRefs.has("app.js"), "Expected app.js reference");
  assert.ok(localRefs.has("theme-init.js"), "Expected theme-init.js reference");

  for (const relPath of localRefs) {
    const resolved = path.resolve(SITE_DIR, relPath);
    assert.ok(
      resolved.startsWith(SITE_DIR + path.sep),
      `Local reference escapes site directory: ${relPath}`,
    );
    assert.ok(fs.existsSync(resolved), `Missing referenced local file: ${relPath}`);
  }

  // Strict CSP and referrer policy meta tags present; zero inline scripts or inline styles.
  assert.match(
    html,
    /<meta\s+http-equiv="Content-Security-Policy"\s+content="default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src https:\/\/api\.github\.com; base-uri 'none'; form-action 'none';"\s*\/>/,
    "Missing strict Content-Security-Policy meta tag",
  );
  assert.match(
    html,
    /<meta\s+name="referrer"\s+content="strict-origin-when-cross-origin"\s*\/>/,
    "Missing referrer policy meta tag",
  );

  const inlineScripts = [...html.matchAll(/<script\b(?![^>]*\bsrc=)[^>]*>/gi)];
  assert.equal(inlineScripts.length, 0, "Inline <script> tags violate strict script-src 'self'");

  const inlineStyles = [...html.matchAll(/\sstyle\s*=\s*["']/gi)];
  assert.equal(inlineStyles.length, 0, "Inline style attributes violate strict style-src 'self'");

  // No external scripts or external CDN link tags.
  const externalScripts = [...html.matchAll(/<script\b[^>]*\bsrc\s*=\s*["'](?:https?:|\/\/)/gi)];
  assert.equal(externalScripts.length, 0, "External script tags are forbidden");

  const linkTags = [...html.matchAll(/<link\b[^>]*>/gi)].map((m) => m[0]);
  const externalCdnLinks = linkTags.filter((tag) => {
    const hasExternalHref = /\bhref\s*=\s*["'](?:https?:|\/\/)/i.test(tag);
    const isCanonical = /\brel\s*=\s*["']canonical["']/i.test(tag);
    return hasExternalHref && !isCanonical;
  });
  assert.equal(externalCdnLinks.length, 0, "External CDN link tags are forbidden");

  // Any target="_blank" link must include rel="noopener noreferrer".
  for (const match of html.matchAll(/<a\b[^>]*\btarget\s*=\s*["']_blank["'][^>]*>/gi)) {
    const tag = match[0];
    assert.match(
      tag,
      /\brel\s*=\s*["'][^"']*\bnoopener\b[^"']*\bnoreferrer\b[^"']*["']/i,
      `target="_blank" link missing rel="noopener noreferrer": ${tag}`,
    );
  }

  // Zero innerHTML / outerHTML / insertAdjacentHTML across all JS files in site/ and site/lib/.
  const jsFiles = [
    ...fs
      .readdirSync(SITE_DIR)
      .filter((f) => f.endsWith(".js"))
      .map((f) => path.join(SITE_DIR, f)),
    ...fs
      .readdirSync(path.join(SITE_DIR, "lib"))
      .filter((f) => f.endsWith(".js"))
      .map((f) => path.join(SITE_DIR, "lib", f)),
  ];
  assert.ok(jsFiles.length >= 5, "Expected site/*.js and site/lib/*.js files");
  for (const filePath of jsFiles) {
    const source = fs.readFileSync(filePath, "utf8");
    assert.doesNotMatch(
      source,
      /\b(?:innerHTML|outerHTML|insertAdjacentHTML)\b/,
      `Unsafe HTML sink found in ${path.relative(SITE_DIR, filePath)}`,
    );
    assert.doesNotMatch(
      source,
      /\u2014/,
      `Em dash found in ${path.relative(SITE_DIR, filePath)}`,
    );
  }

  // Required SEO, accessibility, and semantic HTML hooks.
  const metaTags = [...html.matchAll(/<meta\b[^>]*>/gi)].map((m) => m[0]);
  const hasMetaProperty = (prop) =>
    metaTags.some(
      (tag) =>
        new RegExp(`\\bproperty\\s*=\\s*["']${prop}["']`, "i").test(tag) &&
        /\bcontent\s*=\s*["'][^"']+["']/i.test(tag),
    );
  const hasMetaName = (name) =>
    metaTags.some(
      (tag) =>
        new RegExp(`\\bname\\s*=\\s*["']${name}["']`, "i").test(tag) &&
        /\bcontent\s*=\s*["'][^"']+["']/i.test(tag),
    );
  assert.ok(hasMetaProperty("og:title"), "Missing og:title");
  assert.ok(hasMetaProperty("og:image"), "Missing og:image");
  assert.ok(hasMetaProperty("og:image:alt"), "Missing og:image:alt");
  assert.ok(hasMetaName("twitter:image:alt"), "Missing twitter:image:alt");

  assert.match(html, /\brole="slider"/, 'Missing role="slider"');
  assert.match(html, /\brole="status"\s+aria-live="polite"/, "Missing polite live region");
  assert.match(html, /<aside class="homebrew-preview" aria-labelledby=/, "Homebrew preview should be an <aside>");
  assert.match(html, /<figure class="maker-note">/, "Maker note should use <figure>");
  assert.match(html, /shasum -a 256 -c -- /, "Checksum command should include -- end-of-options");
  assert.doesNotMatch(html, /sim-maskerade-slot|sim-status-wifi|footer-sep/, "Unused HTML classes remain");
  assert.doesNotMatch(html, /\u2014/, "Em dash found in site/index.html");

  // Header and hero download buttons scroll to #install; only the Install section button has data-download-link.
  const headerHtml = html.match(/<header\b[^>]*>[\s\S]*?<\/header>/i)?.[0] ?? "";
  const heroCtaHtml = html.match(/<div class="hero-cta">[\s\S]*?<\/div>/i)?.[0] ?? "";
  const installSectionHtml = html.match(/<section id="install"[\s\S]*?<\/section>/i)?.[0] ?? "";
  assert.match(
    headerHtml,
    /<a\s+class="btn btn-primary btn-sm"\s+href="#install">[\s\S]*?Download[\s\S]*?<\/a>/,
    "Header Download button should scroll to #install",
  );
  assert.doesNotMatch(headerHtml, /\bdata-download-link\b/, "Header Download button must not be rewritten by release resolver");
  assert.match(
    heroCtaHtml,
    /<a\s+class="btn btn-primary btn-lg"\s+href="#install">[\s\S]*?Download for macOS[\s\S]*?<\/a>/,
    "Hero Download button should scroll to #install",
  );
  assert.doesNotMatch(heroCtaHtml, /\bdata-download-link\b/, "Hero Download button must not be rewritten by release resolver");
  assert.match(installSectionHtml, /\bdata-download-link\b/, "Install section Download button should keep data-download-link");
  assert.equal(
    [...html.matchAll(/\bdata-download-link\b/g)].length,
    1,
    "Only the Install section download button should carry data-download-link",
  );

  const css = fs.readFileSync(path.join(SITE_DIR, "styles.css"), "utf8");
  assert.doesNotMatch(css, /feTurbulence/, "Expensive SVG feTurbulence filter should be removed");
  assert.doesNotMatch(css, /filter:\s*blur\(56px\)/, "Expensive hero blur filter should be removed");
  const heroGlowMatch = css.match(/\.hero-glow\s*\{([^}]+)\}/);
  assert.ok(heroGlowMatch, "Missing .hero-glow rule");
  assert.match(heroGlowMatch[1], /inset:\s*-110px\s+0\s+auto;/, ".hero-glow should span full hero width so gradients are not clipped");
  assert.doesNotMatch(heroGlowMatch[1], /\bwidth:/, ".hero-glow should not constrain width and clip radial gradients");
  assert.match(css, /@media\s*\(forced-colors:\s*active\)/, "Missing forced-colors support");
  assert.match(css, /animation-iteration-count:\s*1\s*!important/, "Reduced motion should cap animation iterations");
  assert.doesNotMatch(css, /\u2014/, "Em dash found in site/styles.css");
});
