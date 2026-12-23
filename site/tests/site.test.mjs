import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  CORNER_RADIUS_PT,
  DISPLAY_PRESETS,
  WALLPAPER_PRESETS,
  computeDisplayGeometry,
  getPreviewDisplays,
  clampComparisonPosition,
  resolveTheme,
  isSupportedImageFile,
} from "../lib/preview-model.js";

import {
  REPO_OWNER,
  REPO_NAME,
  RELEASES_FALLBACK_URL,
  RELEASES_LIST_URL,
  RELEASES_API_URL,
  RELEASE_CACHE_KEY,
  RELEASE_CACHE_TTL_MS,
  RELEASE_FETCH_TIMEOUT_MS,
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

import { initBeforeAfterSlider, initThemeSwitcher } from "../app.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SITE_DIR = path.resolve(__dirname, "..");

test("preview-model exports frozen presets with expected structure", () => {
  assert.equal(CORNER_RADIUS_PT, 16.3);
  assert.ok(Object.isFrozen(DISPLAY_PRESETS));
  assert.equal(DISPLAY_PRESETS.length, 3);
  for (const preset of DISPLAY_PRESETS) {
    assert.ok(Object.isFrozen(preset));
  }

  assert.ok(Object.isFrozen(WALLPAPER_PRESETS));
  assert.equal(WALLPAPER_PRESETS.length, 3);
  for (const wp of WALLPAPER_PRESETS) {
    assert.ok(Object.isFrozen(wp));
  }

  const builtin = DISPLAY_PRESETS.find((d) => d.id === "builtin");
  const studio = DISPLAY_PRESETS.find((d) => d.id === "studio");
  const external4k = DISPLAY_PRESETS.find((d) => d.id === "external4k");
  assert.equal(builtin.hasNotch, true);
  assert.equal(builtin.kind, "laptop");
  assert.equal(studio.hasNotch, false);
  assert.equal(studio.kind, "desktop");
  assert.equal(external4k.hasNotch, false);
  assert.equal(external4k.kind, "desktop");
});

test("computeDisplayGeometry computes accurate geometry for all presets and 1x/2x scaling", () => {
  const builtin = DISPLAY_PRESETS[0];
  const builtinGeo = computeDisplayGeometry(builtin);
  assert.equal(builtinGeo.safeHeightPx, 2160);
  assert.equal(builtinGeo.menuBarPt, 37);
  assert.equal(builtinGeo.cornerRadiusPx, 32.6);
  assert.ok(Math.abs(builtinGeo.barPercent - (74 / 2234) * 100) < 1e-10);
  assert.ok(Math.abs(builtinGeo.cornerPercentX - (32.6 / 3456) * 100) < 1e-10);
  assert.ok(Math.abs(builtinGeo.cornerPercentY - (32.6 / 2160) * 100) < 1e-10);
  assert.ok(Math.abs(builtinGeo.aspectRatio - 3456 / 2234) < 1e-10);
  assert.equal(builtinGeo.specLine, "3456×2234 · 74 px bar");

  const studio = DISPLAY_PRESETS[1];
  const studioGeo = computeDisplayGeometry(studio);
  assert.equal(studioGeo.safeHeightPx, 2830);
  assert.equal(studioGeo.menuBarPt, 25);
  assert.equal(studioGeo.cornerRadiusPx, 32.6);
  assert.equal(studioGeo.specLine, "5120×2880 · 50 px bar");

  const external4k = DISPLAY_PRESETS[2];
  const extGeo = computeDisplayGeometry(external4k);
  assert.equal(extGeo.safeHeightPx, 2112);
  assert.equal(extGeo.menuBarPt, 24);
  assert.equal(extGeo.cornerRadiusPx, 32.6);
  assert.equal(extGeo.specLine, "3840×2160 · 48 px bar");

  const nonRetina = computeDisplayGeometry({
    width: 1920,
    height: 1080,
    scale: 1,
    barPx: 24,
  });
  assert.equal(nonRetina.cornerRadiusPx, 16.3);
  assert.equal(nonRetina.menuBarPt, 24);
  assert.equal(nonRetina.safeHeightPx, 1056);
  assert.equal(nonRetina.specLine, "1920×1080 · 24 px bar");
});

test("computeDisplayGeometry rejects invalid inputs", () => {
  assert.throws(() => computeDisplayGeometry(null), TypeError);
  assert.throws(
    () => computeDisplayGeometry({ width: 0, height: 1080, scale: 2, barPx: 48 }),
    RangeError,
  );
  assert.throws(
    () => computeDisplayGeometry({ width: 1920, height: -10, scale: 2, barPx: 48 }),
    RangeError,
  );
  assert.throws(
    () => computeDisplayGeometry({ width: 1920, height: 1080, scale: 0, barPx: 48 }),
    RangeError,
  );
  assert.throws(
    () => computeDisplayGeometry({ width: 1920, height: 1080, scale: 2, barPx: -1 }),
    RangeError,
  );
  assert.throws(
    () => computeDisplayGeometry({ width: 1920, height: 1080, scale: 2, barPx: 1080 }),
    RangeError,
  );
  assert.throws(
    () => computeDisplayGeometry({ width: NaN, height: 1080, scale: 2, barPx: 48 }),
    RangeError,
  );
});

test("getPreviewDisplays resolves dual, single presets, and unknown fallback", () => {
  const dual = getPreviewDisplays("dual");
  assert.deepEqual(
    dual.map((d) => d.id),
    ["builtin", "studio"],
  );

  assert.deepEqual(
    getPreviewDisplays("builtin").map((d) => d.id),
    ["builtin"],
  );
  assert.deepEqual(
    getPreviewDisplays("studio").map((d) => d.id),
    ["studio"],
  );
  assert.deepEqual(
    getPreviewDisplays("external4k").map((d) => d.id),
    ["external4k"],
  );
  assert.deepEqual(
    getPreviewDisplays("unknown").map((d) => d.id),
    ["builtin"],
  );
  assert.deepEqual(
    getPreviewDisplays(undefined).map((d) => d.id),
    ["builtin"],
  );
});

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

test("isSupportedImageFile accepts image MIME types and HEIC/HEIF extension fallbacks", () => {
  assert.equal(isSupportedImageFile({ name: "photo.jpg", type: "image/jpeg" }), true);
  assert.equal(isSupportedImageFile({ name: "photo.heic", type: "image/heic" }), true);
  assert.equal(isSupportedImageFile({ name: "photo.heic", type: "" }), true);
  assert.equal(isSupportedImageFile({ name: "PHOTO.HEIF", type: "" }), true);
  assert.equal(isSupportedImageFile({ name: "wall.heic", type: "application/octet-stream" }), true);
  assert.equal(isSupportedImageFile({ name: "wall.webp", type: "" }), true);

  assert.equal(isSupportedImageFile({ name: "doc.pdf", type: "application/pdf" }), false);
  assert.equal(isSupportedImageFile({ name: "spoof.heic", type: "text/html" }), false);
  assert.equal(isSupportedImageFile({ name: "notes.txt", type: "" }), false);
  assert.equal(isSupportedImageFile(null), false);
  assert.equal(isSupportedImageFile(undefined), false);
});

test("release-resolver constants and isTrustedDownloadUrl validation", () => {
  assert.equal(REPO_OWNER, "tsndr");
  assert.equal(REPO_NAME, "Maskerade");
  assert.equal(RELEASES_FALLBACK_URL, "https://github.com/tsndr/Maskerade/releases/latest");
  assert.equal(
    RELEASES_API_URL,
    "https://api.github.com/repos/tsndr/Maskerade/releases/latest",
  );

  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg",
    ),
    true,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/TSNDR/maskerade/releases/download/v1.0.0/Maskerade.dmg",
    ),
    true,
  );
  assert.equal(isTrustedDownloadUrl(RELEASES_FALLBACK_URL), true);

  assert.equal(
    isTrustedDownloadUrl(
      "http://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://evil.github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com.evil.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/other/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://user:pass@github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/../v1.0.0/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(
    isTrustedDownloadUrl(
      "https://github.com/tsndr/Maskerade/releases/download/%2e%2e/Maskerade.dmg",
    ),
    false,
  );
  assert.equal(isTrustedDownloadUrl("javascript:alert(1)"), false);
  assert.equal(isTrustedDownloadUrl(""), false);
  assert.equal(isTrustedDownloadUrl(null), false);
});

