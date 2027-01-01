import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

import { buildClassicUiBundle } from '../js/classicUiBundle.mjs';

import {
  HOST_THEME_PALETTES,
  createEnvGuard,
  launchBrowser,
  resolveChromiumExecutable,
  runWithFailureArtifacts,
  shouldFailOnMissingBrowser,
  waitUntil,
} from '../test/headlessBrowser.mjs';
import {
  assertValidPngBuffer,
  capturePanelThemes,
  composeSideBySidePng,
  parseScreenshotArgs,
} from '../test/screenshotHarness.mjs';
import { Response as MockResponse, SidecarApp as MockSidecarApp } from '../test/mockSidecarSdk.mjs';
import { registerOrderedTests, runOrderedSubtests } from '../test/orderGuard.mjs';

async function runSidecarParityCheck(label, SidecarAppCtor, ResponseCtor) {
  const saved = {
    ANTIGRAVITY_LS_ADDRESS: process.env.ANTIGRAVITY_LS_ADDRESS,
    ANTIGRAVITY_CSRF_TOKEN: process.env.ANTIGRAVITY_CSRF_TOKEN,
    ANTIGRAVITY_SIDECAR_WEB_PORT: process.env.ANTIGRAVITY_SIDECAR_WEB_PORT,
    ANTIGRAVITY_SIDECAR_UI_TOKEN: process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN,
  };
  process.env.ANTIGRAVITY_LS_ADDRESS = '127.0.0.1:1';
  process.env.ANTIGRAVITY_CSRF_TOKEN = 'csrf-test';
  process.env.ANTIGRAVITY_SIDECAR_WEB_PORT = '0';
  process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN = 'parity-secret';

  const app = new SidecarAppCtor();
  app.page('/', () => '<!doctype html><html><body>ok</body></html>');
  app.page('/styles.css', () => new ResponseCtor('body{}', { contentType: 'text/css' }));
  app.api('/api/echo', (data) => ({ ok: true, echo: data }), 'POST');
  const server = await app.run();
  const port = server.address().port;

  try {
    const htmlRes = await fetch(`http://127.0.0.1:${port}/`);
    assert.equal(htmlRes.status, 200, `${label}: GET /`);
    assert.match(await htmlRes.text(), /ok/);

    const preloadRes = await fetch(`http://127.0.0.1:${port}/preload.js`);
    assert.equal(preloadRes.status, 200, `${label}: GET /preload.js`);
    assert.match(await preloadRes.text(), /window\.sidecar/);

    const cssRes = await fetch(`http://127.0.0.1:${port}/styles.css`);
    assert.equal(cssRes.status, 200, `${label}: GET /styles.css`);
    assert.match(cssRes.headers.get('content-type') || '', /text\/css/);

    const unauthRes = await fetch(`http://127.0.0.1:${port}/api/echo`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ x: 1 }),
    });
    assert.equal(unauthRes.status, 401, `${label}: POST without token must 401`);

    const wrongMethodRes = await fetch(`http://127.0.0.1:${port}/api/echo`, { method: 'GET' });
    assert.equal(wrongMethodRes.status, 405, `${label}: GET on POST-only API must 405`);

    const authRes = await fetch(`http://127.0.0.1:${port}/api/echo`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Sidecar-Token': 'parity-secret',
      },
      body: JSON.stringify({ x: 42 }),
    });
    assert.equal(authRes.status, 200, `${label}: POST with token must 200`);
    assert.deepEqual(await authRes.json(), { ok: true, echo: { x: 42 } });

    const notFoundRes = await fetch(`http://127.0.0.1:${port}/missing`);
    assert.equal(notFoundRes.status, 404, `${label}: unknown route must 404`);
  } finally {
    await app.close();
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  }
}

