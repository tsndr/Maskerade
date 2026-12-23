import { clampComparisonPosition, resolveTheme } from "./lib/preview-model.js";
import {
  RELEASES_API_URL,
  RELEASE_FETCH_TIMEOUT_MS,
  formatReleasePresentation,
  readCachedRelease,
  resolveLatestRelease,
  writeCachedRelease,
} from "./lib/release-resolver.js";
import {
  REPO_API_URL,
  formatHomebrewStarProgress,
  readCachedRepoStats,
  resolveRepoStats,
  writeCachedRepoStats,
} from "./lib/repo-stats.js";

const THEME_STORAGE_KEY = "maskerade-theme";
const SAFE_ASSET_FILENAME_RE = /^[A-Za-z0-9._-]+$/;
const VALID_HERO_BACKDROPS = new Set(["twilight", "daylight", "solar"]);

const state = {
  splitPercent: 52,
};

export function initThemeSwitcher() {
  const toggleButton = document.querySelector("[data-theme-toggle]");
  const mediaQuery =
    typeof window !== "undefined" && typeof window.matchMedia === "function"
      ? window.matchMedia("(prefers-color-scheme: dark)")
      : { matches: true, addEventListener: null };

  function applyTheme(preference, persist) {
    const validPref =
      preference === "light" || preference === "dark" || preference === "auto"
        ? preference
        : "auto";
    const resolved = resolveTheme(validPref, Boolean(mediaQuery.matches));
    document.documentElement.dataset.themePref = validPref;
    document.documentElement.dataset.theme = resolved;

    if (toggleButton) {
      const nextLabel = resolved === "dark" ? "Switch to light mode" : "Switch to dark mode";
      toggleButton.setAttribute("aria-label", nextLabel);
      toggleButton.setAttribute("title", nextLabel);
    }

    if (persist) {
      try {
        if (validPref === "auto") {
          localStorage.removeItem(THEME_STORAGE_KEY);
        } else {
          localStorage.setItem(THEME_STORAGE_KEY, validPref);
        }
      } catch {
        // Ignore storage errors in restricted browsing contexts.
      }
    }
  }

  applyTheme(document.documentElement.dataset.themePref || "auto", false);

  if (toggleButton) {
    toggleButton.addEventListener("click", () => {
      const current = document.documentElement.dataset.theme === "light" ? "light" : "dark";
      const nextTheme = current === "dark" ? "light" : "dark";
      const systemTheme = mediaQuery.matches ? "dark" : "light";
      applyTheme(nextTheme === systemTheme ? "auto" : nextTheme, true);
    });
  }

  if (typeof mediaQuery.addEventListener === "function") {
    mediaQuery.addEventListener("change", () => {
      if ((document.documentElement.dataset.themePref || "auto") === "auto") {
        applyTheme("auto", false);
      }
    });
  }
}

