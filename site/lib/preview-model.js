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