test("sanitizeVersion normalizes valid semver tags and rejects invalid tags", () => {
  assert.equal(sanitizeVersion("v1.0.0"), "v1.0.0");
  assert.equal(sanitizeVersion("1.2.3"), "v1.2.3");
  assert.equal(sanitizeVersion("  v1.2.3-beta.1  "), "v1.2.3-beta.1");
  assert.equal(sanitizeVersion("2.0.0-rc.1+build.42"), "v2.0.0-rc.1+build.42");

  assert.equal(sanitizeVersion("v1.0"), null);
  assert.equal(sanitizeVersion("v01.2.3"), null);
  assert.equal(sanitizeVersion("latest"), null);
  assert.equal(sanitizeVersion("v1.0.0<script>"), null);
  assert.equal(sanitizeVersion(""), null);
  assert.equal(sanitizeVersion(null), null);
  assert.equal(sanitizeVersion(123), null);
});

test("resolveLatestRelease resolves trusted DMG asset and prefers DMG over zip/sha256", () => {
  const payload = {
    tag_name: "v1.2.0",
    draft: false,
    prerelease: false,
    html_url: "https://github.com/tsndr/Maskerade/releases/tag/v1.2.0",
    assets: [
      {
        name: "Maskerade-1.2.0.zip",
        size: 3800000,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.zip",
      },
      {
        name: "Maskerade-1.2.0.dmg.sha256",
        size: 96,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg.sha256",
      },
      {
        name: "Maskerade-1.2.0.dmg",
        size: 4404019,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
      },
    ],
  };

  assert.deepEqual(resolveLatestRelease(payload), {
    version: "v1.2.0",
    downloadUrl:
      "https://github.com/tsndr/Maskerade/releases/download/v1.2.0/Maskerade-1.2.0.dmg",
    releaseUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.2.0",
    assetName: "Maskerade-1.2.0.dmg",
    sizeBytes: 4404019,
    isDirectDownload: true,
  });
});

