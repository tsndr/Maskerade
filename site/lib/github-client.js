export const DEFAULT_CACHE_TTL_MS = 10 * 60 * 1000;
export const DEFAULT_STALE_TTL_MS = 24 * 60 * 60 * 1000;
export const DEFAULT_RATE_LIMIT_BACKOFF_MS = 10 * 60 * 1000;
export const MAX_RATE_LIMIT_BACKOFF_MS = 60 * 60 * 1000;
export const DEFAULT_FETCH_TIMEOUT_MS = 6000;
export const RATE_LIMIT_STORAGE_KEY = "maskerade-github-rate-limit-until-v1";

const STORAGE_PROBE_KEY = "__maskerade_storage_probe__";

function isUsableStorage(storage) {
  if (
    !storage ||
    typeof storage.getItem !== "function" ||
    typeof storage.setItem !== "function"
  ) {
    return false;
  }
  try {
    storage.setItem(STORAGE_PROBE_KEY, "1");
    if (typeof storage.removeItem === "function") {
      storage.removeItem(STORAGE_PROBE_KEY);
    }
    return true;
  } catch {
    return false;
  }
}

export function getCacheStorage(win = typeof window !== "undefined" ? window : null) {
  if (!win) {
    return null;
  }
  for (const name of ["localStorage", "sessionStorage"]) {
    try {
      const candidate = win[name];
      if (isUsableStorage(candidate)) {
        return candidate;
      }
    } catch {
      // Ignore SecurityError when storage is disabled.
    }
  }
  return null;
}

export function readCacheEntry(
  storage,
  key,
  validate,
  { now = Date.now(), ttlMs = DEFAULT_CACHE_TTL_MS, maxStaleMs = DEFAULT_STALE_TTL_MS } = {},
) {
  if (!storage || typeof storage.getItem !== "function") {
    return null;
  }

  let raw;
  try {
    raw = storage.getItem(key);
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
    now < parsed.fetchedAt
  ) {
    return null;
  }

  const age = now - parsed.fetchedAt;
  const effectiveMaxStale = Math.max(ttlMs, maxStaleMs);
  if (age >= effectiveMaxStale) {
    return null;
  }

  const value = validate(parsed.data);
  if (value === null || value === undefined) {
    return null;
  }

  return {
    value,
    fetchedAt: parsed.fetchedAt,
    isFresh: age < ttlMs,
  };
}

export function writeCacheEntry(storage, key, data, now = Date.now()) {
  if (!storage || typeof storage.setItem !== "function") {
    return false;
  }
  try {
    storage.setItem(
      key,
      JSON.stringify({
        fetchedAt: now,
        data,
      }),
    );
    return true;
  } catch {
    return false;
  }
}

function getHeaderValue(headers, targetName) {
  if (!headers) {
    return null;
  }
  if (typeof headers.get === "function") {
    return headers.get(targetName);
  }
  const lowerTarget = targetName.toLowerCase();
  for (const [key, value] of Object.entries(headers)) {
    if (key.toLowerCase() === lowerTarget) {
      return typeof value === "string" ? value : String(value);
    }
  }
  return null;
}

function clampBackoffMs(ms) {
  if (!Number.isFinite(ms) || ms <= 0) {
    return DEFAULT_RATE_LIMIT_BACKOFF_MS;
  }
  return Math.min(Math.max(1000, Math.ceil(ms)), MAX_RATE_LIMIT_BACKOFF_MS);
}

export function parseRateLimitBackoffMs(
  headers,
  now = Date.now(),
  defaultBackoffMs = DEFAULT_RATE_LIMIT_BACKOFF_MS,
) {
  const retryAfter = getHeaderValue(headers, "retry-after");
  if (retryAfter !== null && retryAfter.trim() !== "") {
    const trimmed = retryAfter.trim();
    if (/^\d+$/.test(trimmed)) {
      const seconds = Number(trimmed);
      if (Number.isFinite(seconds) && seconds > 0) {
        return clampBackoffMs(seconds * 1000);
      }
    } else {
      const retryDateMs = Date.parse(trimmed);
      if (Number.isFinite(retryDateMs) && retryDateMs > now) {
        return clampBackoffMs(retryDateMs - now);
      }
    }
  }

  const rateLimitReset = getHeaderValue(headers, "x-ratelimit-reset");
  if (rateLimitReset !== null && /^\d+$/.test(rateLimitReset.trim())) {
    const resetEpochMs = Number(rateLimitReset.trim()) * 1000;
    if (Number.isFinite(resetEpochMs) && resetEpochMs > now) {
      return clampBackoffMs(resetEpochMs - now);
    }
  }

  return clampBackoffMs(defaultBackoffMs);
}

