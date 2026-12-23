import { REPO_NAME, REPO_OWNER } from "./release-resolver.js";

export const REPO_API_URL = `https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}`;
export const REPO_STATS_CACHE_KEY = "maskerade-repo-stats-v1";
export const REPO_STATS_CACHE_TTL_MS = 10 * 60 * 1000;
export const HOMEBREW_COMMUNITY_STARS = 75;
export const HOMEBREW_SELF_SUBMIT_STARS = 225;

export function resolveRepoStats(payload) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return null;
  }

  const stars = payload.stargazers_count;
  if (typeof stars !== "number" || !Number.isSafeInteger(stars) || stars < 0) {
    return null;
  }

  return { stars };
}

export function readCachedRepoStats(storage, now = Date.now(), ttlMs = REPO_STATS_CACHE_TTL_MS) {
  if (!storage || typeof storage.getItem !== "function") {
    return null;
  }

  let raw;
  try {
    raw = storage.getItem(REPO_STATS_CACHE_KEY);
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

  return resolveRepoStats(parsed.payload);
}

export function writeCachedRepoStats(storage, payload, now = Date.now()) {
  if (!storage || typeof storage.setItem !== "function") {
    return false;
  }

  try {
    storage.setItem(
      REPO_STATS_CACHE_KEY,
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

export function formatHomebrewStarProgress(stars) {
  if (typeof stars !== "number" || !Number.isSafeInteger(stars) || stars < 0) {
    return null;
  }

  if (stars < HOMEBREW_COMMUNITY_STARS) {
    const remaining = HOMEBREW_COMMUNITY_STARS - stars;
    const noun = remaining === 1 ? "star" : "stars";
    return {
      stars,
      target: HOMEBREW_COMMUNITY_STARS,
      percent: Math.round((stars / HOMEBREW_COMMUNITY_STARS) * 1000) / 10,
      badgeText: `${stars} / ${HOMEBREW_COMMUNITY_STARS} stars`,
      progressText: `${remaining} more ${noun} to reach Homebrew's ${HOMEBREW_COMMUNITY_STARS}-star threshold`,
      reachedCommunityGoal: false,
    };
  }

  if (stars < HOMEBREW_SELF_SUBMIT_STARS) {
    const remaining = HOMEBREW_SELF_SUBMIT_STARS - stars;
    return {
      stars,
      target: HOMEBREW_SELF_SUBMIT_STARS,
      percent: Math.round((stars / HOMEBREW_SELF_SUBMIT_STARS) * 1000) / 10,
      badgeText: `${stars} / ${HOMEBREW_SELF_SUBMIT_STARS} stars`,
      progressText: `75-star community threshold reached (${remaining} to ${HOMEBREW_SELF_SUBMIT_STARS} for self-submission)`,
      reachedCommunityGoal: true,
    };
  }

  return {
    stars,
    target: HOMEBREW_SELF_SUBMIT_STARS,
    percent: 100,
    badgeText: `${stars.toLocaleString("en-US")} stars`,
    progressText: "Homebrew star threshold reached. Thanks for the support!",
    reachedCommunityGoal: true,
  };
}