test("resolveLatestRelease rejects untrusted URLs, javascript: URLs, drafts, prereleases, and malformed payloads", () => {
  const untrustedPayload = {
    tag_name: "v1.2.0",
    draft: false,
    prerelease: false,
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
  };
  assert.deepEqual(resolveLatestRelease(untrustedPayload), {
    version: "v1.2.0",
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: RELEASES_FALLBACK_URL,
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  });

  const draftPayload = {
    tag_name: "v2.0.0",
    draft: true,
    prerelease: false,
    html_url: "https://github.com/tsndr/Maskerade/releases/tag/v2.0.0",
    assets: [
      {
        name: "Maskerade-2.0.0.dmg",
        size: 4404019,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v2.0.0/Maskerade-2.0.0.dmg",
      },
    ],
  };
  assert.deepEqual(resolveLatestRelease(draftPayload), {
    version: null,
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: RELEASES_FALLBACK_URL,
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  });

  const prereleasePayload = { ...draftPayload, draft: false, prerelease: true };
  assert.deepEqual(resolveLatestRelease(prereleasePayload), {
    version: null,
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: RELEASES_FALLBACK_URL,
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  });

  for (const invalid of [null, undefined, "", [], {}, { assets: "bad" }]) {
    assert.deepEqual(resolveLatestRelease(invalid), {
      version: null,
      downloadUrl: RELEASES_FALLBACK_URL,
      releaseUrl: RELEASES_FALLBACK_URL,
      assetName: null,
      sizeBytes: null,
      isDirectDownload: false,
    });
  }
});

test("formatBytes formats byte counts and rejects non-positive or invalid values", () => {
  assert.equal(formatBytes(512), "512 B");
  assert.equal(formatBytes(1536), "1.5 KB");
  assert.equal(formatBytes(4404019), "4.2 MB");
  assert.equal(formatBytes(1073741824), "1.0 GB");

  assert.equal(formatBytes(0), null);
  assert.equal(formatBytes(-100), null);
  assert.equal(formatBytes(NaN), null);
  assert.equal(formatBytes(Infinity), null);
  assert.equal(formatBytes("4096"), null);
  assert.equal(formatBytes(null), null);
});

