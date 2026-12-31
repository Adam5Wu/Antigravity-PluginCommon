import fs from 'node:fs';
import path from 'node:path';

const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const VALID_CLI_THEMES = new Set(['dark', 'light', 'both']);

export function parseScreenshotArgs(argv = process.argv.slice(2)) {
  if (!Array.isArray(argv)) {
    throw new TypeError('parseScreenshotArgs requires an array of CLI arguments.');
  }

  let checkOnly = false;
  let outDir = '';
  let theme = 'both';
  let scale = 2;

  const readValue = (flag, inlineVal, index) => {
    if (inlineVal !== undefined) {
      if (!inlineVal) {
        throw new Error(`Missing value for ${flag}.`);
      }
      return { value: inlineVal, nextIndex: index };
    }
    if (index + 1 >= argv.length || !argv[index + 1] || argv[index + 1].startsWith('--')) {
      throw new Error(`Missing value for ${flag}.`);
    }
    return { value: argv[index + 1], nextIndex: index + 1 };
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = String(argv[i]);
    if (arg === '--check') {
      checkOnly = true;
      continue;
    }

    let flag = arg;
    let inlineVal;
    const eqIdx = arg.indexOf('=');
    if (eqIdx > 0 && arg.startsWith('--')) {
      flag = arg.slice(0, eqIdx);
      inlineVal = arg.slice(eqIdx + 1);
    }

    if (flag === '--out-dir') {
      const res = readValue(flag, inlineVal, i);
      outDir = res.value;
      i = res.nextIndex;
    } else if (flag === '--theme') {
      const res = readValue(flag, inlineVal, i);
      const normalized = res.value.toLowerCase();
      if (!VALID_CLI_THEMES.has(normalized)) {
        throw new Error(`Invalid --theme "${res.value}". Expected dark, light, or both.`);
      }
      theme = normalized;
      i = res.nextIndex;
    } else if (flag === '--scale') {
      const res = readValue(flag, inlineVal, i);
      const parsed = Number(res.value);
      if (!Number.isFinite(parsed) || parsed <= 0) {
        throw new Error(`Invalid --scale "${res.value}". Expected a finite positive number.`);
      }
      scale = parsed;
      i = res.nextIndex;
    } else if (arg.startsWith('-')) {
      throw new Error(`Unknown flag: ${arg}`);
    } else {
      throw new Error(`Unexpected positional argument: ${arg}`);
    }
  }

  return { checkOnly, outDir, theme, scale };
}

export function assertValidPngBuffer(buffer, label = 'png') {
  if (!Buffer.isBuffer(buffer)) {
    throw new TypeError(`${label} is not a Buffer.`);
  }
  if (buffer.length < 24) {
    throw new Error(`${label} is too short (${buffer.length} bytes) to be a valid PNG.`);
  }
  if (!buffer.subarray(0, 8).equals(PNG_SIGNATURE)) {
    throw new Error(`${label} does not start with a valid PNG signature.`);
  }
  if (buffer.toString('ascii', 12, 16) !== 'IHDR') {
    throw new Error(`${label} is missing an IHDR chunk.`);
  }
  const width = buffer.readUInt32BE(16);
  const height = buffer.readUInt32BE(20);
  if (width <= 0 || height <= 0) {
    throw new Error(`${label} has invalid PNG dimensions (${width}x${height}).`);
  }
  return { width, height };
}

export async function capturePanelThemes({
  browser,
  url,
  token = '',
  outDark = null,
  outLight = null,
  width = 440,
  minHeight = 720,
  deviceScaleFactor = 2,
  fullPage = true,
  scrollContainerSelector = null,
  checkOnly = false,
  artifactName = 'screenshot-panel',
  themes = null,
  beforeGoto = null,
  setupPage = null,
  beforeThemeCapture = null,
  assertDom = null,
  assertCleanOptions = {},
} = {}) {
  if (!browser || typeof browser.withPage !== 'function') {
    throw new TypeError('capturePanelThemes requires a browser with withPage().');
  }
  if (!url || typeof url !== 'string') {
    throw new TypeError('capturePanelThemes requires a valid url string.');
  }

  let targetUrl = url;
  if (token) {
    const parsed = new URL(url);
    if (!parsed.searchParams.has('token')) {
      parsed.searchParams.set('token', String(token));
    }
    targetUrl = parsed.href;
  }

  let themeList;
  if (Array.isArray(themes)) {
    if (themes.length === 0) {
      throw new Error('capturePanelThemes themes array must not be empty.');
    }
    for (const entry of themes) {
      if (entry !== 'dark' && entry !== 'light') {
        throw new TypeError(
          `Invalid theme entry ${JSON.stringify(entry)}. Expected 'dark' or 'light'.`,
        );
      }
    }
    themeList = [...themes];
  } else if (themes != null) {
    throw new TypeError('capturePanelThemes themes option must be an array or null.');
  } else {
    themeList = [];
    if (outDark) themeList.push('dark');
    if (outLight) themeList.push('light');
    if (themeList.length === 0) {
      themeList.push('dark', 'light');
    }
  }

  return browser.withPage(artifactName, async (page) => {
    await page.setViewport(width, minHeight, { deviceScaleFactor });
    if (typeof beforeGoto === 'function') {
      await beforeGoto(page);
    }
    await page.goto(targetUrl);
    if (typeof setupPage === 'function') {
      await setupPage(page);
    }

    let darkBuffer = null;
    let lightBuffer = null;

    for (const t of themeList) {
      await page.setTheme(t);
      if (typeof beforeThemeCapture === 'function') {
        await beforeThemeCapture(page, t);
      }
      await page.assertClean(assertCleanOptions);
      if (typeof assertDom === 'function') {
        await assertDom(page, t);
      }
      const buf = await page.capturePng({ fullPage, scrollContainerSelector });
      assertValidPngBuffer(buf, `${artifactName}:${t}`);
      if (t === 'dark') {
        darkBuffer = buf;
      } else {
        lightBuffer = buf;
      }
      const outTarget = t === 'dark' ? outDark : outLight;
      if (!checkOnly && outTarget) {
        fs.mkdirSync(path.dirname(outTarget), { recursive: true });
        fs.writeFileSync(outTarget, buf);
      }
    }

    return { darkBuffer, lightBuffer };
  });
}