export function isRateLimited(storage, now = Date.now(), key = RATE_LIMIT_STORAGE_KEY) {
  if (!storage || typeof storage.getItem !== "function") {
    return false;
  }
  let raw;
  try {
    raw = storage.getItem(key);
  } catch {
    return false;
  }
  if (!raw) {
    return false;
  }
  const until = Number(raw);
  return Number.isFinite(until) && now < until && until - now <= MAX_RATE_LIMIT_BACKOFF_MS;
}

export function recordRateLimit(
  storage,
  backoffMs = DEFAULT_RATE_LIMIT_BACKOFF_MS,
  now = Date.now(),
  key = RATE_LIMIT_STORAGE_KEY,
) {
  if (!storage || typeof storage.setItem !== "function") {
    return false;
  }
  try {
    storage.setItem(key, String(now + clampBackoffMs(backoffMs)));
    return true;
  } catch {
    return false;
  }
}

export async function fetchJsonWithTimeout(
  url,
  {
    fetchImpl = globalThis.fetch,
    timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
    headers = { Accept: "application/vnd.github+json" },
    setTimeoutImpl = globalThis.setTimeout,
    clearTimeoutImpl = globalThis.clearTimeout,
    AbortControllerImpl = globalThis.AbortController,
  } = {},
) {
  if (typeof fetchImpl !== "function") {
    return { ok: false, status: 0, rateLimited: false, error: new Error("fetch unavailable") };
  }

  const controller = typeof AbortControllerImpl === "function" ? new AbortControllerImpl() : null;
  const timeoutId =
    controller && typeof setTimeoutImpl === "function"
      ? setTimeoutImpl(() => controller.abort(), timeoutMs)
      : null;

  try {
    const fetchOptions = { headers };
    if (controller) {
      fetchOptions.signal = controller.signal;
    }

    const response = await fetchImpl(url, fetchOptions);
    const status = typeof response.status === "number" ? response.status : 0;
    if (status === 403 || status === 429) {
      return { ok: false, status, rateLimited: true, headers: response.headers || null };
    }
    if (!response.ok) {
      return { ok: false, status, rateLimited: false, headers: response.headers || null };
    }

    const data = await response.json();
    return { ok: true, status, rateLimited: false, data, headers: response.headers || null };
  } catch (error) {
    return { ok: false, status: 0, rateLimited: false, error };
  } finally {
    if (timeoutId !== null && typeof clearTimeoutImpl === "function") {
      clearTimeoutImpl(timeoutId);
    }
  }
}

export async function fetchGitHubResource({
  url,
  cacheKey,
  storage,
  validateCached,
  parseResponse,
  ttlMs = DEFAULT_CACHE_TTL_MS,
  maxStaleMs = DEFAULT_STALE_TTL_MS,
  timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
  now = () => Date.now(),
  fetchImpl = globalThis.fetch,
  setTimeoutImpl = globalThis.setTimeout,
  clearTimeoutImpl = globalThis.clearTimeout,
  AbortControllerImpl = globalThis.AbortController,
  rateLimitKey = RATE_LIMIT_STORAGE_KEY,
}) {
  const currentNow = now();
  const cached = readCacheEntry(storage, cacheKey, validateCached, {
    now: currentNow,
    ttlMs,
    maxStaleMs,
  });

  if (cached && cached.isFresh) {
    return cached.value;
  }

  if (isRateLimited(storage, currentNow, rateLimitKey)) {
    return cached ? cached.value : null;
  }

  const result = await fetchJsonWithTimeout(url, {
    fetchImpl,
    timeoutMs,
    setTimeoutImpl,
    clearTimeoutImpl,
    AbortControllerImpl,
  });

  const completedNow = now();
  if (result.rateLimited) {
    const backoffMs = parseRateLimitBackoffMs(result.headers, completedNow);
    recordRateLimit(storage, backoffMs, completedNow, rateLimitKey);
    return cached ? cached.value : null;
  }

  if (!result.ok) {
    return cached ? cached.value : null;
  }

  const sanitized = parseResponse(result.data);
  if (sanitized === null || sanitized === undefined) {
    return cached ? cached.value : null;
  }

  writeCacheEntry(storage, cacheKey, sanitized, completedNow);
  return sanitized;
}
