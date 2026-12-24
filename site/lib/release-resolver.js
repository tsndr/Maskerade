import {
  DEFAULT_CACHE_TTL_MS,
  DEFAULT_FETCH_TIMEOUT_MS,
  DEFAULT_STALE_TTL_MS,
  fetchGitHubResource,
  readCacheEntry,
  writeCacheEntry,
} from "./github-client.js";

export const REPO_OWNER = "tsndr";
export const REPO_NAME = "Maskerade";
export const RELEASES_FALLBACK_URL = `https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest`;
export const RELEASES_LIST_URL = `https://github.com/${REPO_OWNER}/${REPO_NAME}/releases`;
export const RELEASES_API_URL = `https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases/latest`;
export const RELEASE_CACHE_KEY = "maskerade-latest-release-v2";
export const RELEASE_CACHE_TTL_MS = DEFAULT_CACHE_TTL_MS;
export const RELEASE_STALE_TTL_MS = DEFAULT_STALE_TTL_MS;
export const RELEASE_FETCH_TIMEOUT_MS = DEFAULT_FETCH_TIMEOUT_MS;
export const SAFE_DMG_ASSET_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*\.dmg$/i;

const TRUSTED_OWNER_LOWER = REPO_OWNER.toLowerCase();
const TRUSTED_REPO_LOWER = REPO_NAME.toLowerCase();
const SEMVER_RE =
  /^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/;
const SAFE_TAG_SEGMENT_RE = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$/;
const SAFE_DOWNLOAD_ASSET_SEGMENT_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]/;
const BYTE_UNITS = ["B", "KB", "MB", "GB", "TB"];

function isUnsafeSegment(segment) {
  if (segment === "" || segment === "." || segment === "..") {
    return true;
  }
  let decoded;
  try {
    decoded = decodeURIComponent(segment);
  } catch {
    return true;
  }
  return (
    decoded === "" ||
    decoded === "." ||
    decoded === ".." ||
    decoded.includes("..") ||
    decoded.includes("/") ||
    decoded.includes("\\") ||
    CONTROL_CHAR_RE.test(decoded)
  );
}

function hasUnsafePathSegments(rawUrl, pathname) {
  if (
    rawUrl.includes("\\") ||
    rawUrl.includes("?") ||
    rawUrl.includes("#") ||
    CONTROL_CHAR_RE.test(rawUrl)
  ) {
    return true;
  }

  const schemeEnd = rawUrl.indexOf("://");
  const pathStart = rawUrl.indexOf("/", schemeEnd + 3);
  if (pathStart === -1) {
    return true;
  }
  const rawPath = rawUrl.slice(pathStart);

  for (const segment of rawPath.split("/").slice(1)) {
    if (isUnsafeSegment(segment)) {
      return true;
    }
  }
  for (const segment of pathname.split("/").slice(1)) {
    if (isUnsafeSegment(segment)) {
      return true;
    }
  }
  return false;
}

export function isTrustedDownloadUrl(url, kind = "any") {
  if (typeof url !== "string" || url.length === 0 || url !== url.trim()) {
    return false;
  }

  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    return false;
  }

  if (parsed.protocol !== "https:") {
    return false;
  }
  if (parsed.hostname !== "github.com" || parsed.port !== "") {
    return false;
  }
  if (parsed.username !== "" || parsed.password !== "") {
    return false;
  }
  if (parsed.search !== "" || parsed.hash !== "") {
    return false;
  }
  if (hasUnsafePathSegments(url, parsed.pathname)) {
    return false;
  }

  const segments = parsed.pathname.split("/");
  if (
    segments.length < 4 ||
    segments[0] !== "" ||
    segments[1].toLowerCase() !== TRUSTED_OWNER_LOWER ||
    segments[2].toLowerCase() !== TRUSTED_REPO_LOWER ||
    segments[3] !== "releases"
  ) {
    return false;
  }

  const isReleasePage =
    segments.length === 4 ||
    (segments.length === 5 && segments[4] === "latest") ||
    (segments.length === 6 &&
      segments[4] === "tag" &&
      SAFE_TAG_SEGMENT_RE.test(segments[5]));

  const isAssetDownload =
    segments.length === 7 &&
    segments[4] === "download" &&
    SAFE_TAG_SEGMENT_RE.test(segments[5]) &&
    SAFE_DOWNLOAD_ASSET_SEGMENT_RE.test(segments[6]);

  if (kind === "download") {
    return isAssetDownload;
  }
  if (kind === "release") {
    return isReleasePage;
  }
  return isAssetDownload || isReleasePage;
}

