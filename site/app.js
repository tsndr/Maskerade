import { getCacheStorage } from "./lib/github-client.js";
import { clampComparisonPosition, resolveTheme } from "./lib/preview-model.js";
import {
  RELEASE_FETCH_TIMEOUT_MS,
  fetchLatestRelease,
  formatReleasePresentation,
  isSafeDmgAssetName,
} from "./lib/release-resolver.js";
import { fetchRepoStats, formatHomebrewStarProgress } from "./lib/repo-stats.js";

const THEME_STORAGE_KEY = "maskerade-theme";
const VALID_HERO_BACKDROPS = new Set(["twilight", "daylight", "solar"]);

function getLocalStorageFallback(win) {
  try {
    if (win && "localStorage" in win) {
      return win.localStorage;
    }
  } catch {
    return null;
  }
  try {
    return typeof localStorage !== "undefined" ? localStorage : null;
  } catch {
    return null;
  }
}

export function initThemeSwitcher(deps = {}) {
  const doc = deps.document ?? document;
  const win = deps.window ?? window;
  const storage =
    deps.storage !== undefined ? deps.storage : getLocalStorageFallback(win);
  const toggleButton = doc.querySelector("[data-theme-toggle]");
  const mediaQuery =
    win && typeof win.matchMedia === "function"
      ? win.matchMedia("(prefers-color-scheme: dark)")
      : { matches: true, addEventListener: null };

  function applyTheme(preference, persist) {
    const validPref =
      preference === "light" || preference === "dark" || preference === "auto"
        ? preference
        : "auto";
    const resolved = resolveTheme(validPref, Boolean(mediaQuery.matches));
    doc.documentElement.dataset.themePref = validPref;
    doc.documentElement.dataset.theme = resolved;

    if (toggleButton) {
      const nextLabel = resolved === "dark" ? "Switch to light mode" : "Switch to dark mode";
      toggleButton.setAttribute("aria-label", nextLabel);
      toggleButton.setAttribute("title", nextLabel);
    }

    if (persist && storage) {
      try {
        if (validPref === "auto") {
          storage.removeItem(THEME_STORAGE_KEY);
        } else {
          storage.setItem(THEME_STORAGE_KEY, validPref);
        }
      } catch {
        // Ignore storage errors in restricted browsing contexts.
      }
    }
  }

  applyTheme(doc.documentElement.dataset.themePref || "auto", false);

  if (toggleButton) {
    toggleButton.addEventListener("click", () => {
      const current = doc.documentElement.dataset.theme === "light" ? "light" : "dark";
      const nextTheme = current === "dark" ? "light" : "dark";
      const systemTheme = mediaQuery.matches ? "dark" : "light";
      applyTheme(nextTheme === systemTheme ? "auto" : nextTheme, true);
    });
  }

  if (typeof mediaQuery.addEventListener === "function") {
    mediaQuery.addEventListener("change", () => {
      if ((doc.documentElement.dataset.themePref || "auto") === "auto") {
        applyTheme("auto", false);
      }
    });
  }
}

