import {
  CORNER_RADIUS_PT,
  WALLPAPER_PRESETS,
  clampComparisonPosition,
  computeDisplayGeometry,
  getPreviewDisplays,
  isSupportedImageFile,
  resolveTheme,
} from "./lib/preview-model.js";
import {
  RELEASES_API_URL,
  RELEASE_FETCH_TIMEOUT_MS,
  formatReleasePresentation,
  readCachedRelease,
  resolveLatestRelease,
  writeCachedRelease,
} from "./lib/release-resolver.js";

const THEME_STORAGE_KEY = "maskerade-theme";
const SAFE_ASSET_FILENAME_RE = /^[A-Za-z0-9._-]+$/;
const VALID_HERO_BACKDROPS = new Set(["twilight", "daylight", "solar"]);
const colorSchemeQuery = window.matchMedia
  ? window.matchMedia("(prefers-color-scheme: dark)")
  : { matches: true, addEventListener: null };

const state = {
  displayMode: "dual",
  wallpaperId: "twilight",
  customWallpaper: null,
  studioMasked: true,
  splitPercent: 52,
};

function initThemeSwitcher() {
  const buttons = Array.from(document.querySelectorAll("[data-theme-option]"));

  function applyTheme(preference, persist) {
    const validPref =
      preference === "light" || preference === "dark" || preference === "auto"
        ? preference
        : "auto";
    const resolved = resolveTheme(validPref, Boolean(colorSchemeQuery.matches));
    document.documentElement.dataset.themePref = validPref;
    document.documentElement.dataset.theme = resolved;

    for (const button of buttons) {
      button.setAttribute("aria-pressed", String(button.dataset.themeOption === validPref));
    }

    if (persist) {
      try {
        localStorage.setItem(THEME_STORAGE_KEY, validPref);
      } catch {
        // Ignore storage errors in restricted browsing contexts.
      }
    }
  }

  applyTheme(document.documentElement.dataset.themePref || "auto", false);

  for (const button of buttons) {
    button.addEventListener("click", () => {
      applyTheme(button.dataset.themeOption, true);
    });
  }

  if (typeof colorSchemeQuery.addEventListener === "function") {
    colorSchemeQuery.addEventListener("change", () => {
      if ((document.documentElement.dataset.themePref || "auto") === "auto") {
        applyTheme("auto", false);
      }
    });
  }
}

function initBeforeAfterSlider() {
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

  frame.addEventListener("pointerdown", (event) => {
    if (event.button !== 0 && event.pointerType === "mouse") {
      return;
    }
    activePointerId = event.pointerId;
    if (typeof frame.setPointerCapture === "function") {
      frame.setPointerCapture(event.pointerId);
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
      activePointerId = null;
    }
  }

  frame.addEventListener("pointerup", stopDrag);
  frame.addEventListener("pointercancel", stopDrag);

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
      for (const item of backdropButtons) {
        item.setAttribute("aria-pressed", String(item === button));
      }
    });
  }

  setPosition(state.splitPercent);
}

function getActiveWallpaper() {
  if (state.wallpaperId === "custom" && state.customWallpaper) {
    return state.customWallpaper;
  }
  return WALLPAPER_PRESETS.find((item) => item.id === state.wallpaperId) || WALLPAPER_PRESETS[0];
}

function applyWallpaperSurface(container, wallpaper) {
  container.replaceChildren();
  container.style.backgroundImage = "";
  if (wallpaper.type === "image") {
    const img = document.createElement("img");
    img.src = wallpaper.src;
    img.alt = "";
    img.decoding = "async";
    container.appendChild(img);
  } else {
    container.style.backgroundImage = wallpaper.css;
  }
}

function createCheckIcon() {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", "0 0 16 16");
  svg.setAttribute("width", "11");
  svg.setAttribute("height", "11");
  svg.setAttribute("fill", "none");
  svg.setAttribute("stroke", "currentColor");
  svg.setAttribute("stroke-width", "2.4");
  svg.setAttribute("stroke-linecap", "round");
  svg.setAttribute("stroke-linejoin", "round");
  svg.setAttribute("aria-hidden", "true");
  const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
  path.setAttribute("d", "M3.5 8.5 6.5 11.5 12.5 5");
  svg.appendChild(path);
  return svg;
}