export function sanitizeVersion(tag) {
  if (typeof tag !== "string") {
    return null;
  }
  const trimmed = tag.trim();
  if (trimmed.length === 0 || trimmed.length > 64) {
    return null;
  }
  const match = SEMVER_RE.exec(trimmed);
  if (!match) {
    return null;
  }
  const [, major, minor, patch, prerelease, build] = match;
  let normalized = `v${major}.${minor}.${patch}`;
  if (prerelease) {
    normalized += `-${prerelease}`;
  }
  if (build) {
    normalized += `+${build}`;
  }
  return normalized;
}

export function isSafeDmgAssetName(name) {
  return (
    typeof name === "string" &&
    name.length <= 128 &&
    !name.includes("..") &&
    SAFE_DMG_ASSET_NAME_RE.test(name)
  );
}

export function resolveLatestRelease(payload) {
  const fallback = {
    version: null,
    downloadUrl: RELEASES_FALLBACK_URL,
    releaseUrl: RELEASES_FALLBACK_URL,
    assetName: null,
    sizeBytes: null,
    isDirectDownload: false,
  };

  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return fallback;
  }
  if (payload.draft === true || payload.prerelease === true) {
    return fallback;
  }

  const version = sanitizeVersion(payload.tag_name);
  const releaseUrl = isTrustedDownloadUrl(payload.html_url, "release")
    ? payload.html_url
    : RELEASES_FALLBACK_URL;

  const assets = Array.isArray(payload.assets) ? payload.assets : [];
  for (const asset of assets) {
    if (!asset || typeof asset !== "object") {
      continue;
    }
    if (!isSafeDmgAssetName(asset.name)) {
      continue;
    }
    if (!isTrustedDownloadUrl(asset.browser_download_url, "download")) {
      continue;
    }

    const sizeBytes =
      typeof asset.size === "number" && Number.isSafeInteger(asset.size) && asset.size > 0
        ? asset.size
        : null;

    return {
      version,
      downloadUrl: asset.browser_download_url,
      releaseUrl,
      assetName: asset.name,
      sizeBytes,
      isDirectDownload: true,
    };
  }

  return {
    ...fallback,
    version,
    releaseUrl,
  };
}

export function validateCachedRelease(data) {
  if (!data || typeof data !== "object" || Array.isArray(data)) {
    return null;
  }

  const version = sanitizeVersion(data.version);
  const releaseUrl = isTrustedDownloadUrl(data.releaseUrl, "release")
    ? data.releaseUrl
    : RELEASES_FALLBACK_URL;

  const hasValidDirectDownload =
    data.isDirectDownload === true &&
    isSafeDmgAssetName(data.assetName) &&
    isTrustedDownloadUrl(data.downloadUrl, "download");

  if (version === null && !hasValidDirectDownload) {
    return null;
  }

  const sizeBytes =
    hasValidDirectDownload &&
    typeof data.sizeBytes === "number" &&
    Number.isSafeInteger(data.sizeBytes) &&
    data.sizeBytes > 0
      ? data.sizeBytes
      : null;

  return {
    version,
    downloadUrl: hasValidDirectDownload ? data.downloadUrl : RELEASES_FALLBACK_URL,
    releaseUrl,
    assetName: hasValidDirectDownload ? data.assetName : null,
    sizeBytes,
    isDirectDownload: hasValidDirectDownload,
  };
}

