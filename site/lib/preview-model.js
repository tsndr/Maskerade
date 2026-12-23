export const CORNER_RADIUS_PT = 16.3;

export const DISPLAY_PRESETS = Object.freeze([
  Object.freeze({
    id: "builtin",
    name: "Built-in Retina Display",
    shortName: 'Built-in 16"',
    width: 3456,
    height: 2234,
    scale: 2,
    barPx: 74,
    hasNotch: true,
    kind: "laptop",
  }),
  Object.freeze({
    id: "studio",
    name: "Studio Display",
    shortName: "Studio Display",
    width: 5120,
    height: 2880,
    scale: 2,
    barPx: 50,
    hasNotch: false,
    kind: "desktop",
  }),
  Object.freeze({
    id: "external4k",
    name: "4K External Display",
    shortName: "4K External",
    width: 3840,
    height: 2160,
    scale: 2,
    barPx: 48,
    hasNotch: false,
    kind: "desktop",
  }),
]);

export const WALLPAPER_PRESETS = Object.freeze([
  Object.freeze({
    id: "twilight",
    name: "Twilight Waves",
    filename: "twilight-waves.jpg",
    type: "image",
    src: "assets/wallpaper-twilight.webp",
  }),
  Object.freeze({
    id: "aurora",
    name: "Alpine Aurora",
    filename: "alpine-aurora.heic",
    type: "gradient",
    css: "radial-gradient(120% 90% at 15% 15%, #38bdf8 0%, transparent 55%), radial-gradient(95% 85% at 85% 20%, #34d399 0%, transparent 52%), radial-gradient(110% 90% at 60% 90%, #6366f1 0%, transparent 60%), linear-gradient(145deg, #0b132b 0%, #1c2541 55%, #0f172a 100%)",
  }),
  Object.freeze({
    id: "dusk",
    name: "Pacific Dusk",
    filename: "pacific-dusk.jpg",
    type: "gradient",
    css: "radial-gradient(100% 80% at 20% 85%, #fb923c 0%, transparent 55%), radial-gradient(90% 75% at 82% 22%, #f43f5e 0%, transparent 52%), radial-gradient(120% 95% at 50% 45%, #7c3aed 0%, transparent 65%), linear-gradient(160deg, #1a1033 0%, #2d1b4e 50%, #170d24 100%)",
  }),
]);

const DISPLAY_BY_ID = new Map(DISPLAY_PRESETS.map((preset) => [preset.id, preset]));

export function computeDisplayGeometry(display) {
  if (!display || typeof display !== "object") {
    throw new TypeError("Display specification must be an object");
  }

  const { width, height, scale, barPx } = display;
  if (!Number.isFinite(width) || width <= 0) {
    throw new RangeError("Display width must be a positive finite number");
  }
  if (!Number.isFinite(height) || height <= 0) {
    throw new RangeError("Display height must be a positive finite number");
  }
  if (!Number.isFinite(scale) || scale <= 0) {
    throw new RangeError("Display scale must be a positive finite number");
  }
  if (!Number.isFinite(barPx) || barPx < 0 || barPx >= height) {
    throw new RangeError("Display barPx must be finite, non-negative, and less than height");
  }

  const safeHeightPx = height - barPx;
  const barPercent = (barPx / height) * 100;
  const menuBarPt = barPx / scale;
  const cornerRadiusPx = Math.round(CORNER_RADIUS_PT * scale * 10) / 10;
  const cornerPercentX = (cornerRadiusPx / width) * 100;
  const cornerPercentY = (cornerRadiusPx / safeHeightPx) * 100;
  const aspectRatio = width / height;
  const specLine = `${width}×${height} · ${barPx} px bar`;

  return {
    barPercent,
    menuBarPt,
    cornerRadiusPx,
    cornerPercentX,
    cornerPercentY,
    safeHeightPx,
    aspectRatio,
    specLine,
  };
}

export function getPreviewDisplays(mode) {
  const builtin = DISPLAY_BY_ID.get("builtin");
  if (mode === "dual") {
    return [builtin, DISPLAY_BY_ID.get("studio")];
  }
  const matched = typeof mode === "string" ? DISPLAY_BY_ID.get(mode) : undefined;
  return [matched ?? builtin];
}

export function clampComparisonPosition(value) {
  if (value === null || value === undefined || typeof value === "boolean") {
    return 50;
  }
  if (typeof value === "string" && value.trim() === "") {
    return 50;
  }
  const numeric = Number(value);
  if (!Number.isFinite(numeric)) {
    return 50;
  }
  if (numeric < 0) {
    return 0;
  }
  if (numeric > 100) {
    return 100;
  }
  return numeric;
}

export function resolveTheme(preference, systemPrefersDark) {
  if (preference === "light") {
    return "light";
  }
  if (preference === "dark") {
    return "dark";
  }
  return systemPrefersDark ? "dark" : "light";
}

const IMAGE_EXTENSION_RE = /\.(?:png|jpe?g|webp|gif|avif|bmp|tiff?|heic|heif)$/i;

export function isSupportedImageFile(file) {
  if (!file || typeof file !== "object") {
    return false;
  }
  const mime = typeof file.type === "string" ? file.type.trim().toLowerCase() : "";
  if (mime.startsWith("image/")) {
    return true;
  }
  if (mime !== "" && mime !== "application/octet-stream") {
    return false;
  }
  return typeof file.name === "string" && IMAGE_EXTENSION_RE.test(file.name.trim());
}