function createPauseIcon() {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", "0 0 16 16");
  svg.setAttribute("width", "10");
  svg.setAttribute("height", "10");
  svg.setAttribute("fill", "none");
  svg.setAttribute("stroke", "currentColor");
  svg.setAttribute("stroke-width", "2.2");
  svg.setAttribute("stroke-linecap", "round");
  svg.setAttribute("aria-hidden", "true");
  const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
  path.setAttribute("d", "M4.5 8h7");
  svg.appendChild(path);
  return svg;
}

function createMenuBarStrip(display) {
  const bar = document.createElement("div");
  bar.className = "preview-menubar";

  const left = document.createElement("div");
  left.className = "preview-bar-dots";
  const dot = document.createElement("span");
  dot.className = "preview-bar-dot";
  const pill1 = document.createElement("span");
  pill1.className = "preview-bar-pill preview-bar-pill-wide";
  const pill2 = document.createElement("span");
  pill2.className = "preview-bar-pill preview-bar-pill-sm";
  left.append(dot, pill1, pill2);

  const right = document.createElement("div");
  right.className = "preview-bar-dots";
  const pill3 = document.createElement("span");
  pill3.className = "preview-bar-pill preview-bar-pill-sm";
  const pill4 = document.createElement("span");
  pill4.className = "preview-bar-pill preview-bar-pill-wide";
  right.append(pill3, pill4);

  bar.append(left, right);

  if (display.hasNotch) {
    const notch = document.createElement("div");
    notch.className = "preview-notch";
    bar.appendChild(notch);
  }

  return bar;
}

function renderMultiDisplayStudio() {
  const stage = document.getElementById("preview-stage");
  const thumb = document.getElementById("popover-thumb");
  const filenameEl = document.getElementById("popover-filename");
  const sourcePillEl = document.getElementById("popover-source-pill");
  const listEl = document.getElementById("popover-display-list");
  const maskStatusEl = document.getElementById("popover-mask-status");
  if (!stage || !thumb || !filenameEl || !listEl) {
    return;
  }

  const displays = getPreviewDisplays(state.displayMode);
  const wallpaper = getActiveWallpaper();

  stage.replaceChildren();
  listEl.replaceChildren();

  applyWallpaperSurface(thumb, wallpaper);
  filenameEl.textContent = wallpaper.filename;
  if (sourcePillEl) {
    sourcePillEl.textContent = wallpaper.id === "custom" ? "Local only" : "Built-in preset";
  }
  if (maskStatusEl) {
    maskStatusEl.textContent = state.studioMasked
      ? `Black bar + ${CORNER_RADIUS_PT} pt corners`
      : "Unmasked desktop preview";
  }

  const isSingle = displays.length === 1;

  for (const display of displays) {
    const geo = computeDisplayGeometry(display);

    const monitor = document.createElement("div");
    monitor.className = "preview-monitor";
    if (isSingle) {
      monitor.classList.add("is-single");
    }
    if (display.kind === "laptop" && !isSingle) {
      monitor.classList.add("is-laptop");
    }

    const bezel = document.createElement("div");
    bezel.className = "preview-bezel";
    bezel.style.aspectRatio = `${display.width} / ${display.height}`;

    const screen = document.createElement("div");
    screen.className = state.studioMasked ? "preview-screen" : "preview-screen is-unmasked";

    const barHeightPct = geo.barPercent * 1.65;
    const minBarPx = display.hasNotch ? 15 : 12;
    screen.style.setProperty("--bar-h", `max(${barHeightPct.toFixed(2)}%, ${minBarPx}px)`);

    const bar = createMenuBarStrip(display);

    const canvas = document.createElement("div");
    canvas.className = "preview-canvas";
    canvas.style.borderRadius = `${Math.max(geo.cornerPercentX * 1.4, 2.2).toFixed(2)}% / ${Math.max(
      geo.cornerPercentY * 1.4,
      3.2,
    ).toFixed(2)}%`;
    applyWallpaperSurface(canvas, wallpaper);

    screen.append(bar, canvas);
    bezel.appendChild(screen);
    monitor.appendChild(bezel);

    const base = document.createElement("div");
    base.className = display.kind === "laptop" ? "preview-laptop-base" : "preview-stand";
    base.setAttribute("aria-hidden", "true");
    monitor.appendChild(base);

    const meta = document.createElement("div");
    meta.className = "preview-meta";

    const name = document.createElement("p");
    name.className = "preview-name";
    name.textContent = display.name;

    const spec = document.createElement("p");
    spec.className = "preview-spec";
    spec.textContent = state.studioMasked
      ? `${geo.specLine} · ${CORNER_RADIUS_PT} pt corners`
      : `${display.width}×${display.height} · Raw desktop`;

    meta.append(name, spec);
    monitor.appendChild(meta);
    stage.appendChild(monitor);

    const row = document.createElement("li");
    row.className = "popover-display-item";

    const info = document.createElement("div");
    const rowTitle = document.createElement("p");
    rowTitle.className = "popover-display-title";
    rowTitle.textContent = display.name;
    const rowSub = document.createElement("p");
    rowSub.className = "popover-display-sub";
    rowSub.textContent = geo.specLine;
    info.append(rowTitle, rowSub);

    const status = document.createElement("span");
    status.className = state.studioMasked ? "status-dot" : "status-dot is-paused";
    status.setAttribute("role", "img");
    status.setAttribute("aria-label", state.studioMasked ? "Synced" : "Unmasked");
    status.appendChild(state.studioMasked ? createCheckIcon() : createPauseIcon());

    row.append(info, status);
    listEl.appendChild(row);
  }
}