test("release cache helpers enforce TTL, re-validate payloads, and ignore storage errors", () => {
  assert.equal(RELEASE_CACHE_TTL_MS, 10 * 60 * 1000);
  assert.equal(RELEASE_FETCH_TIMEOUT_MS, 6000);

  const backing = new Map();
  const storage = {
    getItem: (key) => (backing.has(key) ? backing.get(key) : null),
    setItem: (key, value) => backing.set(key, value),
  };

  const payload = {
    tag_name: "v1.0.0",
    draft: false,
    prerelease: false,
    html_url: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
    assets: [
      {
        name: "Maskerade-1.0.0.dmg",
        size: 4404019,
        browser_download_url:
          "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg",
      },
    ],
  };

  const t0 = 1_700_000_000_000;
  assert.equal(writeCachedRelease(storage, payload, t0), true);
  assert.ok(backing.has(RELEASE_CACHE_KEY));

  const fresh = readCachedRelease(storage, t0 + 60_000);
  assert.equal(fresh.version, "v1.0.0");
  assert.equal(fresh.isDirectDownload, true);

  assert.equal(readCachedRelease(storage, t0 + RELEASE_CACHE_TTL_MS), null);
  assert.equal(readCachedRelease(storage, t0 - 1), null);

  backing.set(RELEASE_CACHE_KEY, "{not-valid-json");
  assert.equal(readCachedRelease(storage, t0 + 1000), null);

  const throwingStorage = {
    getItem() {
      throw new Error("denied");
    },
    setItem() {
      throw new Error("denied");
    },
  };
  assert.equal(writeCachedRelease(throwingStorage, payload, t0), false);
  assert.equal(readCachedRelease(throwingStorage, t0), null);
});

test("formatReleasePresentation distinguishes direct DMG vs GitHub Releases fallback and preserves /releases link", () => {
  const direct = formatReleasePresentation({
    version: "v1.0.0",
    downloadUrl:
      "https://github.com/tsndr/Maskerade/releases/download/v1.0.0/Maskerade-1.0.0.dmg",
    releaseUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
    assetName: "Maskerade-1.0.0.dmg",
    sizeBytes: 4404019,
    isDirectDownload: true,
  });
  assert.deepEqual(direct, {
    installButtonLabel: "Download DMG",
    metaText: "v1.0.0 · 4.2 MB · Universal DMG · macOS 26.0+",
    notesUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
    notesLabel: "Release notes",
  });

  const noDmgFallback = formatReleasePresentation({
    version: "v1.0.0",
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  });
  assert.deepEqual(noDmgFallback, {
    installButtonLabel: "View on GitHub Releases",
    metaText: "v1.0.0 · GitHub Releases · macOS 26.0+",
    notesUrl: "https://github.com/tsndr/Maskerade/releases/tag/v1.0.0",
    notesLabel: "Release notes",
  });

  const genericFallback = formatReleasePresentation({
    version: null,
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: RELEASES_FALLBACK_URL,
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  });
  assert.deepEqual(genericFallback, {
    installButtonLabel: "View on GitHub Releases",
    metaText: "GitHub Releases · macOS 26.0+",
    notesUrl: RELEASES_LIST_URL,
    notesLabel: "All releases",
  });
});

