import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

import { buildClassicUiBundle } from '../js/classicUiBundle.mjs';

import {
  createEnvGuard,
  launchBrowser,
  resolveChromiumExecutable,
  runWithFailureArtifacts,
  shouldFailOnMissingBrowser,
  waitUntil,
} from '../test/headlessBrowser.mjs';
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
    document.documentElement.dataset.theme = bg === '#1b1b1b' ? 'dark' : 'light';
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
              assert.equal(await page.evaluate(() => document.documentElement.dataset.themeBg), '#fafafa');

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