export async function composeSideBySidePng({
  browser,
  leftPngBuffer,
  rightPngBuffer,
  gapPx = 24,
  padPx = 20,
  backgroundColor = '#18181b',
  outPath = null,
  checkOnly = false,
  artifactName = 'compose-side-by-side',
} = {}) {
  if (!browser || typeof browser.withPage !== 'function') {
    throw new TypeError('composeSideBySidePng requires a browser with withPage().');
  }
  const leftDims = assertValidPngBuffer(leftPngBuffer, 'leftPngBuffer');
  const rightDims = assertValidPngBuffer(rightPngBuffer, 'rightPngBuffer');
  if (!Number.isFinite(gapPx) || gapPx < 0) {
    throw new RangeError(`composeSideBySidePng gapPx must be a finite number >= 0, got ${gapPx}.`);
  }
  if (!Number.isFinite(padPx) || padPx < 0) {
    throw new RangeError(`composeSideBySidePng padPx must be a finite number >= 0, got ${padPx}.`);
  }

  const expectedWidth = leftDims.width + rightDims.width + gapPx + 2 * padPx;
  const expectedHeight = Math.max(leftDims.height, rightDims.height) + 2 * padPx;

  return browser.withPage(artifactName, async (page) => {
    const outB64 = await page.evaluate(
      async (leftB64, rightB64, gap, pad, bg) => {
        const loadImg = (b64, side) =>
          new Promise((resolve, reject) => {
            const img = new Image();
            img.onload = () => resolve(img);
            img.onerror = () => reject(new Error(`Failed to decode ${side} PNG image in browser.`));
            img.src = `data:image/png;base64,${b64}`;
          });
        const [left, right] = await Promise.all([
          loadImg(leftB64, 'left'),
          loadImg(rightB64, 'right'),
        ]);
        const width = left.naturalWidth + right.naturalWidth + gap + 2 * pad;
        const height = Math.max(left.naturalHeight, right.naturalHeight) + 2 * pad;
        const canvas = document.createElement('canvas');
        canvas.width = width;
        canvas.height = height;
        const ctx = canvas.getContext('2d');
        if (!ctx) {
          throw new Error('Failed to acquire 2D canvas context.');
        }
        ctx.fillStyle = bg;
        ctx.fillRect(0, 0, width, height);
        ctx.drawImage(left, pad, pad);
        ctx.drawImage(right, pad + left.naturalWidth + gap, pad);
        const dataUrl = canvas.toDataURL('image/png');
        const prefix = 'data:image/png;base64,';
        if (!dataUrl.startsWith(prefix)) {
          throw new Error('Canvas did not export a PNG data URL.');
        }
        return dataUrl.slice(prefix.length);
      },
      leftPngBuffer.toString('base64'),
      rightPngBuffer.toString('base64'),
      gapPx,
      padPx,
      backgroundColor,
    );

    const outBuf = Buffer.from(outB64, 'base64');
    const outDims = assertValidPngBuffer(outBuf, artifactName);
    if (outDims.width !== expectedWidth || outDims.height !== expectedHeight) {
      throw new Error(
        `Composed PNG dimensions (${outDims.width}x${outDims.height}) did not match expected (${expectedWidth}x${expectedHeight}).`,
      );
    }
    if (!checkOnly && outPath) {
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      fs.writeFileSync(outPath, outBuf);
    }
    return outBuf;
  });
}