test("site static integrity checks", (t) => {
  const indexPath = path.join(SITE_DIR, "index.html");
  if (!fs.existsSync(indexPath)) {
    t.skip("site/index.html not present yet");
    return;
  }

  const html = fs.readFileSync(indexPath, "utf8");

  const assetRefs = new Set();
  const assetPattern = /(?:src|href|srcset)\s*=\s*["']([^"']+)["']/gi;
  for (const match of html.matchAll(assetPattern)) {
    const rawValue = match[1];
    for (const part of rawValue.split(",")) {
      const candidate = part.trim().split(/\s+/)[0].replace(/^\.\//, "");
      if (candidate.startsWith("assets/")) {
        assetRefs.add(candidate.split(/[?#]/, 1)[0]);
      }
    }
  }
  for (const relPath of assetRefs) {
    const resolved = path.resolve(SITE_DIR, relPath);
    assert.ok(
      resolved.startsWith(SITE_DIR + path.sep),
      `Asset reference escapes site directory: ${relPath}`,
    );
    assert.ok(fs.existsSync(resolved), `Missing referenced asset: ${relPath}`);
  }

  const externalScripts = [...html.matchAll(/<script\b[^>]*\bsrc\s*=\s*["'](?:https?:|\/\/)/gi)];
  assert.equal(
    externalScripts.length,
    0,
    `External script tags are forbidden: ${externalScripts.map((m) => m[0]).join(", ")}`,
  );

  const linkTags = [...html.matchAll(/<link\b[^>]*>/gi)].map((m) => m[0]);
  const externalCdnLinks = linkTags.filter((tag) => {
    const hasExternalHref = /\bhref\s*=\s*["'](?:https?:|\/\/)/i.test(tag);
    const isCanonical = /\brel\s*=\s*["']canonical["']/i.test(tag);
    return hasExternalHref && !isCanonical;
  });
  assert.equal(
    externalCdnLinks.length,
    0,
    `External CDN link tags are forbidden: ${externalCdnLinks.join(", ")}`,
  );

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
  assert.ok(hasMetaProperty("og:title"), "Missing required og:title meta tag");
  assert.ok(hasMetaProperty("og:image"), "Missing required og:image meta tag");
  assert.ok(hasMetaProperty("og:image:alt"), "Missing required og:image:alt meta tag");
  assert.ok(hasMetaName("twitter:image:alt"), "Missing required twitter:image:alt meta tag");

  assert.match(html, /apple-touch-icon\.png/, "Missing apple-touch-icon.png reference");
  assert.doesNotMatch(html, /\bdata-download-label\b/, "Dead data-download-label attribute found");
  assert.match(html, /\brole\s*=\s*["']slider["']/i, 'Missing role="slider"');
  assert.doesNotMatch(html, /id="preview"/, "Interactive preview section should be removed");
  assert.doesNotMatch(html, /href="#preview"/, "Nav should not link to removed #preview section");
  assert.doesNotMatch(html, /id="how-it-works"/, "How It Works section should be removed");
  assert.doesNotMatch(html, /href="#how-it-works"/, "Nav should not link to removed #how-it-works section");

  assert.doesNotMatch(html, /<p\b[^>]*\bstyle\s*=/i, "Inline style attribute found on <p> element");
  assert.match(
    html,
    /<p\s+class="source-details-note">/,
    "Uninstall paragraph should use .source-details-note class",
  );
  assert.match(
    html,
    /~\/Library\/Application Support\/Maskerade<\/code>/,
    "Uninstall instructions should include Application Support directory",
  );
  assert.match(
    html,
    /~\/Library\/Preferences\/dev\.tsndr\.maskerade\.plist<\/code>/,
    "Uninstall instructions should include preferences plist",
  );

  assert.match(html, /\bdata-checksum-code\b/, "Missing data-checksum-code attribute");
  assert.match(html, /\bdata-checksum-copy\b/, "Missing data-checksum-copy attribute");

  assert.match(
    html,
    /<path\s+d="M12 17v3"\s*\/>/,
    "Feature 1 monitor icon missing vertical stand stem",
  );
  const feature2Block = html.match(
    /<div class="feature-icon"[^>]*>((?:(?!<\/div>)[\s\S])*)<\/div>\s*<h3>Continuous 16\.3 pt corners<\/h3>/,
  );
  assert.ok(feature2Block, "Could not locate Feature 2 SVG block");
  const feature2Paths = [...feature2Block[1].matchAll(/<path\s+d="([^"]+)"/g)].map((m) => m[1]);
  assert.ok(feature2Paths.length >= 1, "Feature 2 SVG must contain path elements");
  assert.ok(
    /[Zz]\s*$/.test(feature2Paths[0]),
    `Feature 2 outer SVG path must be closed (ending with Z): ${feature2Paths[0]}`,
  );

  assert.match(html, /data-hero-backdrop="daylight"/, "Hero backdrop switcher should include daylight preset");
  assert.match(html, /id="homebrew-cask"/, "Missing Homebrew Cask goal section");
  assert.match(html, /\bdata-star-count\b/, "Missing data-star-count hook");
  assert.match(html, /\bdata-homebrew-badge\b/, "Missing data-homebrew-badge hook");
  assert.match(html, /\bdata-homebrew-progressbar\b/, "Missing data-homebrew-progressbar hook");
  assert.match(html, /brew install --cask maskerade/, "Missing planned Homebrew cask command");
  assert.match(html, /maximized windows/i, "Landing copy should highlight maximized windows pain point");
  assert.match(html, /Star on GitHub/, "Landing copy should include Star on GitHub CTA");
  assert.match(html, /class="maker-note"/, "Missing cozy maker note");
  assert.match(html, /data-hero-mood="twilight"/, "Hero should declare initial ambient mood");
  assert.match(html, /\bdata-theme-toggle\b/, "Header should render single icon theme toggle");
  assert.doesNotMatch(
    html,
    /\bdata-theme-option\b/,
    "Multi-button theme switcher should be replaced by single icon toggle",
  );
  assert.doesNotMatch(html, /—/, "Em dash found in site/index.html");
});

test("repo-stats validates GitHub payloads, caches with TTL, and formats Homebrew star milestones", () => {
  assert.equal(REPO_API_URL, "https://api.github.com/repos/tsndr/Maskerade");
  assert.equal(HOMEBREW_COMMUNITY_STARS, 75);
  assert.equal(HOMEBREW_SELF_SUBMIT_STARS, 225);
  assert.equal(REPO_STATS_CACHE_TTL_MS, 10 * 60 * 1000);

  assert.deepEqual(resolveRepoStats({ stargazers_count: 0 }), { stars: 0 });
  assert.deepEqual(resolveRepoStats({ stargazers_count: 42 }), { stars: 42 });
  for (const invalid of [
    null,
    undefined,
    [],
    {},
    { stargazers_count: -1 },
    { stargazers_count: 12.5 },
    { stargazers_count: "42" },
    { stargazers_count: NaN },
  ]) {
    assert.equal(resolveRepoStats(invalid), null);
  }

  assert.deepEqual(formatHomebrewStarProgress(15), {
    stars: 15,
    target: 75,
    percent: 20,
    badgeText: "15 / 75 stars",
    progressText: "60 more stars to unlock official Homebrew Cask",
    reachedCommunityGoal: false,
  });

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

  assert.equal(formatHomebrewStarProgress(-1), null);
  assert.equal(formatHomebrewStarProgress(null), null);

  const backing = new Map();
  const storage = {
    getItem: (key) => (backing.has(key) ? backing.get(key) : null),
    setItem: (key, value) => backing.set(key, value),
  };

  const t0 = 1_700_000_000_000;
  assert.equal(writeCachedRepoStats(storage, { stargazers_count: 33 }, t0), true);
  assert.ok(backing.has(REPO_STATS_CACHE_KEY));
  assert.deepEqual(readCachedRepoStats(storage, t0 + 60_000), { stars: 33 });
  assert.equal(readCachedRepoStats(storage, t0 + REPO_STATS_CACHE_TTL_MS), null);
  assert.equal(readCachedRepoStats(storage, t0 - 1), null);

  backing.set(REPO_STATS_CACHE_KEY, "{broken");
  assert.equal(readCachedRepoStats(storage, t0 + 1000), null);

  const throwingStorage = {
    getItem() {
      throw new Error("denied");
    },
    setItem() {
      throw new Error("denied");
    },
  };
  assert.equal(writeCachedRepoStats(throwingStorage, { stargazers_count: 10 }, t0), false);
  assert.equal(readCachedRepoStats(throwingStorage, t0), null);
});

test("site stylesheet and app hygiene checks", () => {
  const css = fs.readFileSync(path.join(SITE_DIR, "styles.css"), "utf8");
  const appJs = fs.readFileSync(path.join(SITE_DIR, "app.js"), "utf8");
  const repoStatsJs = fs.readFileSync(path.join(SITE_DIR, "lib", "repo-stats.js"), "utf8");

  assert.doesNotMatch(css, /--accent-coral\b/, "Unused --accent-coral custom property found");
  assert.doesNotMatch(css, /--bg-elevated\b/, "Unused --bg-elevated custom property found");
  assert.match(css, /--compare-border\s*:/, "Missing --compare-border custom property");
  assert.doesNotMatch(
    css,
    /\.compare-frame\s*\{[^}]*cursor\s*:/s,
    ".compare-frame should not set a drag cursor",
  );
  assert.match(
    css,
    /\.compare-slider\s*\{[^}]*cursor:\s*ew-resize;/s,
    ".compare-slider should set cursor: ew-resize",
  );
  assert.match(
    css,
    /:root\.is-compare-dragging,\s*:root\.is-compare-dragging\s*\*\s*\{[^}]*cursor:\s*ew-resize\s*!important;/s,
    "Active compare drag should keep ew-resize cursor across the document",
  );
  assert.doesNotMatch(css, /\.studio-card\b/, "Removed studio CSS should not remain");
  assert.doesNotMatch(css, /\.preview-stage\b/, "Removed preview stage CSS should not remain");
  assert.doesNotMatch(css, /\.pipeline-grid\b/, "Removed How It Works CSS should not remain");
  assert.doesNotMatch(css, /\.trust-callout\b/, "Removed trust callout CSS should not remain");
  assert.match(
    css,
    /\.source-details-body\s+p\s*\{[^}]*overflow-wrap:\s*anywhere;/s,
    ".source-details-body p should wrap long paths",
  );
  assert.match(
    css,
    /\.source-details-body\s+code\s*\{[^}]*overflow-wrap:\s*anywhere;/s,
    ".source-details-body code should wrap long paths",
  );
  assert.match(
    css,
    /\.compare-before\s*\{[^}]*clip-path:\s*inset\(0 calc\(100% - var\(--split/s,
    ".compare-before should clip to the left of the split",
  );
  assert.match(
    css,
    /\.compare-after\s*\{[^}]*z-index:\s*2;/s,
    ".compare-after should stack above .compare-before",
  );
  assert.match(
    css,
    /\.compare-after\s+\.compare-wallpaper-surface\s*\{[^}]*clip-path:\s*inset\(var\(--menubar-h\) 0 0 0 round 16px\);/s,
    ".compare-after wallpaper should clip directly below the menu bar with rounded corners",
  );
  assert.match(
    css,
    /\.sim-menubar-masked\s*\{[^}]*background:\s*#000000;/s,
    ".sim-menubar-masked should stay solid black",
  );
  assert.match(appJs, /data-checksum-code/, "app.js should sync data-checksum-code");
  assert.match(appJs, /data-checksum-copy/, "app.js should sync data-checksum-copy");
  assert.match(appJs, /data-star-count/, "app.js should sync data-star-count");
  assert.match(appJs, /data-homebrew-badge/, "app.js should sync data-homebrew-badge");
  assert.match(appJs, /dataset\.heroMood/, "app.js should sync hero ambient mood with backdrop");
  assert.match(css, /\.theme-toggle\s*\{/, "Missing .theme-toggle icon button styles");
  assert.doesNotMatch(css, /\.theme-switch\b/, "Removed .theme-switch CSS should not remain");
  assert.doesNotMatch(css, /\.theme-btn\b/, "Removed .theme-btn CSS should not remain");
  assert.doesNotMatch(css, /—/, "Em dash found in site/styles.css");
  assert.doesNotMatch(appJs, /—/, "Em dash found in site/app.js");
  assert.doesNotMatch(repoStatsJs, /—/, "Em dash found in site/lib/repo-stats.js");
});

test("initBeforeAfterSlider keeps ew-resize drag class active only while dragging", () => {
  function createClassList() {
    const classes = new Set();
    return {
      contains: (name) => classes.has(name),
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
      dispatch(type, event = {}) {
        for (const fn of listeners.get(type) || []) {
          fn(event);
        }
      },
    };
  }

  const rootClassList = createClassList();
  const capturedOrder = [];
  const frameStyleProps = new Map();
  const frameTarget = createEventTarget();
  const frame = {
    ...frameTarget,
    dataset: {},
    style: { setProperty: (k, v) => frameStyleProps.set(k, v) },
    getBoundingClientRect: () => ({ left: 100, width: 200 }),
    setPointerCapture(pointerId) {
      capturedOrder.push({
        pointerId,
        hadDragClass: rootClassList.contains("is-compare-dragging"),
      });
    },
  };

  const sliderAttrs = new Map();
  const slider = {
    ...createEventTarget(),
    setAttribute: (k, v) => sliderAttrs.set(k, v),
  };

  const leftBadge = { classList: createClassList() };
  const rightBadge = { classList: createClassList() };
  const winTarget = createEventTarget();

  const prevDocument = globalThis.document;
  const prevWindow = globalThis.window;

  globalThis.document = {
    documentElement: { classList: rootClassList },
    getElementById(id) {
      if (id === "compare-frame") return frame;
      if (id === "compare-slider") return slider;
      if (id === "compare-badge-left") return leftBadge;
      if (id === "compare-badge-right") return rightBadge;
      return null;
    },
    querySelectorAll: () => [],
  };
  globalThis.window = winTarget;

  try {
    initBeforeAfterSlider();
    assert.equal(rootClassList.contains("is-compare-dragging"), false);

    // Secondary mouse click should be ignored.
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

    // Primary mouse drag sets drag class before pointer capture and keeps it through move.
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
    assert.equal(frameStyleProps.get("--split"), "25.00%");

    frame.dispatch("pointermove", { pointerId: 2, clientX: 250 });
    assert.equal(rootClassList.contains("is-compare-dragging"), true);
    assert.equal(frameStyleProps.get("--split"), "75.00%");

    // Releasing pointer clears drag class and stops tracking further moves.
    frame.dispatch("pointerup", { pointerId: 2 });
    assert.equal(rootClassList.contains("is-compare-dragging"), false);
    frame.dispatch("pointermove", { pointerId: 2, clientX: 120 });
    assert.equal(frameStyleProps.get("--split"), "75.00%");

    // pointercancel, lostpointercapture, and window blur all clear drag state.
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

    // Touch drag does not call preventDefault so vertical scroll remains intact.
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
    assert.equal(rootClassList.contains("is-compare-dragging"), true);
    frame.dispatch("pointerup", { pointerId: 4 });
    assert.equal(rootClassList.contains("is-compare-dragging"), false);
  } finally {
    globalThis.document = prevDocument;
    globalThis.window = prevWindow;
  }
});

test("initThemeSwitcher toggles between dark and light via single icon button and tracks system auto mode", () => {
  const listeners = new Map();
  const mediaListeners = [];
  const buttonAttrs = new Map();
  const stored = new Map();

  const toggleButton = {
    setAttribute: (k, v) => buttonAttrs.set(k, v),
    addEventListener(type, fn) {
      if (!listeners.has(type)) {
        listeners.set(type, []);
      }
      listeners.get(type).push(fn);
    },
    click() {
      for (const fn of listeners.get("click") || []) {
        fn();
      }
    },
  };

  const mediaQuery = {
    matches: true,
    addEventListener(type, fn) {
      if (type === "change") {
        mediaListeners.push(fn);
      }
    },
  };

  const rootDataset = { themePref: "auto", theme: "dark" };
  const prevDocument = globalThis.document;
  const prevWindow = globalThis.window;
  const prevLocalStorageDesc = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

  globalThis.document = {
    documentElement: { dataset: rootDataset },
    querySelector: (selector) => (selector === "[data-theme-toggle]" ? toggleButton : null),
  };
  globalThis.window = {
    matchMedia: () => mediaQuery,
  };
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    writable: true,
    value: {
      setItem: (k, v) => stored.set(k, v),
      removeItem: (k) => stored.delete(k),
    },
  });

  try {
    initThemeSwitcher();
    assert.equal(rootDataset.theme, "dark");
    assert.equal(rootDataset.themePref, "auto");
    assert.equal(buttonAttrs.get("aria-label"), "Switch to light mode");
    assert.equal(buttonAttrs.get("title"), "Switch to light mode");
    assert.equal(stored.size, 0);

    // System preference change updates resolved theme while in auto mode.
    mediaQuery.matches = false;
    for (const fn of mediaListeners) {
      fn();
    }
    assert.equal(rootDataset.theme, "light");
    assert.equal(rootDataset.themePref, "auto");
    assert.equal(buttonAttrs.get("aria-label"), "Switch to dark mode");

    // Clicking toggles from light (OS) to dark and persists explicit override.
    toggleButton.click();
    assert.equal(rootDataset.theme, "dark");
    assert.equal(rootDataset.themePref, "dark");
    assert.equal(buttonAttrs.get("aria-label"), "Switch to light mode");
    assert.equal(stored.get("maskerade-theme"), "dark");

    // System preference change does not override explicit user selection.
    mediaQuery.matches = false;
    for (const fn of mediaListeners) {
      fn();
    }
    assert.equal(rootDataset.theme, "dark");
    assert.equal(rootDataset.themePref, "dark");

    // Clicking back to light (matching OS setting) deletes maskerade-theme and returns to auto.
    toggleButton.click();
    assert.equal(rootDataset.theme, "light");
    assert.equal(rootDataset.themePref, "auto");
    assert.equal(buttonAttrs.get("aria-label"), "Switch to dark mode");
    assert.equal(stored.has("maskerade-theme"), false);

    // System preference changes take effect again once back in auto mode.
    mediaQuery.matches = true;
    for (const fn of mediaListeners) {
      fn();
    }
    assert.equal(rootDataset.theme, "dark");
    assert.equal(rootDataset.themePref, "auto");
    assert.equal(buttonAttrs.get("aria-label"), "Switch to light mode");
  } finally {
    globalThis.document = prevDocument;
    globalThis.window = prevWindow;
    if (prevLocalStorageDesc) {
      Object.defineProperty(globalThis, "localStorage", prevLocalStorageDesc);
    } else {
      delete globalThis.localStorage;
    }
  }
});
