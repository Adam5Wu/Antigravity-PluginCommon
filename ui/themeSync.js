/**
 * Shared host theme synchronization helper for Antigravity side pane UIs.
 */

const probeByDoc = new WeakMap();

function parseColorRgb(raw) {
  const s = String(raw || '').trim();
  const hex = s.match(/^#([0-9a-f]{3}|[0-9a-f]{6})$/i);
  if (hex) {
    const d = hex[1].length === 3 ? hex[1].replace(/./g, (c) => c + c) : hex[1];
    return [
      parseInt(d.slice(0, 2), 16) / 255,
      parseInt(d.slice(2, 4), 16) / 255,
      parseInt(d.slice(4, 6), 16) / 255,
    ];
  }
  const nums = (s.match(/[\d.]+/g) || []).map(Number);
  if (nums.length < 3) return null;
  const scale = s.startsWith('color(') ? 1 : 255;
  return nums.slice(0, 3).map((v) => v / scale);
}

export function syncThemeScheme(env = globalThis) {
  const doc = env?.document;
  const root = doc?.documentElement;
  const getCS = env?.getComputedStyle;
  if (!root || typeof getCS !== 'function') return null;

  const rootStyle = getCS(root);
  let rgb = parseColorRgb(rootStyle?.getPropertyValue?.('--background'));
  if (!rgb) {
    let probe = probeByDoc.get(doc);
    const isDetached =
      !probe ||
      probe.isConnected === false ||
      (probe._parent !== undefined && probe._parent !== root);
    if (isDetached) {
      probe = doc.createElement('span');
      if (probe.style) {
        probe.style.cssText =
          'position:absolute;visibility:hidden;pointer-events:none;color:var(--background, #f7f7f8)';
      }
      root.appendChild(probe);
      probeByDoc.set(doc, probe);
    }
    rgb = parseColorRgb(getCS(probe)?.color);
  }
  if (!rgb) return null;

  const [r, g, b] = rgb;
  const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  const theme = lum < 0.5 ? 'dark' : 'light';
  if (root.dataset && root.dataset.theme !== theme) {
    root.dataset.theme = theme;
  }
  return theme;
}

export function observeThemeScheme(env = globalThis) {
  syncThemeScheme(env);
  const Observer = env?.MutationObserver;
  const doc = env?.document;
  if (typeof Observer === 'function' && doc?.documentElement) {
    const obs = new Observer(() => syncThemeScheme(env));
    obs.observe(doc.documentElement, {
      attributes: true,
      attributeFilter: ['style'],
    });
    return obs;
  }
  return null;
}

export const initThemeSync = observeThemeScheme;