export function initBeforeAfterSlider() {
  const hero = document.getElementById("top");
  const frame = document.getElementById("compare-frame");
  const slider = document.getElementById("compare-slider");
  const leftBadge = document.getElementById("compare-badge-left");
  const rightBadge = document.getElementById("compare-badge-right");
  const backdropButtons = Array.from(document.querySelectorAll("[data-hero-backdrop]"));
  if (!frame || !slider) {
    return;
  }

  function setPosition(percent) {
    const clamped = clampComparisonPosition(percent);
    state.splitPercent = clamped;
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

  function updateFromClientX(clientX) {
    const rect = frame.getBoundingClientRect();
    if (rect.width <= 0) {
      return;
    }
    const percent = ((clientX - rect.left) / rect.width) * 100;
    setPosition(percent);
  }

  let activePointerId = null;

  function setDragging(isDragging) {
    document.documentElement.classList.toggle("is-compare-dragging", isDragging);
  }

  function endDrag() {
    if (activePointerId === null) {
      return;
    }
    activePointerId = null;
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
    // Apply drag cursor class before pointer capture so the capturing element inherits ew-resize.
    setDragging(true);
    if (typeof frame.setPointerCapture === "function") {
      try {
        frame.setPointerCapture(event.pointerId);
      } catch {
        // Ignore synthetic or non-capturable pointer events.
      }
    }
    updateFromClientX(event.clientX);
  });

  frame.addEventListener("pointermove", (event) => {
    if (activePointerId !== event.pointerId) {
      return;
    }
    updateFromClientX(event.clientX);
  });

  function stopDrag(event) {
    if (activePointerId === event.pointerId) {
      endDrag();
    }
  }

  frame.addEventListener("pointerup", stopDrag);
  frame.addEventListener("pointercancel", stopDrag);
  frame.addEventListener("lostpointercapture", stopDrag);
  window.addEventListener("blur", endDrag);

  slider.addEventListener("keydown", (event) => {
    const step = event.shiftKey ? 10 : 3;
    if (event.key === "ArrowLeft") {
      event.preventDefault();
      setPosition(state.splitPercent - step);
    } else if (event.key === "ArrowRight") {
      event.preventDefault();
      setPosition(state.splitPercent + step);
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

  setPosition(state.splitPercent);
}

function initCopyButtons() {
  const buttons = Array.from(document.querySelectorAll("[data-copy-text]"));
  for (const button of buttons) {
    const originalLabel = button.textContent || "Copy";
    let resetTimer = null;

    button.addEventListener("click", async () => {
      const text = button.dataset.copyText;
      if (!text) {
        return;
      }
      if (resetTimer !== null) {
        window.clearTimeout(resetTimer);
      }
      const canCopy =
        typeof navigator !== "undefined" &&
        navigator.clipboard &&
        typeof navigator.clipboard.writeText === "function";
      if (!canCopy) {
        button.textContent = "Unavailable";
      } else {
        try {
          await navigator.clipboard.writeText(text);
          button.textContent = "Copied";
          button.classList.add("is-copied");
        } catch {
          button.textContent = "Failed";
          button.classList.remove("is-copied");
        }
      }
      resetTimer = window.setTimeout(() => {
        button.textContent = originalLabel;
        button.classList.remove("is-copied");
        resetTimer = null;
      }, 1600);
    });
  }
}

function getSessionStorage() {
  try {
    return window.sessionStorage;
  } catch {
    return null;
  }
}

async function initLatestRelease() {
  const downloadLinks = Array.from(document.querySelectorAll("[data-download-link]"));
  const versionBadges = Array.from(document.querySelectorAll("[data-release-version]"));
  const installDownloadText = document.getElementById("install-download-text");
  const releaseMeta = document.getElementById("release-meta");
  const releaseNotesLink = document.querySelector("[data-release-notes-link]");
  const checksumCode = document.querySelector("[data-checksum-code]");
  const checksumCopyBtn = document.querySelector("[data-checksum-copy]");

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

    if (release.assetName && SAFE_ASSET_FILENAME_RE.test(release.assetName)) {
      const checksumCmd = `shasum -a 256 -c ${release.assetName}.sha256`;
      if (checksumCode) {
        checksumCode.textContent = checksumCmd;
      }
      if (checksumCopyBtn) {
        checksumCopyBtn.dataset.copyText = checksumCmd;
      }
    }
  }

  const storage = getSessionStorage();
  const cached = readCachedRelease(storage);
  if (cached) {
    applyRelease(cached);
    return;
  }

  const controller = typeof AbortController === "function" ? new AbortController() : null;
  const timeoutId = controller
    ? window.setTimeout(() => controller.abort(), RELEASE_FETCH_TIMEOUT_MS)
    : null;

  try {
    const fetchOptions = {
      headers: { Accept: "application/vnd.github+json" },
    };
    if (controller) {
      fetchOptions.signal = controller.signal;
    }

    const response = await fetch(RELEASES_API_URL, fetchOptions);
    if (!response.ok) {
      return;
    }
    const payload = await response.json();
    const release = resolveLatestRelease(payload);
    if (release.version) {
      writeCachedRelease(storage, payload);
    }
    applyRelease(release);
  } catch {
    // Keep static GitHub Releases fallback URL on network, timeout, or rate-limit errors.
  } finally {
    if (timeoutId !== null) {
      window.clearTimeout(timeoutId);
    }
  }
}

async function initRepoStars() {
  const starCountBadges = Array.from(document.querySelectorAll("[data-star-count]"));
  const homebrewBadge = document.querySelector("[data-homebrew-badge]");
  const homebrewProgressWrap = document.querySelector("[data-homebrew-progress]");
  const homebrewProgressBar = document.querySelector("[data-homebrew-progressbar]");
  const homebrewFill = document.querySelector("[data-homebrew-fill]");
  const homebrewProgressText = document.querySelector("[data-homebrew-progress-text]");

  function applyStats(stats) {
    const progress = formatHomebrewStarProgress(stats.stars);
    if (!progress) {
      return;
    }

    if (progress.stars > 0) {
      const formattedCount = progress.stars.toLocaleString("en-US");
      for (const badge of starCountBadges) {
        badge.textContent = formattedCount;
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
      homebrewFill.style.setProperty("--progress", `${progress.percent}%`);
    }

    if (homebrewProgressText) {
      homebrewProgressText.textContent = progress.progressText;
    }

    if (homebrewProgressWrap) {
      homebrewProgressWrap.hidden = false;
    }
  }

  const storage = getSessionStorage();
  const cached = readCachedRepoStats(storage);
  if (cached) {
    applyStats(cached);
    return;
  }

  const controller = typeof AbortController === "function" ? new AbortController() : null;
  const timeoutId = controller
    ? window.setTimeout(() => controller.abort(), RELEASE_FETCH_TIMEOUT_MS)
    : null;

  try {
    const fetchOptions = {
      headers: { Accept: "application/vnd.github+json" },
    };
    if (controller) {
      fetchOptions.signal = controller.signal;
    }

    const response = await fetch(REPO_API_URL, fetchOptions);
    if (!response.ok) {
      return;
    }
    const payload = await response.json();
    const stats = resolveRepoStats(payload);
    if (stats) {
      writeCachedRepoStats(storage, payload);
      applyStats(stats);
    }
  } catch {
    // Keep static Homebrew goal copy on network, timeout, or rate-limit errors.
  } finally {
    if (timeoutId !== null) {
      window.clearTimeout(timeoutId);
    }
  }
}

if (typeof document !== "undefined" && typeof window !== "undefined") {
  initThemeSwitcher();
  initBeforeAfterSlider();
  initCopyButtons();
  initLatestRelease();
  initRepoStars();
}
