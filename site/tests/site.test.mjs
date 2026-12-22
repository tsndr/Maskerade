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
} from "../lib/preview-model.js";

import {
  REPO_OWNER,
  REPO_NAME,
  RELEASES_FALLBACK_URL,
  RELEASES_API_URL,
  isTrustedDownloadUrl,
  sanitizeVersion,
  resolveLatestRelease,
  formatBytes,
} from "../lib/release-resolver.js";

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
  assert.equal(builtinGeo.specLine, "3456x2234 · 74 px bar");

  const studio = DISPLAY_PRESETS[1];
  const studioGeo = computeDisplayGeometry(studio);
  assert.equal(studioGeo.safeHeightPx, 2830);
  assert.equal(studioGeo.menuBarPt, 25);
  assert.equal(studioGeo.cornerRadiusPx, 32.6);
  assert.equal(studioGeo.specLine, "5120x2880 · 50 px bar");

  const external4k = DISPLAY_PRESETS[2];
  const extGeo = computeDisplayGeometry(external4k);
  assert.equal(extGeo.safeHeightPx, 2112);
  assert.equal(extGeo.menuBarPt, 24);
  assert.equal(extGeo.cornerRadiusPx, 32.6);
  assert.equal(extGeo.specLine, "3840x2160 · 48 px bar");

  const nonRetina = computeDisplayGeometry({
    width: 1920,
    height: 1080,
    scale: 1,
    barPx: 24,
  });
  assert.equal(nonRetina.cornerRadiusPx, 16.3);
  assert.equal(nonRetina.menuBarPt, 24);
  assert.equal(nonRetina.safeHeightPx, 1056);
  assert.equal(nonRetina.specLine, "1920x1080 · 24 px bar");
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
  assert.ok(hasMetaProperty("og:title"), "Missing required og:title meta tag");
  assert.ok(hasMetaProperty("og:image"), "Missing required og:image meta tag");

  assert.match(html, /\brole\s*=\s*["']slider["']/i, 'Missing role="slider"');
  assert.match(html, /\brole\s*=\s*["']tablist["']/i, 'Missing role="tablist"');
});
