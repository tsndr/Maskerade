export const REPO_OWNER = "tsndr";
export const REPO_NAME = "Maskerade";
export const RELEASES_FALLBACK_URL = `https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest`;
export const RELEASES_LIST_URL = `https://github.com/${REPO_OWNER}/${REPO_NAME}/releases`;
export const RELEASES_API_URL = `https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases/latest`;
export const RELEASE_CACHE_KEY = "maskerade-latest-release-v1";
export const RELEASE_CACHE_TTL_MS = 10 * 60 * 1000;
export const RELEASE_FETCH_TIMEOUT_MS = 6000;

const TRUSTED_OWNER_LOWER = REPO_OWNER.toLowerCase();
const TRUSTED_REPO_LOWER = REPO_NAME.toLowerCase();
const SEMVER_RE =
  /^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/;
const CONTROL_CHAR_RE = /[\u0000-\u001f\u007f]/;
const BYTE_UNITS = ["B", "KB", "MB", "GB", "TB"];

function isUnsafeSegment(segment) {
  if (segment === "." || segment === "..") {
    return true;
  }
  let decoded;
  try {
    decoded = decodeURIComponent(segment);
  } catch {
    return true;
  }
  return (
    decoded === "." ||
    decoded === ".." ||
    decoded.includes("/") ||
    decoded.includes("\\") ||
    CONTROL_CHAR_RE.test(decoded)
  );
}

function hasUnsafePathSegments(rawUrl, pathname) {
  if (rawUrl.includes("\\") || CONTROL_CHAR_RE.test(rawUrl)) {
    return true;
  }

  const schemeEnd = rawUrl.indexOf("://");
  const pathStart = rawUrl.indexOf("/", schemeEnd + 3);
  if (pathStart === -1) {
    return true;
  }
  const rawPath = rawUrl.slice(pathStart).split(/[?#]/, 1)[0];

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

export function isTrustedDownloadUrl(url) {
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
  if (hasUnsafePathSegments(url, parsed.pathname)) {
    return false;
  }

  const segments = parsed.pathname.split("/");
  if (
    segments.length < 5 ||
    segments[0] !== "" ||
    segments[1].toLowerCase() !== TRUSTED_OWNER_LOWER ||
    segments[2].toLowerCase() !== TRUSTED_REPO_LOWER ||
    segments[3] !== "releases"
  ) {
    return false;
  }

  return true;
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

function isSafeDmgAssetName(name) {
  return (
    typeof name === "string" &&
    name.length > 4 &&
    name.toLowerCase().endsWith(".dmg") &&
    !name.includes("/") &&
    !name.includes("\\") &&
    !CONTROL_CHAR_RE.test(name)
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
  const releaseUrl = isTrustedDownloadUrl(payload.html_url)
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
    if (!isTrustedDownloadUrl(asset.browser_download_url)) {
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

export function readCachedRelease(storage, now = Date.now(), ttlMs = RELEASE_CACHE_TTL_MS) {
  if (!storage || typeof storage.getItem !== "function") {
    return null;
  }
  let raw;
  try {
    raw = storage.getItem(RELEASE_CACHE_KEY);
  } catch {
    return null;
  }
  if (!raw) {
    return null;
  }
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (
    !parsed ||
    typeof parsed !== "object" ||
    typeof parsed.fetchedAt !== "number" ||
    !Number.isFinite(parsed.fetchedAt) ||
    now < parsed.fetchedAt ||
    now - parsed.fetchedAt >= ttlMs
  ) {
    return null;
  }
  const release = resolveLatestRelease(parsed.payload);
  return release.version ? release : null;
}

export function writeCachedRelease(storage, payload, now = Date.now()) {
  if (!storage || typeof storage.setItem !== "function") {
    return false;
  }
  try {
    storage.setItem(
      RELEASE_CACHE_KEY,
      JSON.stringify({
        fetchedAt: now,
        payload,
      }),
    );
    return true;
  } catch {
    return false;
  }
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
      isTrustedDownloadUrl(release.releaseUrl),
  );

  return {
    installButtonLabel: isDirectDownload ? "Download DMG" : "View on GitHub Releases",
    metaText: metaParts.join(" · "),
    notesUrl: hasSpecificReleaseUrl ? release.releaseUrl : RELEASES_LIST_URL,
    notesLabel: hasSpecificReleaseUrl ? "Release notes" : "All releases",
  };
}
