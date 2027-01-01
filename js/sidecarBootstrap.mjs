import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createClassicUiBundleServer } from './classicUiBundle.mjs';
import { getAntigravityAppDataDir } from './dataDir.mjs';

const SIDECAR_SEMVER_RE = /^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?$/;
const HTML_ESCAPE_MAP = Object.freeze({
  '&': '&amp;',
  '<': '&lt;',
  '>': '&gt;',
  '"': '&quot;',
  "'": '&#39;',
});

// SYNC-INVARIANT [SYNC-HTML-ESC]: Mirror of ZWAppsScanner/sidecars/scanner/ui/render.js:esc. Keep both implementations in sync.
function escapeHtml(value) {
  return String(value ?? '').replace(/[&<>"']/g, (ch) => HTML_ESCAPE_MAP[ch]);
}
// END SYNC-INVARIANT [SYNC-HTML-ESC]

function readSemverFromManifest(filePath, prefix = 'v') {
  try {
    if (!fs.existsSync(filePath)) {
      return '';
    }
    const rawText = fs.readFileSync(filePath, 'utf8');
    const cleanText = rawText.charCodeAt(0) === 0xfeff ? rawText.slice(1) : rawText;
    const parsed = JSON.parse(cleanText);
    if (!parsed || typeof parsed !== 'object' || typeof parsed.version !== 'string') {
      return '';
    }
    const normalized = parsed.version.trim().replace(/^[vV]/, '');
    if (!SIDECAR_SEMVER_RE.test(normalized)) {
      return '';
    }
    const safePrefix = prefix == null ? 'v' : String(prefix);
    return `${safePrefix}${normalized}`;
  } catch {
    return '';
  }
}

export function readSidecarVersion(webRoot, { prefix = 'v' } = {}) {
  if (!webRoot || typeof webRoot !== 'string') {
    return '';
  }
  const resolvedRoot = path.resolve(webRoot);
  const candidates = [
    path.join(resolvedRoot, 'package.json'),
    path.resolve(resolvedRoot, '..', '..', 'plugin.json'),
  ];
  for (const candidate of candidates) {
    const version = readSemverFromManifest(candidate, prefix);
    if (version) {
      return version;
    }
  }
  return '';
}

export function injectSidecarVersion(html, version) {
  const safeVersion = escapeHtml(version);
  return String(html ?? '').replace(/<!--SIDECAR_VERSION-->/g, () => safeVersion);
}

function resolvePathForComparison(targetPath) {
  const resolved = path.resolve(targetPath);
  try {
    return fs.realpathSync(resolved);
  } catch {
    return resolved;
  }
}

export function isEntrypoint(importMetaUrl, argv1 = process.argv[1]) {
  if (!importMetaUrl || !argv1 || typeof argv1 !== 'string') {
    return false;
  }
  let entryPath;
  try {
    const parsed = new URL(importMetaUrl);
    parsed.search = '';
    parsed.hash = '';
    entryPath = fileURLToPath(parsed);
  } catch {
    return false;
  }
  const left = resolvePathForComparison(entryPath);
  const right = resolvePathForComparison(argv1);
  if (process.platform === 'win32') {
    return left.toLowerCase() === right.toLowerCase();
  }
  return left === right;
}

export function jsonError(ResponseCtor, message, status = 400, { code = null, extra = undefined } = {}) {
  if (typeof ResponseCtor !== 'function') {
    throw new TypeError('jsonError requires a Response constructor as its first argument.');
  }
  const payload = {
    ok: false,
    error: String(message || 'Request failed'),
    code: code ?? null,
    ...(extra && typeof extra === 'object' ? extra : {}),
  };
  return new ResponseCtor(JSON.stringify(payload), {
    status,
    contentType: 'application/json; charset=utf-8',
  });
}

export function registerShutdownHandlers(onShutdown, { signals = ['SIGINT', 'SIGTERM', 'SIGHUP'], includeBeforeExit = true, logger = console } = {}) {
  let triggered = false;
  let shutdownPromise = null;

  const invokeOnce = (reason) => {
    if (triggered) {
      return shutdownPromise || Promise.resolve();
    }
    triggered = true;
    shutdownPromise = Promise.resolve().then(() => onShutdown?.(reason)).catch((err) => {
      logger?.error?.('[sidecarBootstrap] Shutdown handler error:', err?.message || err);
    });
    return shutdownPromise;
  };

  const listeners = [];
  for (const sig of signals) {
    const handler = () => {
      void invokeOnce(sig);
    };
    process.on(sig, handler);
    listeners.push(['signal', sig, handler]);
  }
  if (includeBeforeExit) {
    const beforeExitHandler = () => {
      void invokeOnce('beforeExit');
    };
    process.on('beforeExit', beforeExitHandler);
    listeners.push(['beforeExit', 'beforeExit', beforeExitHandler]);
  }

  return function detach() {
    for (const [, eventName, handler] of listeners) {
      process.removeListener(eventName, handler);
    }
    listeners.length = 0;
  };
}

export async function loadSidecarSdk({
  env = process.env,
  homeDir = os.homedir(),
  importFn = null,
} = {}) {
  const doImport = typeof importFn === 'function' ? importFn : (specifier) => import(specifier);
  try {
    return await doImport('sidecar_sdk');
  } catch (err) {
    if (err?.code !== 'ERR_MODULE_NOT_FOUND' && err?.code !== 'MODULE_NOT_FOUND') {
      throw err;
    }
    const candidates = [
      path.join(getAntigravityAppDataDir({ env, homeDir }), 'lib', 'node_modules', 'sidecar_sdk', 'index.mjs'),
      path.join(homeDir, '.gemini', 'antigravity', 'lib', 'node_modules', 'sidecar_sdk', 'index.mjs'),
    ];
    const seen = new Set();
    for (const fallbackSdk of candidates) {
      const resolved = path.resolve(fallbackSdk);
      if (seen.has(resolved)) continue;
      seen.add(resolved);
      if (fs.existsSync(resolved)) {
        return await doImport(pathToFileURL(resolved).href);
      }
    }
    throw err;
  }
}

export async function constructSidecarApp({
  SidecarApp = null,
  webPort = undefined,
  uiToken = undefined,
  env = process.env,
  homeDir = os.homedir(),
  importFn = null,
  sdkLoader = loadSidecarSdk,
} = {}) {
  const SidecarAppCtor = SidecarApp || (await sdkLoader({ env, homeDir, importFn })).SidecarApp;
  if (typeof SidecarAppCtor !== 'function') {
    throw new TypeError('constructSidecarApp could not resolve a SidecarApp constructor.');
  }
  const hasWebPort = webPort !== undefined && webPort !== null;
  const hasUiToken = uiToken !== undefined && uiToken !== null;
  if (!hasWebPort && !hasUiToken) {
    return new SidecarAppCtor();
  }

  const keys = [
    'ANTIGRAVITY_LS_ADDRESS',
    'ANTIGRAVITY_CSRF_TOKEN',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
  ];
  const saved = Object.fromEntries(keys.map((k) => [k, env[k]]));
  try {
    env.ANTIGRAVITY_LS_ADDRESS ||= '127.0.0.1:1';
    env.ANTIGRAVITY_CSRF_TOKEN ||= 'sidecar-local';
    if (hasWebPort) env.ANTIGRAVITY_SIDECAR_WEB_PORT = String(webPort);
    if (hasUiToken) env.ANTIGRAVITY_SIDECAR_UI_TOKEN = String(uiToken);
    return new SidecarAppCtor();
  } finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete env[k];
      else env[k] = v;
    }
  }
}

