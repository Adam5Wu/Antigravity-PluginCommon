import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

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

export function createSidecarApp({
  createApp,
  registerRoutes = null,
  onStart = null,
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
      if (typeof app?.run === 'function' && options.autoRun !== false) {
        await app.run();
      }

      return { app, stop };
    },
  };
}