export function initBeforeAfterSlider(deps = {}) {
  const doc = deps.document ?? document;
  const win = deps.window ?? window;
  const requestFrame =
    deps.requestAnimationFrame !== undefined
      ? deps.requestAnimationFrame
      : typeof win?.requestAnimationFrame === "function"
        ? win.requestAnimationFrame.bind(win)
        : null;
  const cancelFrame =
    deps.cancelAnimationFrame !== undefined
      ? deps.cancelAnimationFrame
      : typeof win?.cancelAnimationFrame === "function"
        ? win.cancelAnimationFrame.bind(win)
        : null;

  const hero = doc.getElementById("top");
  const frame = doc.getElementById("compare-frame");
  const slider = doc.getElementById("compare-slider");
  const leftBadge = doc.getElementById("compare-badge-left");
  const rightBadge = doc.getElementById("compare-badge-right");
  const backdropButtons = Array.from(doc.querySelectorAll("[data-hero-backdrop]"));
  if (!frame || !slider) {
    return;
  }

  let splitPercent = 52;
  let activePointerId = null;
  let frameRect = null;
  let pendingClientX = null;
  let rafId = null;

  function setPosition(percent) {
    const clamped = clampComparisonPosition(percent);
    splitPercent = clamped;
    const rounded = Math.round(clamped);
    frame.style.setProperty("--split", `${clamped.toFixed(2)}%`);
    slider.setAttribute("aria-valuenow", String(rounded));
    slider.setAttribute(
      "aria-valuetext",
      `${rounded} percent unmasked, ${100 - rounded} percent masked`,
    );
    if (leftBadge) {
      leftBadge.classList.toggle("is-faded", clamped < 22);
    }
    if (rightBadge) {
      rightBadge.classList.toggle("is-faded", clamped > 78);
    }
  }

  function applyClientX(clientX) {
    const rect = frameRect || frame.getBoundingClientRect();
    if (!rect || rect.width <= 0) {
      return;
    }
    const percent = ((clientX - rect.left) / rect.width) * 100;
    setPosition(percent);
  }

  function scheduleClientX(clientX) {
    if (typeof requestFrame !== "function") {
      applyClientX(clientX);
      return;
    }
    pendingClientX = clientX;
    if (rafId !== null) {
      return;
    }
    rafId = requestFrame(() => {
      rafId = null;
      const nextClientX = pendingClientX;
      pendingClientX = null;
      if (nextClientX !== null) {
        applyClientX(nextClientX);
      }
    });
  }

  function setDragging(isDragging) {
    doc.documentElement.classList.toggle("is-compare-dragging", isDragging);
  }

  function endDrag() {
    if (activePointerId === null) {
      return;
    }
    if (rafId !== null && typeof cancelFrame === "function") {
      cancelFrame(rafId);
      rafId = null;
    }
    if (pendingClientX !== null) {
      const finalClientX = pendingClientX;
      pendingClientX = null;
      applyClientX(finalClientX);
    }
    activePointerId = null;
    frameRect = null;
    setDragging(false);
  }

  frame.addEventListener("pointerdown", (event) => {
    if (event.button !== 0 && event.pointerType === "mouse") {
      return;
    }
    if (event.pointerType === "mouse" && typeof event.preventDefault === "function") {
      event.preventDefault();
    }
    activePointerId = event.pointerId;
    frameRect = frame.getBoundingClientRect();
    // Apply drag cursor class before pointer capture so the capturing element inherits ew-resize.
    setDragging(true);
    if (typeof frame.setPointerCapture === "function") {
      try {
        frame.setPointerCapture(event.pointerId);
      } catch {
        // Ignore synthetic or non-capturable pointer events.
      }
    }
    applyClientX(event.clientX);
  });

  frame.addEventListener("pointermove", (event) => {
    if (activePointerId !== event.pointerId) {
      return;
    }
    scheduleClientX(event.clientX);
  });

  function stopDrag(event) {
    if (activePointerId === event.pointerId) {
      endDrag();
    }
  }

  frame.addEventListener("pointerup", stopDrag);
  frame.addEventListener("pointercancel", stopDrag);
  frame.addEventListener("lostpointercapture", stopDrag);
  if (win && typeof win.addEventListener === "function") {
    win.addEventListener("blur", endDrag);
    win.addEventListener("resize", () => {
      frameRect = activePointerId !== null ? frame.getBoundingClientRect() : null;
    });
  }

  slider.addEventListener("keydown", (event) => {
    const step = event.shiftKey ? 10 : 3;
    if (event.key === "ArrowLeft" || event.key === "ArrowDown") {
      event.preventDefault();
      setPosition(splitPercent - step);
    } else if (event.key === "ArrowRight" || event.key === "ArrowUp") {
      event.preventDefault();
      setPosition(splitPercent + step);
    } else if (event.key === "PageDown") {
      event.preventDefault();
      setPosition(splitPercent - 10);
    } else if (event.key === "PageUp") {
      event.preventDefault();
      setPosition(splitPercent + 10);
    } else if (event.key === "Home") {
      event.preventDefault();
      setPosition(0);
    } else if (event.key === "End") {
      event.preventDefault();
      setPosition(100);
    }
  });

  for (const button of backdropButtons) {
    button.addEventListener("click", () => {
      const choice = button.dataset.heroBackdrop;
      if (!VALID_HERO_BACKDROPS.has(choice)) {
        return;
      }
      frame.dataset.heroWallpaper = choice;
      if (hero) {
        hero.dataset.heroMood = choice;
      }
      for (const item of backdropButtons) {
        item.setAttribute("aria-pressed", String(item === button));
      }
    });
  }

  setPosition(splitPercent);
}