export function createSidecarApp({
  createApp,
  registerRoutes = null,
  onStart = null,
  onServer = null,
  onShutdown = null,
  cleanup = null,
  logger = console,
} = {}) {
  if (typeof createApp !== 'function') {
    throw new TypeError('createSidecarApp requires a createApp(options) factory.');
  }

  return {
    async start(options = {}) {
      const app = await createApp(options);
      if (typeof registerRoutes === 'function') {
        await registerRoutes(app, options);
      }

      let stopped = false;
      let stopPromise = null;
      let detachSignals = () => {};

      const stop = async (reason = 'stop') => {
        if (stopped) {
          return stopPromise || Promise.resolve();
        }
        stopped = true;
        stopPromise = (async () => {
          try {
            detachSignals();
          } catch {}
          for (const hook of [onShutdown, cleanup]) {
            if (typeof hook === 'function') {
              try {
                await hook(app, reason);
              } catch (err) {
                logger?.error?.('[sidecarBootstrap] Cleanup hook failed:', err?.message || err);
              }
            }
          }
          if (typeof app?.stop === 'function') {
            await app.stop();
          } else if (typeof app?.close === 'function') {
            await app.close();
          }
        })();
        return stopPromise;
      };

      if (options?.registerSignalHandlers !== false) {
        detachSignals = registerShutdownHandlers((sig) => stop(sig), { logger });
      }

      let onStartCalled = false;
      let appStarted = false;
      let server = null;
      try {
        if (typeof onStart === 'function') {
          onStartCalled = true;
          await onStart(app, options);
        }
        if (typeof app?.run === 'function' && options.autoRun !== false) {
          appStarted = true;
          server = await app.run();
          if (typeof onServer === 'function') {
            await onServer(server, app, options);
          }
        }
      } catch (err) {
        stopped = true;
        try {
          detachSignals();
        } catch {}
        if (onStartCalled) {
          for (const hook of [onShutdown, cleanup]) {
            if (typeof hook === 'function') {
              try {
                await hook(app, 'start-error');
              } catch (hookErr) {
                logger?.error?.('[sidecarBootstrap] Cleanup hook failed:', hookErr?.message || hookErr);
              }
            }
          }
        }
        if (appStarted) {
          try {
            if (typeof app?.stop === 'function') {
              await app.stop();
            } else if (typeof app?.close === 'function') {
              await app.close();
            }
          } catch (stopErr) {
            logger?.error?.('[sidecarBootstrap] App stop failed after startup error:', stopErr?.message || stopErr);
          }
        }
        throw err;
      }

      return { app, server, stop };
    },
  };
}