function toMinimalRelease(releaseOrPayload) {
  if (!releaseOrPayload || typeof releaseOrPayload !== "object" || Array.isArray(releaseOrPayload)) {
    return null;
  }
  const candidate =
    "tag_name" in releaseOrPayload || "assets" in releaseOrPayload || "html_url" in releaseOrPayload
      ? resolveLatestRelease(releaseOrPayload)
      : releaseOrPayload;
  return validateCachedRelease(candidate);
}

export function formatBytes(bytes) {
  if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes <= 0) {
    return null;
  }

  let value = bytes;
  let unitIndex = 0;
  while (value >= 1024 && unitIndex < BYTE_UNITS.length - 1) {
    value /= 1024;
    unitIndex += 1;
  }

  if (unitIndex === 0) {
    return `${Math.round(value)} B`;
  }
  return `${value.toFixed(1)} ${BYTE_UNITS[unitIndex]}`;
}

export function readCachedRelease(
  storage,
  now = Date.now(),
  ttlMs = RELEASE_CACHE_TTL_MS,
  { allowStale = false, maxStaleMs = RELEASE_STALE_TTL_MS } = {},
) {
  const entry = readCacheEntry(storage, RELEASE_CACHE_KEY, validateCachedRelease, {
    now,
    ttlMs,
    maxStaleMs: allowStale ? maxStaleMs : ttlMs,
  });
  return entry ? entry.value : null;
}

export function writeCachedRelease(storage, releaseOrPayload, now = Date.now()) {
  const sanitized = toMinimalRelease(releaseOrPayload);
  if (!sanitized) {
    return false;
  }
  return writeCacheEntry(storage, RELEASE_CACHE_KEY, sanitized, now);
}

export function fetchLatestRelease({
  storage,
  now = () => Date.now(),
  fetchImpl = globalThis.fetch,
  setTimeoutImpl = globalThis.setTimeout,
  clearTimeoutImpl = globalThis.clearTimeout,
  AbortControllerImpl = globalThis.AbortController,
  timeoutMs = RELEASE_FETCH_TIMEOUT_MS,
  ttlMs = RELEASE_CACHE_TTL_MS,
  maxStaleMs = RELEASE_STALE_TTL_MS,
} = {}) {
  return fetchGitHubResource({
    url: RELEASES_API_URL,
    cacheKey: RELEASE_CACHE_KEY,
    storage,
    validateCached: validateCachedRelease,
    parseResponse(payload) {
      const release = resolveLatestRelease(payload);
      return release.version !== null || release.isDirectDownload ? release : null;
    },
    ttlMs,
    maxStaleMs,
    timeoutMs,
    now,
    fetchImpl,
    setTimeoutImpl,
    clearTimeoutImpl,
    AbortControllerImpl,
  });
}

export function formatReleasePresentation(release) {
  const version = release && release.version ? release.version : null;
  const isDirectDownload = Boolean(release && release.isDirectDownload);
  const formattedSize = release ? formatBytes(release.sizeBytes) : null;

  const metaParts = [];
  if (version) {
    metaParts.push(version);
  }
  if (isDirectDownload) {
    if (formattedSize) {
      metaParts.push(formattedSize);
    }
    metaParts.push("Universal DMG", "macOS 26.0+");
  } else {
    metaParts.push("GitHub Releases", "macOS 26.0+");
  }

  const hasSpecificReleaseUrl = Boolean(
    version &&
      release &&
      release.releaseUrl &&
      release.releaseUrl !== RELEASES_FALLBACK_URL &&
      isTrustedDownloadUrl(release.releaseUrl, "release"),
  );

  return {
    installButtonLabel: isDirectDownload ? "Download DMG" : "View on GitHub Releases",
    metaText: metaParts.join(" · "),
    notesUrl: hasSpecificReleaseUrl ? release.releaseUrl : RELEASES_LIST_URL,
    notesLabel: hasSpecificReleaseUrl ? "Release notes" : "All releases",
  };
}