export function initCopyButtons(deps = {}) {
  const doc = deps.document ?? document;
  const nav = deps.navigator !== undefined ? deps.navigator : typeof navigator !== "undefined" ? navigator : null;
  const setTimer = deps.setTimeout ?? ((fn, ms) => window.setTimeout(fn, ms));
  const clearTimer = deps.clearTimeout ?? ((id) => window.clearTimeout(id));
  const liveRegion =
    deps.liveRegion !== undefined
      ? deps.liveRegion
      : typeof doc.querySelector === "function"
        ? doc.querySelector("[data-live-status]")
        : null;

  function announce(message) {
    if (!liveRegion) {
      return;
    }
    liveRegion.textContent = "";
    liveRegion.textContent = message;
  }

  const buttons = Array.from(doc.querySelectorAll("[data-copy-text]"));
  for (const button of buttons) {
    const originalLabel = button.textContent || "Copy";
    let resetTimer = null;

    button.addEventListener("click", async () => {
      const text = button.dataset.copyText;
      if (!text) {
        return;
      }
      if (resetTimer !== null) {
        clearTimer(resetTimer);
      }
      const canCopy =
        nav && nav.clipboard && typeof nav.clipboard.writeText === "function";
      if (!canCopy) {
        button.textContent = "Unavailable";
        button.classList.remove("is-copied");
        announce("Clipboard unavailable");
      } else {
        try {
          await nav.clipboard.writeText(text);
          button.textContent = "Copied";
          button.classList.add("is-copied");
          announce("Copied to clipboard");
        } catch {
          button.textContent = "Failed";
          button.classList.remove("is-copied");
          announce("Copy failed");
        }
      }
      resetTimer = setTimer(() => {
        button.textContent = originalLabel;
        button.classList.remove("is-copied");
        resetTimer = null;
      }, 1600);
    });
  }
}

export async function initLatestRelease(deps = {}) {
  const doc = deps.document ?? document;
  const win = deps.window ?? (typeof window !== "undefined" ? window : null);
  const storage = deps.storage !== undefined ? deps.storage : getCacheStorage(win);
  const fetchImpl = deps.fetch ?? globalThis.fetch;
  const now = deps.now ?? (() => Date.now());
  const setTimer = deps.setTimeout ?? globalThis.setTimeout;
  const clearTimer = deps.clearTimeout ?? globalThis.clearTimeout;
  const AbortControllerImpl = deps.AbortController ?? globalThis.AbortController;
  const timeoutMs = deps.timeoutMs ?? RELEASE_FETCH_TIMEOUT_MS;

  const downloadLinks = Array.from(doc.querySelectorAll("[data-download-link]"));
  const versionBadges = Array.from(doc.querySelectorAll("[data-release-version]"));
  const installDownloadText = doc.getElementById("install-download-text");
  const releaseMeta = doc.getElementById("release-meta");
  const releaseNotesLink = doc.querySelector("[data-release-notes-link]");
  const checksumCode = doc.querySelector("[data-checksum-code]");
  const checksumCopyBtn = doc.querySelector("[data-checksum-copy]");

  function applyRelease(release) {
    for (const link of downloadLinks) {
      link.href = release.downloadUrl;
    }

    if (release.version) {
      for (const badge of versionBadges) {
        badge.textContent = release.version;
        badge.hidden = false;
      }
    }

    const presentation = formatReleasePresentation(release);

    if (installDownloadText) {
      installDownloadText.textContent = presentation.installButtonLabel;
    }

    if (releaseNotesLink) {
      releaseNotesLink.href = presentation.notesUrl;
      releaseNotesLink.textContent = presentation.notesLabel;
    }

    if (releaseMeta) {
      releaseMeta.textContent = presentation.metaText;
    }

    if (isSafeDmgAssetName(release.assetName)) {
      const checksumCmd = `shasum -a 256 -c -- ${release.assetName}.sha256`;
      if (checksumCode) {
        checksumCode.textContent = checksumCmd;
      }
      if (checksumCopyBtn) {
        checksumCopyBtn.dataset.copyText = checksumCmd;
      }
    }
  }

  const release = await fetchLatestRelease({
    storage,
    now,
    fetchImpl,
    setTimeoutImpl: setTimer,
    clearTimeoutImpl: clearTimer,
    AbortControllerImpl,
    timeoutMs,
  });

  if (release && (release.version !== null || release.isDirectDownload)) {
    applyRelease(release);
    return release;
  }

  return null;
}