export function registerClassicUiRoutes(
  app,
  {
    webRoot,
    sharedUiDir = path.resolve(webRoot, '..', '..', 'shared', 'ui'),
    ResponseCtor,
    exposeGlobal = null,
    logoPath = null,
    extraAssets = null,
    transformIndexHtml = null,
    onPageRequest = null,
    bootAssetVersion = Date.now().toString(36),
  } = {}
) {
  if (!app || typeof app.page !== 'function' || typeof app.api !== 'function') {
    throw new TypeError('registerClassicUiRoutes requires an app with page() and api() methods.');
  }
  if (!webRoot || typeof webRoot !== 'string') {
    throw new TypeError('registerClassicUiRoutes requires a valid webRoot path.');
  }
  if (typeof ResponseCtor !== 'function') {
    throw new TypeError('registerClassicUiRoutes requires a ResponseCtor constructor.');
  }

  const themeTokensPath = sharedUiDir ? path.join(sharedUiDir, 'themeTokens.css') : null;
  const componentsCssPath = sharedUiDir ? path.join(sharedUiDir, 'components.css') : null;
  const bundleServer = createClassicUiBundleServer({
    entryPath: path.join(webRoot, 'app.js'),
    allowedRoots: sharedUiDir ? [webRoot, sharedUiDir] : [webRoot],
    ...(exposeGlobal ? { exposeGlobal } : {}),
    watchMtimes: true,
  });
  const panelVersion = readSidecarVersion(webRoot);
  const noStore = { 'Cache-Control': 'no-store' };

  function getAssetVersion(filename) {
    let primaryVer;
    try {
      primaryVer = Math.trunc(fs.statSync(path.join(webRoot, filename)).mtimeMs).toString(36);
    } catch {
      return bootAssetVersion;
    }
    if (filename === 'styles.css' && sharedUiDir) {
      const parts = [primaryVer];
      for (const sharedCssPath of [themeTokensPath, componentsCssPath]) {
        if (!sharedCssPath) continue;
        try {
          parts.push(Math.trunc(fs.statSync(sharedCssPath).mtimeMs).toString(36));
        } catch {
          // Omit missing shared CSS files cleanly
        }
      }
      return parts.join('-');
    }
    return primaryVer;
  }

  app.page('/', () => {
    if (typeof onPageRequest === 'function') {
      onPageRequest();
    }
    const html = fs.readFileSync(path.join(webRoot, 'index.html'), 'utf8');
    let rendered = html
      .replace('href="/styles.css"', () => `href="/styles.css?v=${getAssetVersion('styles.css')}"`)
      .replace('src="/app.js"', () => `src="/app.js?v=${bundleServer.getVersion()}"`);
    if (typeof transformIndexHtml === 'function') {
      rendered = transformIndexHtml(rendered);
    }
    rendered = injectSidecarVersion(rendered, panelVersion);
    return new ResponseCtor(rendered, {
      contentType: 'text/html; charset=utf-8',
      headers: noStore,
    });
  });

  app.api(
    '/app.js',
    () =>
      new ResponseCtor(bundleServer.getBundle().code, {
        contentType: 'application/javascript; charset=utf-8',
        headers: noStore,
      }),
    'GET'
  );

  app.api(
    '/styles.css',
    () => {
      const pluginCss = fs.readFileSync(path.join(webRoot, 'styles.css'), 'utf8');
      let css = pluginCss;
      if (themeTokensPath && fs.existsSync(themeTokensPath)) {
        const tokensCss = fs.readFileSync(themeTokensPath, 'utf8');
        css = tokensCss.endsWith('\n') ? `${tokensCss}${css}` : `${tokensCss}\n${css}`;
      }
      if (componentsCssPath && fs.existsSync(componentsCssPath)) {
        const componentsCss = fs.readFileSync(componentsCssPath, 'utf8');
        css = css.endsWith('\n') ? `${css}${componentsCss}` : `${css}\n${componentsCss}`;
      }
      return new ResponseCtor(css, {
        contentType: 'text/css; charset=utf-8',
        headers: noStore,
      });
    },
    'GET'
  );

  if (logoPath) {
    app.api(
      '/assets/logo.svg',
      () =>
        new ResponseCtor(fs.readFileSync(logoPath, 'utf8'), {
          contentType: 'image/svg+xml; charset=utf-8',
          headers: noStore,
        }),
      'GET'
    );
  }

  if (extraAssets) {
    const entries =
      extraAssets instanceof Map || Array.isArray(extraAssets)
        ? extraAssets
        : Object.entries(extraAssets);
    for (const [route, [filePath, contentType]] of entries) {
      app.api(
        route,
        () =>
          new ResponseCtor(fs.readFileSync(filePath, 'utf8'), {
            contentType,
            headers: noStore,
          }),
        'GET'
      );
    }
  }

  return { bundleServer, panelVersion, getAssetVersion };
}