function bindTablist(tabs, onSelect) {
  function selectTab(target, focus) {
    for (const item of tabs) {
      const selected = item === target;
      item.setAttribute("aria-selected", String(selected));
      item.setAttribute("tabindex", selected ? "0" : "-1");
    }
    if (focus) {
      target.focus();
    }
    onSelect(target);
  }

  for (let index = 0; index < tabs.length; index += 1) {
    const tab = tabs[index];
    tab.addEventListener("click", () => selectTab(tab, false));
    tab.addEventListener("keydown", (event) => {
      let nextIndex = null;
      if (event.key === "ArrowRight") {
        nextIndex = (index + 1) % tabs.length;
      } else if (event.key === "ArrowLeft") {
        nextIndex = (index - 1 + tabs.length) % tabs.length;
      } else if (event.key === "Home") {
        nextIndex = 0;
      } else if (event.key === "End") {
        nextIndex = tabs.length - 1;
      }
      if (nextIndex !== null) {
        event.preventDefault();
        selectTab(tabs[nextIndex], true);
      }
    });
  }
}

function initMultiDisplayStudio() {
  const displayTabs = Array.from(document.querySelectorAll("[data-display-mode]"));
  const wallpaperTabs = Array.from(document.querySelectorAll("[data-wallpaper-id]"));
  const fileInput = document.getElementById("custom-wallpaper-input");
  const maskToggle = document.getElementById("studio-mask-toggle");

  bindTablist(displayTabs, (tab) => {
    state.displayMode = tab.dataset.displayMode || "dual";
    renderMultiDisplayStudio();
  });

  bindTablist(wallpaperTabs, (tab) => {
    state.wallpaperId = tab.dataset.wallpaperId || "twilight";
    renderMultiDisplayStudio();
  });

  if (maskToggle) {
    maskToggle.addEventListener("click", () => {
      state.studioMasked = !state.studioMasked;
      maskToggle.setAttribute("aria-checked", String(state.studioMasked));
      renderMultiDisplayStudio();
    });
  }

  if (fileInput) {
    fileInput.addEventListener("change", () => {
      const file = fileInput.files && fileInput.files[0];
      if (!isSupportedImageFile(file)) {
        fileInput.value = "";
        return;
      }
      if (state.customWallpaper && state.customWallpaper.src) {
        URL.revokeObjectURL(state.customWallpaper.src);
      }
      const objectUrl = URL.createObjectURL(file);
      state.customWallpaper = {
        id: "custom",
        name: file.name,
        filename: file.name,
        type: "image",
        src: objectUrl,
      };
      state.wallpaperId = "custom";
      for (let i = 0; i < wallpaperTabs.length; i += 1) {
        wallpaperTabs[i].setAttribute("aria-selected", "false");
        wallpaperTabs[i].setAttribute("tabindex", i === 0 ? "0" : "-1");
      }
      fileInput.value = "";
      renderMultiDisplayStudio();
    });
  }

  window.addEventListener("pagehide", () => {
    if (state.customWallpaper && state.customWallpaper.src) {
      URL.revokeObjectURL(state.customWallpaper.src);
    }
  });

  renderMultiDisplayStudio();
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

initThemeSwitcher();
initBeforeAfterSlider();
initMultiDisplayStudio();
initCopyButtons();
initLatestRelease();