export async function initRepoStars(deps = {}) {
  const doc = deps.document ?? document;
  const win = deps.window ?? (typeof window !== "undefined" ? window : null);
  const storage = deps.storage !== undefined ? deps.storage : getCacheStorage(win);
  const fetchImpl = deps.fetch ?? globalThis.fetch;
  const now = deps.now ?? (() => Date.now());
  const setTimer = deps.setTimeout ?? globalThis.setTimeout;
  const clearTimer = deps.clearTimeout ?? globalThis.clearTimeout;
  const AbortControllerImpl = deps.AbortController ?? globalThis.AbortController;
  const timeoutMs = deps.timeoutMs ?? RELEASE_FETCH_TIMEOUT_MS;

  const starCountBadges = Array.from(doc.querySelectorAll("[data-star-count]"));
  const homebrewBadge = doc.querySelector("[data-homebrew-badge]");
  const homebrewProgressWrap = doc.querySelector("[data-homebrew-progress]");
  const homebrewProgressBar = doc.querySelector("[data-homebrew-progressbar]");
  const homebrewFill = doc.querySelector("[data-homebrew-fill]");
  const homebrewProgressText = doc.querySelector("[data-homebrew-progress-text]");

  function applyStats(stats) {
    const progress = formatHomebrewStarProgress(stats.stars);
    if (!progress) {
      return;
    }

    if (progress.stars > 0) {
      const formattedCount = progress.stars.toLocaleString("en-US");
      const unitLabel = progress.stars === 1 ? " star" : " stars";
      for (const badge of starCountBadges) {
        const valueEl =
          typeof badge.querySelector === "function"
            ? badge.querySelector("[data-star-count-value]")
            : null;
        const unitEl =
          typeof badge.querySelector === "function"
            ? badge.querySelector("[data-star-count-unit]")
            : null;
        if (valueEl) {
          valueEl.textContent = formattedCount;
          if (unitEl) {
            unitEl.textContent = unitLabel;
          }
        } else {
          badge.textContent = formattedCount;
        }
        badge.hidden = false;
      }
    }

    if (homebrewBadge) {
      homebrewBadge.textContent = progress.badgeText;
      homebrewBadge.classList.toggle("badge-green", progress.reachedCommunityGoal);
      homebrewBadge.classList.toggle("badge-amber", !progress.reachedCommunityGoal);
    }

    if (homebrewProgressBar) {
      homebrewProgressBar.setAttribute("aria-valuemax", String(progress.target));
      homebrewProgressBar.setAttribute(
        "aria-valuenow",
        String(Math.min(progress.stars, progress.target)),
      );
    }

    if (homebrewFill) {
      const scale = Math.max(0, Math.min(1, progress.percent / 100));
      homebrewFill.style.setProperty("--progress-scale", String(scale));
    }

    if (homebrewProgressText) {
      homebrewProgressText.textContent = progress.progressText;
    }

    if (homebrewProgressWrap) {
      homebrewProgressWrap.hidden = false;
    }
  }

  const stats = await fetchRepoStats({
    storage,
    now,
    fetchImpl,
    setTimeoutImpl: setTimer,
    clearTimeoutImpl: clearTimer,
    AbortControllerImpl,
    timeoutMs,
  });

  if (stats) {
    applyStats(stats);
    return stats;
  }

  return null;
}

if (typeof document !== "undefined" && typeof window !== "undefined") {
  initThemeSwitcher();
  initBeforeAfterSlider();
  initCopyButtons();
  initLatestRelease();
  initRepoStars();
}
