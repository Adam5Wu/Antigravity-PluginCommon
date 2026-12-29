import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { getAntigravityAppDataDir } from './dataDir.mjs';

const SIDECAR_SEMVER_RE = /^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?$/;
const HTML_ESCAPE_MAP = Object.freeze({
  '&': '&amp;',
  '<': '&lt;',
  '>': '&gt;',
  '"': '&quot;',
  "'": '&#39;',
});

function escapeHtml(value) {
  return String(value ?? '').replace(/[&<>"']/g, (ch) => HTML_ESCAPE_MAP[ch]);
}

function readSemverFromManifest(filePath) {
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
    return `v${normalized}`;
  } catch {
    return '';
  }
}

export function readSidecarVersion(webRoot) {
  if (!webRoot || typeof webRoot !== 'string') {
    return '';
  }
  const resolvedRoot = path.resolve(webRoot);
  const candidates = [
    path.join(resolvedRoot, 'package.json'),
    path.resolve(resolvedRoot, '..', '..', 'plugin.json'),
  ];
  for (const candidate of candidates) {
    const version = readSemverFromManifest(candidate);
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

      detachSignals = registerShutdownHandlers((sig) => stop(sig), { logger });

      if (typeof onStart === 'function') {
        await onStart(app, options);
      }
      let server = null;
      if (typeof app?.run === 'function' && options.autoRun !== false) {
        server = await app.run();
        if (typeof onServer === 'function') {
          await onServer(server, app, options);
        }
      }

      return { app, server, stop };
    },
  };
}