const browserCases = [
  {
    name: 'HOST_THEME_PALETTES exports frozen dark and light 11-variable palettes',
    fn: () => {
      const expectedKeys = [
        '--background',
        '--card',
        '--foreground',
        '--secondary-foreground',
        '--muted-foreground',
        '--placeholder',
        '--border',
        '--card-border',
        '--primary',
        '--primary-foreground',
        '--error',
      ];
      assert.equal(Object.isFrozen(HOST_THEME_PALETTES), true);
      for (const theme of ['dark', 'light']) {
        const palette = HOST_THEME_PALETTES[theme];
        assert.equal(Object.isFrozen(palette), true, `${theme} palette must be frozen`);
        assert.deepEqual(Object.keys(palette).sort(), [...expectedKeys].sort());
        for (const key of expectedKeys) {
          assert.equal(typeof palette[key], 'string', `${theme}[${key}] must be a string`);
          assert.ok(palette[key].trim().length > 0, `${theme}[${key}] must be non-empty`);
        }
      }
    },
  },
  {
    name: 'parseScreenshotArgs parses defaults, flags, inline values, and rejects invalid args',
    fn: () => {
      assert.deepEqual(parseScreenshotArgs([]), {
        checkOnly: false,
        outDir: '',
        theme: 'both',
        scale: 2,
      });
      assert.deepEqual(
        parseScreenshotArgs(['--check', '--out-dir', 'dist/shots', '--theme', 'DARK', '--scale', '1.5']),
        { checkOnly: true, outDir: 'dist/shots', theme: 'dark', scale: 1.5 }
      );
      assert.deepEqual(
        parseScreenshotArgs(['--out-dir=assets', '--theme=Light', '--scale=3']),
        { checkOnly: false, outDir: 'assets', theme: 'light', scale: 3 }
      );

      for (const badArgs of [
        ['--unknown'],
        ['positional'],
        ['--out-dir'],
        ['--out-dir='],
        ['--theme', 'sepia'],
        ['--theme='],
        ['--scale', '0'],
        ['--scale', '-2'],
        ['--scale', 'abc'],
        ['--scale', '--check'],
      ]) {
        assert.throws(() => parseScreenshotArgs(badArgs), Error, `Expected rejection for ${JSON.stringify(badArgs)}`);
      }
      assert.throws(() => parseScreenshotArgs('not-an-array'), TypeError);
    },
  },
  {
    name: 'mockSidecarSdk matches host sidecar_sdk HTTP and token contract',
    fn: async () => {
      await runSidecarParityCheck('mock', MockSidecarApp, MockResponse);

      const hostLoader = process.env.AGY_HOST_SIDECAR_SDK_LOADER;
      if (hostLoader) {
        const hostIndexPath = path.join(path.dirname(fileURLToPath(hostLoader)), 'index.mjs');
        if (fs.existsSync(hostIndexPath)) {
          const hostSdk = await import(pathToFileURL(hostIndexPath).href);
          await runSidecarParityCheck('host', hostSdk.SidecarApp, hostSdk.Response);
        }
      }
    },
  },
  {
    name: 'headlessBrowser drives real Chromium interactions, hit-tests, diagnostics, and artifacts',
    fn: async (t) => {
  const exe = resolveChromiumExecutable();
  if (!exe) {
    if (shouldFailOnMissingBrowser()) {
      assert.fail('No Chromium executable available in CI.');
    }
    t.skip('No local Chromium executable available.');
    return;
  }

  const envGuard = createEnvGuard([
    'ANTIGRAVITY_LS_ADDRESS',
    'ANTIGRAVITY_CSRF_TOKEN',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
  ]);
  process.env.ANTIGRAVITY_LS_ADDRESS = '127.0.0.1:1';
  process.env.ANTIGRAVITY_CSRF_TOKEN = 'csrf-ui';
  process.env.ANTIGRAVITY_SIDECAR_WEB_PORT = '0';
  process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN = 'browser-tok';

  const app = new MockSidecarApp();
  const uiDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'ui');
  const tokensCss = fs.readFileSync(path.join(uiDir, 'themeTokens.css'), 'utf8');
  const componentsCss = fs.readFileSync(path.join(uiDir, 'components.css'), 'utf8');
  app.page('/cue', () => new MockResponse(`<!doctype html>
<html data-theme="dark">
<head>
  <meta charset="utf-8">
  <style>
${tokensCss}
.neutral-btn {
  padding: 5px 10px;
  border-radius: 6px;
  border: 1px solid var(--agy-border);
  background: var(--agy-field);
  color: var(--agy-fg);
}
.solid-btn:not(.armed) {
  padding: 5px 10px;
  border-radius: 4px;
  border: 1px solid var(--agy-danger-solid);
  background: var(--agy-danger-solid);
  color: var(--agy-danger-solid-fg);
  --agy-arm-hover-border: var(--agy-error);
  --agy-cue-color: color-mix(in srgb, currentColor 68%, transparent);
  --agy-cue-hover-color: color-mix(in srgb, currentColor 88%, transparent);
}
${componentsCss}
  </style>
</head>
<body style="padding:16px;display:flex;gap:8px">
  <button id="btn-warn" class="neutral-btn agy-confirm-btn" data-arm-tone="warning">Reboot</button>
  <button id="btn-danger" class="neutral-btn agy-confirm-btn">Stop</button>
  <button id="btn-disabled" class="neutral-btn agy-confirm-btn" data-arm-tone="warning" disabled>Busy</button>
  <button id="btn-solid" class="solid-btn agy-confirm-btn">Remove</button>
</body>
</html>`, { contentType: 'text/html; charset=utf-8' }));
  app.page('/', () => new MockResponse(`<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta http-equiv="Content-Security-Policy" content="default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'">
  <script src="/preload.js"></script>
</head>
<body>
  <button id="btn-ok" type="button">Run</button>
  <button id="btn-dis" type="button" disabled>Disabled</button>
  <button id="btn-arm" type="button">Arm</button>
  <button id="btn-409" type="button">Trigger 409</button>
  <div id="toggle-box">Shown</div>
  <div id="occluded-wrap" style="position:relative;width:120px;height:40px;margin-top:8px;">
    <button id="btn-occluded" type="button" style="width:100%;height:100%;">Blocked</button>
    <div id="overlay" style="position:absolute;inset:0;background:rgba(0,0,0,0.5);"></div>
  </div>
  <input id="inp" type="text" value="" />
  <select id="sel"><option value="a">A</option><option value="b">B</option></select>
  <select id="sel-overlay" style="opacity:0;width:20px;height:20px;"><option value="x">X</option><option value="y">Y</option></select>
  <input id="chk" type="checkbox" />
  <div id="out" style="overflow-wrap:anywhere;"></div>
  <script src="/app.js"></script>
</body>
</html>`, { contentType: 'text/html; charset=utf-8' }));
  app.page('/app.js', () => new MockResponse(`
const out = document.getElementById('out');
const state = { clicks: 0, shift: false, wheel: 0, wheelShift: false, pasted: '', armedConfirmed: false, status409: 0, overlayVal: 'x' };
const render = () => { out.textContent = JSON.stringify(state); };
document.getElementById('btn-ok').addEventListener('click', async (ev) => {
  state.clicks += 1;
  state.shift = ev.shiftKey;
  const res = await window.sidecar.fetch('/api/ping', { method: 'POST', body: JSON.stringify({ n: state.clicks }) });
  const data = await res.json();
  state.server = data.n;
  render();
});
const armBtn = document.getElementById('btn-arm');
let armedAt = 0;
armBtn.addEventListener('click', () => {
  if (!armBtn.classList.contains('armed')) {
    armBtn.classList.add('armed');
    armedAt = Date.now();
    return;
  }
  if (Date.now() - armedAt < 250) return;
  armBtn.classList.remove('armed');
  state.armedConfirmed = true;
  document.getElementById('toggle-box').classList.add('hidden');
  render();
});
document.getElementById('btn-409').addEventListener('click', async () => {
  const res = await window.sidecar.fetch('/api/conflict', { method: 'POST', body: '{}' });
  state.status409 = res.status;
  render();
});
document.getElementById('sel-overlay').addEventListener('change', (ev) => {
  state.overlayVal = ev.target.value;
  render();
});
document.getElementById('inp').addEventListener('wheel', (ev) => {
  ev.preventDefault();
  state.wheel += ev.deltaY < 0 ? 1 : -1;
  if (ev.shiftKey) state.wheelShift = true;
  render();
}, { passive: false });
document.getElementById('inp').addEventListener('paste', (ev) => {
  state.pasted = ev.clipboardData.getData('text/plain');
  render();
});
window.addEventListener('message', (ev) => {
  if (ev.data?.type === 'theme-change') {
    const bg = getComputedStyle(document.documentElement).getPropertyValue('--background').trim();
    document.documentElement.dataset.themeBg = bg;
    document.documentElement.dataset.theme = bg === ${JSON.stringify(HOST_THEME_PALETTES.dark['--background'])} ? 'dark' : 'light';
  }
});
render();
`, { contentType: 'application/javascript; charset=utf-8' }));
  app.api('/api/ping', (data) => ({ ok: true, n: data.n }), 'POST');
  app.api('/api/conflict', () => new MockResponse(JSON.stringify({ ok: false, code: 'CONFLICT' }), {
    contentType: 'application/json',
    status: 409,
  }), 'POST');

  const server = await app.run();
  const port = server.address().port;
  const baseUrl = `http://127.0.0.1:${port}/?token=browser-tok`;
  let browser;

  const withFreshPage = async (fn) => {
    const page = await browser.newPage();
    try {
      await page.goto(baseUrl);
      await fn(page);
    } finally {
      await page.close();
    }
  };

  try {
    browser = await launchBrowser({ executablePath: exe, viewport: { width: 420, height: 800 } });

    await runOrderedSubtests(
      t,
      [
        {
          name: 'interactions, hit-tests, inputs, theme, and two-click arm',
          fn: async () => {
            await withFreshPage(async (page) => {
              await page.assertNoHorizontalOverflow();

              // Shift+Click hits real button and authenticates POST with X-Sidecar-Token
              await page.click('#btn-ok', { shift: true });
              await page.waitFor(() => {
                const txt = document.getElementById('out')?.textContent || '';
                return txt.includes('"server":1');
              }, { message: 'server ping response rendered' });
              const afterClick = JSON.parse(await page.getText('#out'));
              assert.equal(afterClick.clicks, 1);
              assert.equal(afterClick.shift, true);
              assert.equal(afterClick.server, 1);

              // Hit-test rejects occluded button click
              await assert.rejects(() => page.click('#btn-occluded'), /occluded/i);

              // Fill, wheel, paste, selectOption, checkbox, and theme-change host message
              await page.fill('#inp', 'hello');
              assert.equal(await page.getValue('#inp'), 'hello');
              await page.wheel('#inp', -120, { shift: true });
              await page.paste('#inp', '192.168.1.5-20');
              await page.selectOption('#sel', 'b');
              assert.equal(await page.getValue('#sel'), 'b');
              await page.setChecked('#chk', true);
              assert.equal(await page.evaluate(() => document.getElementById('chk').checked), true);
              await page.assertThemeAndApiContract({ token: 'browser-tok' });
              assert.equal(
                await page.evaluate(() => document.documentElement.dataset.themeBg),
                HOST_THEME_PALETTES.light['--background']
              );

              // New shared BrowserPage ergonomics: isDisabled, setSelectValue (opacity:0), clickTwoClickArm, waitForHidden, waitForText, waitUntil
              assert.equal(await page.isDisabled('#btn-dis'), true);
              assert.equal(await page.isDisabled('#btn-ok'), false);
              assert.equal(await page.isDisabled('#nonexistent'), null);
              await page.setSelectValue('#sel-overlay', 'y');
              await page.clickTwoClickArm('#btn-arm');
              await page.waitForHidden('#toggle-box');
              await page.waitForText('#out', /"armedConfirmed":true/);
              let pollHits = 0;
              await waitUntil(() => {
                pollHits += 1;
                return pollHits >= 2;
              }, { pollMs: 10, message: 'waitUntil polls Node condition' });

              const finalState = JSON.parse(await page.getText('#out'));
              assert.equal(finalState.wheel, 1);
              assert.equal(finalState.wheelShift, true);
              assert.equal(finalState.pasted, '192.168.1.5-20');
              assert.equal(finalState.overlayVal, 'y');
              assert.equal(finalState.armedConfirmed, true);

              await page.assertClean();
            });
          },
        },
        {
          name: 'allowHttpStatus gates 409 assertion cleanly',
          fn: async () => {
            await withFreshPage(async (page) => {
              await page.click('#btn-409');
              await page.waitForText('#out', /"status409":409/);
              await assert.rejects(() => page.assertClean(), /409/);
              page.allowHttpStatus('/api/conflict', 409);
              await page.assertClean();
              page.clearAllowedHttpStatuses();
              await assert.rejects(() => page.assertClean(), /409/);
            });
          },
        },
        {
          name: 'runWithFailureArtifacts writes png, html, and diag json with unique stems',
          fn: async () => {
            const artifactDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pc-browser-art-'));
            try {
              await withFreshPage(async (page) => {
                await assert.rejects(
                  () => runWithFailureArtifacts(page, 'sample-failure', async () => {
                    throw new Error('intentional-test-boom');
                  }, { outDir: artifactDir }),
                  /intentional-test-boom/,
                );
                await assert.rejects(
                  () => runWithFailureArtifacts(page, 'sample-failure', async () => {
                    throw new Error('intentional-test-boom-2');
                  }, { outDir: artifactDir }),
                  /intentional-test-boom-2/,
                );
                const files = fs.readdirSync(artifactDir);
                const pngs = files.filter((f) => f.startsWith(`sample-failure-${process.pid}-`) && f.endsWith('.png'));
                const htmls = files.filter((f) => f.startsWith(`sample-failure-${process.pid}-`) && f.endsWith('.html'));
                const diags = files.filter((f) => f.startsWith(`sample-failure-${process.pid}-`) && f.endsWith('.diag.json'));
                assert.equal(pngs.length, 2, 'Two distinct png artifacts should be written');
                assert.equal(htmls.length, 2, 'Two distinct html artifacts should be written');
                assert.equal(diags.length, 2, 'Two distinct diag json artifacts should be written');
              });
            } finally {
              fs.rmSync(artifactDir, { recursive: true, force: true });
            }
          },
        },
        {
          name: 'browser.withPage opens/closes page and captures failure artifacts on throw',
          fn: async () => {
            let capturedPage = null;
            const res = await browser.withPage('withpage-ok', async (page) => {
              capturedPage = page;
              await page.goto(baseUrl);
              await page.waitForText('#out', /"clicks":0/);
              await page.assertClean();
              return 42;
            });
            assert.equal(res, 42);
            await assert.rejects(() => capturedPage.evaluate(() => 1));

            const artifactDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pc-browser-wp-'));
            const artGuard = createEnvGuard(['AGY_BROWSER_ARTIFACT_DIR']);
            process.env.AGY_BROWSER_ARTIFACT_DIR = artifactDir;
            let failedPage = null;
            try {
              await assert.rejects(
                () => browser.withPage('withpage-fail', async (page) => {
                  failedPage = page;
                  await page.goto(baseUrl);
                  throw new Error('withpage-boom');
                }),
                /withpage-boom/,
              );
              await assert.rejects(() => failedPage.evaluate(() => 1));
              const files = fs.readdirSync(artifactDir);
              assert.ok(files.some((f) => f.startsWith(`withpage-fail-${process.pid}-`) && f.endsWith('.png')));
              assert.ok(files.some((f) => f.startsWith(`withpage-fail-${process.pid}-`) && f.endsWith('.html')));
              assert.ok(files.some((f) => f.startsWith(`withpage-fail-${process.pid}-`) && f.endsWith('.diag.json')));
            } finally {
              artGuard.restore();
              fs.rmSync(artifactDir, { recursive: true, force: true });
            }
          },
        },
        {
          name: 'getCspViolations captures inline script CSP violation',
          fn: async () => {
            await withFreshPage(async (page) => {
              await page.evaluate(() => {
                const s = document.createElement('script');
                s.textContent = 'window.__badInline = 1;';
                document.head.appendChild(s);
              });
              const csp = await page.getCspViolations();
              assert.ok(csp.length >= 1, 'Expected CSP violation for inline script');
            });
          },
        },
        {
          name: 'classicUiBundle multi-file ESM graph executes cleanly under classic script guard',
          fn: async () => {
            const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pc-browser-bundle-'));
            const uiDir = path.join(tmpDir, 'ui');
            fs.mkdirSync(uiDir, { recursive: true });
            fs.writeFileSync(
              path.join(uiDir, 'helper.js'),
              'export const GREETING = "Classic bundle ready";\nexport function formatCount(n) { return `${GREETING}:${n}`; }\n',
              'utf8'
            );
            const entryPath = path.join(tmpDir, 'app.js');
            fs.writeFileSync(
              entryPath,
              [
                "import { formatCount } from './ui/helper.js';",
                'const el = document.getElementById("bundle-out");',
                'el.textContent = formatCount(7);',
                '',
              ].join('\n'),
              'utf8'
            );
            const bundle = buildClassicUiBundle({ entryPath, allowedRoots: [tmpDir] });

            const subApp = new MockSidecarApp();
            subApp.page('/', () => new MockResponse(`<!doctype html>
<html><head><meta charset="utf-8"><script src="/preload.js"></script></head>
<body><div id="bundle-out">pending</div><script src="/app.js?v=${bundle.hash}"></script></body></html>`, {
              contentType: 'text/html; charset=utf-8',
            }));
            subApp.page('/app.js', () => new MockResponse(bundle.code, {
              contentType: 'application/javascript; charset=utf-8',
            }));
            const subServer = await subApp.run();
            const subPort = subServer.address().port;
            const page = await browser.newPage();
            try {
              await page.goto(`http://127.0.0.1:${subPort}/?token=browser-tok`);
              await page.waitForText('#bundle-out', 'Classic bundle ready:7');
              await page.assertClean();
            } finally {
              await page.close();
              await subApp.close();
              fs.rmSync(tmpDir, { recursive: true, force: true });
            }
          },
        },
        {
          name: 'assertClean rejects <script type="module"> by default and allows with allowModuleScripts',
          fn: async () => {
            const subApp = new MockSidecarApp();
            subApp.page('/', () => new MockResponse(`<!doctype html>
<html><head><meta charset="utf-8"><script src="/preload.js"></script></head>
<body><div id="mod-out">pending</div><script type="module" src="/app.js"></script></body></html>`, {
              contentType: 'text/html; charset=utf-8',
            }));
            subApp.page('/app.js', () => new MockResponse('document.getElementById("mod-out").textContent = "module-ok";', {
              contentType: 'application/javascript; charset=utf-8',
            }));
            const subServer = await subApp.run();
            const subPort = subServer.address().port;
            const page = await browser.newPage();
            try {
              await page.goto(`http://127.0.0.1:${subPort}/?token=browser-tok`);
              await page.waitForText('#mod-out', 'module-ok');
              await assert.rejects(() => page.assertClean(), /<script type="module">|plugin:\/\//i);
              await page.assertClean({ allowModuleScripts: true });
            } finally {
              await page.close();
              await subApp.close();
            }
          },
        },
        {
          name: 'assertClean rejects dynamic import() CORS script fetch by default and allows with allowModuleScripts',
          fn: async () => {
            const subApp = new MockSidecarApp();
            subApp.page('/', () => new MockResponse(`<!doctype html>
<html><head><meta charset="utf-8"><script src="/preload.js"></script></head>
<body><div id="dyn-out">pending</div><script src="/app.js"></script></body></html>`, {
              contentType: 'text/html; charset=utf-8',
            }));
            subApp.page('/app.js', () => new MockResponse(
              "import('/dep.js').then((m) => { document.getElementById('dyn-out').textContent = m.MSG; });",
              { contentType: 'application/javascript; charset=utf-8' }
            ));
            subApp.page('/dep.js', () => new MockResponse('export const MSG = "dynamic-ok";', {
              contentType: 'application/javascript; charset=utf-8',
            }));
            const subServer = await subApp.run();
            const subPort = subServer.address().port;
            const page = await browser.newPage();
            try {
              await page.goto(`http://127.0.0.1:${subPort}/?token=browser-tok`);
              await page.waitForText('#dyn-out', 'dynamic-ok');
              await assert.rejects(() => page.assertClean(), /CORS-mode|dynamic import\(\)|plugin:\/\//i);
              await page.assertClean({ allowModuleScripts: true });
            } finally {
              await page.close();
              await subApp.close();
            }
          },
        },
        {
          name: 'setViewport, setTheme, capturePng (fullPage & scrollContainerSelector), capturePanelThemes, and composeSideBySidePng',
          fn: async () => {
            const shotApp = new MockSidecarApp();
            shotApp.page('/doc-scroll', () => new MockResponse(`<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <script src="/preload.js"></script>
  <style>
    html, body { margin: 0; padding: 0; background: var(--background, #fff); color: var(--foreground, #000); }
    .tall-doc { height: 1400px; padding: 12px; box-sizing: border-box; }
  </style>
</head>
<body>
  <div id="doc-banner" class="tall-doc">Doc Scroll</div>
  <script src="/theme-listen.js"></script>
</body>
</html>`, { contentType: 'text/html; charset=utf-8' }));
            shotApp.page('/container-scroll', () => new MockResponse(`<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <script src="/preload.js"></script>
  <style>
    html, body { margin: 0; padding: 0; height: 100vh; overflow: hidden; background: var(--background, #fff); color: var(--foreground, #000); }
    .shell { display: flex; flex-direction: column; height: 100vh; }
    .hdr { flex: 0 0 40px; }
    .scroll-body { flex: 1 1 auto; overflow-y: auto; }
    .inner-tall { height: 950px; }
  </style>
</head>
<body>
  <div class="shell">
    <div class="hdr">Header</div>
    <div id="scroll-pane" class="scroll-body">
      <div id="inner-content" class="inner-tall">Container Scroll</div>
    </div>
  </div>
  <script src="/theme-listen.js"></script>
</body>
</html>`, { contentType: 'text/html; charset=utf-8' }));
            shotApp.page('/theme-listen.js', () => new MockResponse(`
window.addEventListener('message', (ev) => {
  if (ev.data?.type === 'theme-change') {
    const isDark = window.matchMedia('(prefers-color-scheme: dark)').matches;
    document.documentElement.dataset.theme = isDark ? 'dark' : 'light';
  }
});
`, { contentType: 'application/javascript; charset=utf-8' }));

            const shotServer = await shotApp.run();
            const shotPort = shotServer.address().port;
            const docUrl = `http://127.0.0.1:${shotPort}/doc-scroll?token=browser-tok`;
            const containerUrl = `http://127.0.0.1:${shotPort}/container-scroll?token=browser-tok`;

            const tmpOut = fs.mkdtempSync(path.join(os.tmpdir(), 'pc-shot-test-'));
            try {
              // 1. setViewport positional @1x default vs @2x + invalid args, setTheme 11 vars, and fullPage document scroll
              await browser.withPage('viewport-theme-doc', async (page) => {
                await assert.rejects(() => page.setViewport(0, 400), RangeError);
                await assert.rejects(() => page.setViewport(300, 400, { deviceScaleFactor: -1 }), RangeError);
                await assert.rejects(() => page.setTheme('sepia'), TypeError);

                await page.goto(docUrl);
                await page.setViewport(320, 480);
                assert.equal(await page.evaluate(() => window.devicePixelRatio), 1);
                const shot1x = await page.capturePng();
                assert.deepEqual(assertValidPngBuffer(shot1x, 'shot1x'), { width: 320, height: 480 });

                await page.setViewport(320, 480, { deviceScaleFactor: 2 });
                assert.equal(await page.evaluate(() => window.devicePixelRatio), 2);
                const shot2x = await page.capturePng();
                assert.deepEqual(assertValidPngBuffer(shot2x, 'shot2x'), { width: 640, height: 960 });

                for (const theme of ['dark', 'light']) {
                  await page.setTheme(theme);
                  const applied = await page.evaluate((keys) => {
                    const out = {};
                    for (const k of keys) {
                      out[k] = document.documentElement.style.getPropertyValue(k).trim();
                    }
                    return {
                      vars: out,
                      datasetTheme: document.documentElement.dataset.theme,
                      prefersDark: window.matchMedia('(prefers-color-scheme: dark)').matches,
                    };
                  }, Object.keys(HOST_THEME_PALETTES[theme]));
                  assert.equal(applied.datasetTheme, theme);
                  assert.equal(applied.prefersDark, theme === 'dark');
                  assert.deepEqual(applied.vars, HOST_THEME_PALETTES[theme]);
                }

                await page.evaluate(() => window.scrollTo(0, 300));
                const fullDocBuf = await page.capturePng({ fullPage: true });
                const fullDocDims = assertValidPngBuffer(fullDocBuf, 'fullDoc');
                assert.equal(fullDocDims.width, 640);
                assert.equal(fullDocDims.height, 2800);
                // Viewport height restored after fullPage capture
                assert.equal(await page.evaluate(() => window.innerHeight), 480);
                await page.assertClean();
              });

              // 2. scrollContainerSelector on 100vh; overflow: hidden fixture + viewport restore
              await browser.withPage('container-scroll', async (page) => {
                await page.goto(containerUrl);
                await page.setViewport(360, 500, { deviceScaleFactor: 2 });
                await page.evaluate(() => {
                  document.getElementById('scroll-pane').scrollTop = 250;
                });
                await assert.rejects(
                  () => page.capturePng({ fullPage: true, scrollContainerSelector: '#missing-pane' }),
                  /scrollContainerSelector not found/
                );
                const containerBuf = await page.capturePng({
                  fullPage: true,
                  scrollContainerSelector: '#scroll-pane',
                });
                const containerDims = assertValidPngBuffer(containerBuf, 'containerFull');
                assert.equal(containerDims.width, 720);
                // Header (40px) + inner-tall (950px) = 990px @2x = 1980px
                assert.equal(containerDims.height, 1980);
                assert.equal(await page.evaluate(() => document.getElementById('scroll-pane').scrollTop), 0);
                assert.equal(await page.evaluate(() => window.innerHeight), 500);
                await page.assertClean();
              });

              // 3. capturePanelThemes checkOnly: true zero-file-write guarantee + composeSideBySidePng exact dimensions
              const dryRunDir = path.join(tmpOut, 'never-created-dir');
              const dryDarkPath = path.join(dryRunDir, 'panel-dark.png');
              const dryLightPath = path.join(dryRunDir, 'panel-light.png');
              const seenHooks = [];
              const dryShots = await capturePanelThemes({
                browser,
                url: containerUrl,
                outDark: dryDarkPath,
                outLight: dryLightPath,
                width: 340,
                minHeight: 420,
                deviceScaleFactor: 2,
                fullPage: true,
                scrollContainerSelector: '#scroll-pane',
                checkOnly: true,
                setupPage: async () => { seenHooks.push('setup'); },
                beforeThemeCapture: async (_page, theme) => { seenHooks.push(`before:${theme}`); },
                assertDom: async (_page, theme) => { seenHooks.push(`dom:${theme}`); },
              });
              assert.deepEqual(seenHooks, ['setup', 'before:dark', 'dom:dark', 'before:light', 'dom:light']);
              assert.equal(fs.existsSync(dryRunDir), false, 'checkOnly: true must not create output directory');
              assert.equal(fs.existsSync(dryDarkPath), false, 'checkOnly: true must not write dark PNG');
              assert.equal(fs.existsSync(dryLightPath), false, 'checkOnly: true must not write light PNG');
              const leftDims = assertValidPngBuffer(dryShots.darkBuffer, 'dryDark');
              const rightDims = assertValidPngBuffer(dryShots.lightBuffer, 'dryLight');

              const dryComposePath = path.join(dryRunDir, 'panel-side-by-side.png');
              const composedDryBuf = await composeSideBySidePng({
                browser,
                leftPngBuffer: dryShots.darkBuffer,
                rightPngBuffer: dryShots.lightBuffer,
                gapPx: 24,
                padPx: 20,
                outPath: dryComposePath,
                checkOnly: true,
              });
              assert.equal(fs.existsSync(dryRunDir), false, 'composeSideBySidePng checkOnly: true must write zero files');
              const compDims = assertValidPngBuffer(composedDryBuf, 'composedDry');
              assert.deepEqual(compDims, {
                width: leftDims.width + rightDims.width + 24 + 2 * 20,
                height: Math.max(leftDims.height, rightDims.height) + 2 * 20,
              });

              // Verify non-checkOnly writes files cleanly
              const realOutDir = path.join(tmpOut, 'written');
              const realComposePath = path.join(realOutDir, 'composed.png');
              await composeSideBySidePng({
                browser,
                leftPngBuffer: dryShots.darkBuffer,
                rightPngBuffer: dryShots.lightBuffer,
                gapPx: 10,
                padPx: 8,
                outPath: realComposePath,
                checkOnly: false,
              });
              assert.equal(fs.existsSync(realComposePath), true);
              assert.deepEqual(
                assertValidPngBuffer(fs.readFileSync(realComposePath), 'writtenComposed'),
                {
                  width: leftDims.width + rightDims.width + 10 + 2 * 8,
                  height: Math.max(leftDims.height, rightDims.height) + 2 * 8,
                }
              );
            } finally {
              fs.rmSync(tmpOut, { recursive: true, force: true });
              await shotApp.close();
            }
          },
        },
        {
          name: 'components.css two-click cue aligns with resting border and syncs 60% hover border/cue transition',
          fn: async () => {
            await browser.withPage('confirm-cue-sync', async (page) => {
              await page.goto(`http://127.0.0.1:${port}/cue?token=browser-tok`);
              await page.evaluate((palette) => {
                for (const [k, v] of Object.entries(palette)) {
                  document.documentElement.style.setProperty(k, v);
                }
              }, HOST_THEME_PALETTES.dark);
              await new Promise((r) => setTimeout(r, 200));

              const readBtn = (sel) => page.evaluate((s) => {
                const el = document.querySelector(s);
                const cs = getComputedStyle(el);
                const af = getComputedStyle(el, '::after');
                return {
                  border: cs.borderTopColor,
                  btnTransition: cs.transitionDuration,
                  cueBg: af.backgroundColor,
                  cueMask: af.maskImage || af.webkitMaskImage || '',
                  cueTransition: af.transitionDuration,
                  cueWidth: af.width,
                  cueHeight: af.height,
                };
              }, sel);

              const warnRest = await readBtn('#btn-warn');
              const dangerRest = await readBtn('#btn-danger');
              const disabledRest = await readBtn('#btn-disabled');
              assert.equal(warnRest.cueWidth, '12px');
              assert.equal(warnRest.cueHeight, '12px');
              assert.match(warnRest.cueMask, /linear-gradient\(225deg/);
              assert.match(warnRest.cueTransition, /0\.12s/);
              assert.match(warnRest.btnTransition, /0\.12s/);
              assert.equal(warnRest.cueBg, dangerRest.cueBg, 'Resting neutral cue must be neutral across tones');
              assert.equal(disabledRest.cueBg, warnRest.cueBg, 'Disabled neutral cue must match resting neutral tone');

              await page.hover('#btn-warn');
              await new Promise((r) => setTimeout(r, 220));
              const warnHover = await readBtn('#btn-warn');
              assert.notEqual(warnHover.border, warnRest.border, 'Hovering warning button must tint border');
              assert.equal(warnHover.cueBg, warnHover.border, 'Hovered warning cue must match hovered border 1:1');

              await page.hover('#btn-danger');
              await new Promise((r) => setTimeout(r, 220));
              const dangerHover = await readBtn('#btn-danger');
              assert.notEqual(dangerHover.border, dangerRest.border, 'Hovering danger button must tint border');
              assert.notEqual(dangerHover.border, warnHover.border, 'Danger and warning hover tints must differ');
              assert.equal(dangerHover.cueBg, dangerHover.border, 'Hovered danger cue must match hovered border 1:1');

              await page.hover('#btn-disabled');
              await new Promise((r) => setTimeout(r, 220));
              const disabledHover = await readBtn('#btn-disabled');
              assert.equal(disabledHover.border, disabledRest.border, 'Disabled button border must not change on hover');
              assert.equal(disabledHover.cueBg, disabledRest.cueBg, 'Disabled button cue must not change on hover');

              const solidRest = await readBtn('#btn-solid');
              await page.hover('#btn-solid');
              await new Promise((r) => setTimeout(r, 220));
              const solidHover = await readBtn('#btn-solid');
              assert.notEqual(solidHover.cueBg, solidRest.cueBg, 'Solid button cue must brighten on hover');
              assert.notEqual(solidHover.cueBg, solidHover.border, 'Solid button cue must stay contrasting currentColor');
            });
          },
        },
      ],
      { salt: 'pc-browser-subtests' }
    );
  } finally {
    if (browser) await browser.close();
    await app.close();
    envGuard.restore();
  }
    },
  },
];

registerOrderedTests(test, browserCases, { salt: 'Test-PluginCommonBrowser' });
