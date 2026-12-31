import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const DEFAULT_VIEWPORT = { width: 420, height: 800, deviceScaleFactor: 1 };
let failureArtifactSeq = 0;

export const HOST_THEME_PALETTES = Object.freeze({
  dark: Object.freeze({
    '--background': '#18181b',
    '--card': '#202124',
    '--foreground': '#e4e4e7',
    '--secondary-foreground': '#cbd5e1',
    '--muted-foreground': '#94a3b8',
    '--placeholder': '#71717a',
    '--border': 'rgba(255, 255, 255, 0.12)',
    '--card-border': 'rgba(255, 255, 255, 0.12)',
    '--primary': '#2563eb',
    '--primary-foreground': '#ffffff',
    '--error': '#f87171',
  }),
  light: Object.freeze({
    '--background': '#f4f5f7',
    '--card': '#ffffff',
    '--foreground': '#18181b',
    '--secondary-foreground': '#334155',
    '--muted-foreground': '#64748b',
    '--placeholder': '#94a3b8',
    '--border': 'rgba(0, 0, 0, 0.12)',
    '--card-border': 'rgba(0, 0, 0, 0.11)',
    '--primary': '#007acc',
    '--primary-foreground': '#ffffff',
    '--error': '#dc2626',
  }),
});

const KEY_DEFS = {
  Enter: { code: 'Enter', key: 'Enter', vk: 13 },
  Escape: { code: 'Escape', key: 'Escape', vk: 27 },
  Tab: { code: 'Tab', key: 'Tab', vk: 9 },
  Backspace: { code: 'Backspace', key: 'Backspace', vk: 8 },
  Delete: { code: 'Delete', key: 'Delete', vk: 46 },
  ArrowLeft: { code: 'ArrowLeft', key: 'ArrowLeft', vk: 37 },
  ArrowUp: { code: 'ArrowUp', key: 'ArrowUp', vk: 38 },
  ArrowRight: { code: 'ArrowRight', key: 'ArrowRight', vk: 39 },
  ArrowDown: { code: 'ArrowDown', key: 'ArrowDown', vk: 40 },
  Home: { code: 'Home', key: 'Home', vk: 36 },
  End: { code: 'End', key: 'End', vk: 35 },
  Space: { code: 'Space', key: ' ', vk: 32 },
  ' ': { code: 'Space', key: ' ', vk: 32 },
};

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export async function waitUntil(fn, { timeoutMs = 8000, pollMs = 30, message = '' } = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastError = null;
  while (Date.now() <= deadline) {
    try {
      const val = await fn();
      if (val) return val;
      lastError = null;
    } catch (err) {
      lastError = err;
    }
    await sleep(pollMs);
  }
  const suffix = lastError ? ` (last error: ${lastError.message})` : '';
  throw new Error(
    `Timed out after ${timeoutMs}ms waiting for condition${message ? `: ${message}` : ''}${suffix}`,
  );
}

export function createEnvGuard(keys = []) {
  const saved = Object.fromEntries(keys.map((k) => [k, process.env[k]]));
  return {
    restore() {
      for (const [k, v] of Object.entries(saved)) {
        if (v === undefined) delete process.env[k];
        else process.env[k] = v;
      }
    },
  };
}

function fileExists(filePath) {
  if (!filePath || typeof filePath !== 'string') return false;
  try {
    return fs.statSync(filePath).isFile();
  } catch {
    return false;
  }
}

function findViaWhere(exeName) {
  if (process.platform !== 'win32') {
    try {
      const out = execFileSync('which', [exeName], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'ignore'],
      });
      const first = out.split(/\r?\n/).map((s) => s.trim()).find((s) => fileExists(s));
      return first || null;
    } catch {
      return null;
    }
  }
  try {
    const out = execFileSync('where.exe', [exeName], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
      windowsHide: true,
    });
    const first = out.split(/\r?\n/).map((s) => s.trim()).find((s) => fileExists(s));
    return first || null;
  } catch {
    return null;
  }
}

export function resolveChromiumExecutable({ env = process.env } = {}) {
  for (const key of ['ANTIGRAVITY_TEST_BROWSER', 'CHROME_BIN', 'CHROME_PATH']) {
    const candidate = env?.[key];
    if (typeof candidate === 'string' && candidate.trim() && fileExists(candidate.trim())) {
      return candidate.trim();
    }
  }

  const candidates = [];
  if (process.platform === 'win32') {
    const pf = env?.ProgramFiles || 'C:\\Program Files';
    const pf86 = env?.['ProgramFiles(x86)'] || 'C:\\Program Files (x86)';
    const localAppData = env?.LOCALAPPDATA || '';
    candidates.push(
      path.join(pf, 'Google', 'Chrome', 'Application', 'chrome.exe'),
      path.join(pf86, 'Google', 'Chrome', 'Application', 'chrome.exe'),
    );
    if (localAppData) {
      candidates.push(
        path.join(localAppData, 'Google', 'Chrome', 'Application', 'chrome.exe'),
      );
    }
    candidates.push(
      path.join(pf86, 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
      path.join(pf, 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
    );
  } else if (process.platform === 'darwin') {
    candidates.push(
      '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
      '/Applications/Chromium.app/Contents/MacOS/Chromium',
      '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
    );
  } else {
    candidates.push(
      '/usr/bin/google-chrome',
      '/usr/bin/chromium',
      '/usr/bin/chromium-browser',
      '/usr/bin/microsoft-edge',
    );
  }

  for (const candidate of candidates) {
    if (fileExists(candidate)) return candidate;
  }

  const names = process.platform === 'win32'
    ? ['chrome.exe', 'msedge.exe']
    : ['google-chrome', 'chromium', 'chromium-browser', 'microsoft-edge'];
  for (const name of names) {
    const found = findViaWhere(name);
    if (found) return found;
  }
  return null;
}

export function shouldFailOnMissingBrowser(env = process.env) {
  return (
    env?.CI === 'true' ||
    env?.GITHUB_ACTIONS === 'true' ||
    env?.AGY_BROWSER_REQUIRED === '1'
  );
}

function sanitizeFileStem(name) {
  const cleaned = String(name || 'browser-failure')
    .replace(/[^A-Za-z0-9._-]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 96);
  return cleaned || 'browser-failure';
}

function killProcessTree(proc) {
  if (!proc || proc.exitCode !== null || !proc.pid) return;
  if (process.platform === 'win32') {
    try {
      execFileSync('taskkill.exe', ['/F', '/T', '/PID', String(proc.pid)], {
        stdio: 'ignore',
        windowsHide: true,
        timeout: 5000,
      });
      return;
    } catch {
      // Fallback to direct kill
    }
  }
  try {
    proc.kill('SIGKILL');
  } catch {
    // Already exited
  }
}

async function removeDirWithRetry(dirPath, { attempts = 15, delayMs = 100 } = {}) {
  for (let i = 0; i < attempts; i += 1) {
    if (!fs.existsSync(dirPath)) return;
    try {
      fs.rmSync(dirPath, { recursive: true, force: true });
      return;
    } catch {
      if (i === attempts - 1) return;
      await sleep(delayMs);
    }
  }
}

function formatExceptionDetails(details) {
  if (!details) return 'Unknown browser evaluation error';
  const exc = details.exception;
  if (exc?.description) return String(exc.description);
  if (exc?.value !== undefined) return String(exc.value);
  return String(details.text || 'Browser evaluation error');
}

function formatRemoteArg(arg) {
  if (arg && typeof arg === 'object' && arg.type === 'string' && typeof arg.value === 'string') {
    return arg.value;
  }
  if (arg && typeof arg === 'object' && typeof arg.description === 'string') {
    return arg.description;
  }
  if (arg && typeof arg === 'object' && 'value' in arg) {
    return String(arg.value);
  }
  return String(arg?.type ?? '');
}

function shouldIgnoreUrl(url, ignoreUrls) {
  if (!url) return false;
  for (const pat of ignoreUrls) {
    if (typeof pat === 'string' && url.includes(pat)) return true;
    if (pat instanceof RegExp && pat.test(url)) return true;
  }
  return false;
}

function matchesHttpRuleUrl(url, match) {
  if (!url) return false;
  if (match instanceof RegExp) return match.test(url);
  if (typeof match === 'string') {
    try {
      if (new URL(url).pathname === match) return true;
    } catch {
      // Fallback to substring match (e.g., console error lines containing URLs)
    }
    return url.includes(match);
  }
  return false;
}

function createCdpConnection(wsUrl, timeoutMs) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(wsUrl);
    let nextId = 1;
    let closed = false;
    const pending = new Map();
    const listeners = new Map();

    const failPending = (err) => {
      for (const entry of pending.values()) {
        clearTimeout(entry.timer);
        entry.reject(err);
      }
      pending.clear();
    };

    const connectTimer = setTimeout(() => {
      try {
        ws.close();
      } catch {}
      reject(new Error(`Timed out connecting to CDP WebSocket (${wsUrl}) after ${timeoutMs}ms`));
    }, timeoutMs);

    ws.addEventListener('open', () => {
      clearTimeout(connectTimer);
      resolve({
        send(method, params = {}, sessionId = undefined, cmdTimeoutMs = 15000) {
          if (closed) {
            return Promise.reject(new Error(`CDP connection is closed (calling ${method})`));
          }
          const id = nextId++;
          const payload = { id, method, params };
          if (sessionId) payload.sessionId = sessionId;
          return new Promise((resCmd, rejCmd) => {
            const timer = setTimeout(() => {
              pending.delete(id);
              rejCmd(new Error(`CDP command timed out after ${cmdTimeoutMs}ms: ${method}`));
            }, cmdTimeoutMs);
            pending.set(id, { resolve: resCmd, reject: rejCmd, timer });
            try {
              ws.send(JSON.stringify(payload));
            } catch (err) {
              pending.delete(id);
              clearTimeout(timer);
              rejCmd(err);
            }
          });
        },
        on(method, handler) {
          if (!listeners.has(method)) listeners.set(method, new Set());
          listeners.get(method).add(handler);
          return () => {
            const set = listeners.get(method);
            if (set) set.delete(handler);
          };
        },
        close() {
          if (closed) return;
          closed = true;
          failPending(new Error('CDP connection closed'));
          try {
            ws.close();
          } catch {}
        },
      });
    });

    ws.addEventListener('message', (event) => {
      let msg;
      try {
        msg = JSON.parse(String(event.data));
      } catch {
        return;
      }
      if (msg.id && pending.has(msg.id)) {
        const entry = pending.get(msg.id);
        pending.delete(msg.id);
        clearTimeout(entry.timer);
        if (msg.error) {
          const detail = msg.error.data ? ` (${msg.error.data})` : '';
          entry.reject(new Error(`CDP error ${msg.error.code}: ${msg.error.message}${detail}`));
        } else {
          entry.resolve(msg.result || {});
        }
        return;
      }
      if (msg.method && listeners.has(msg.method)) {
        for (const handler of [...listeners.get(msg.method)]) {
          try {
            handler(msg.params || {}, msg.sessionId || '');
          } catch {
            // Keep event dispatch resilient
          }
        }
      }
    });

    ws.addEventListener('error', (err) => {
      clearTimeout(connectTimer);
      if (!closed) {
        reject(new Error(`CDP WebSocket error: ${err?.message || 'connection failed'}`));
      }
    });

    ws.addEventListener('close', () => {
      closed = true;
      failPending(new Error('CDP WebSocket closed'));
    });
  });
}

class BrowserPage {
  constructor(cdp, targetId, sessionId, viewport) {
    this.#cdp = cdp;
    this.#targetId = targetId;
    this.#sessionId = sessionId;
    this.#viewport = { ...viewport, deviceScaleFactor: viewport?.deviceScaleFactor ?? 1 };
    this.#unsubs = [];
    this.#requestsById = new Map();
    this.#loadWaiters = new Set();
    this.#allowedHttpStatuses = [];
    this.#closed = false;
    this.consoleErrors = [];
    this.pageErrors = [];
    this.networkRequests = [];
    this.#wireEvents();
  }

  #cdp;
  #targetId;
  #sessionId;
  #viewport;
  #unsubs;
  #requestsById;
  #loadWaiters;
  #allowedHttpStatuses;
  #closed;

  #send(method, params = {}, timeoutMs = 15000) {
    return this.#cdp.send(method, params, this.#sessionId, timeoutMs);
  }

  #on(method, handler) {
    const wrapped = (params, sid) => {
      if (sid === this.#sessionId) handler(params);
    };
    const unsub = this.#cdp.on(method, wrapped);
    this.#unsubs.push(unsub);
  }

  #wireEvents() {
    this.#on('Page.loadEventFired', () => {
      const waiters = [...this.#loadWaiters];
      this.#loadWaiters.clear();
      for (const w of waiters) w();
    });

    this.#on('Runtime.consoleAPICalled', (params) => {
      if (params.type === 'error') {
        const text = (params.args || []).map(formatRemoteArg).join(' ');
        this.consoleErrors.push(text || 'console.error');
      }
    });

    this.#on('Runtime.exceptionThrown', (params) => {
      this.pageErrors.push(formatExceptionDetails(params.exceptionDetails));
    });

    this.#on('Log.entryAdded', (params) => {
      const entry = params.entry;
      if (entry && entry.level === 'error') {
        const loc = entry.url ? ` (${entry.url})` : '';
        this.consoleErrors.push(`[${entry.source || 'log'}] ${entry.text || ''}${loc}`.trim());
      }
    });

    this.#on('Network.requestWillBeSent', (params) => {
      const req = {
        url: params.request?.url || '',
        method: (params.request?.method || 'GET').toUpperCase(),
        requestHeaders: { ...(params.request?.headers || {}) },
        resourceType: params.type || '',
        secFetchMode:
          params.request?.headers?.['Sec-Fetch-Mode'] ||
          params.request?.headers?.['sec-fetch-mode'] ||
          '',
        status: null,
        failed: false,
        errorText: null,
      };
      this.#requestsById.set(params.requestId, req);
      this.networkRequests.push(req);
    });

    this.#on('Network.requestWillBeSentExtraInfo', (params) => {
      const req = this.#requestsById.get(params.requestId);
      if (req && params.headers) {
        Object.assign(req.requestHeaders, params.headers);
        const mode = params.headers['Sec-Fetch-Mode'] || params.headers['sec-fetch-mode'];
        if (mode) req.secFetchMode = String(mode);
      }
    });

    this.#on('Network.responseReceived', (params) => {
      const req = this.#requestsById.get(params.requestId);
      if (req) {
        req.status = params.response?.status ?? null;
      }
    });

    this.#on('Network.loadingFailed', (params) => {
      const req = this.#requestsById.get(params.requestId);
      if (req) {
        req.failed = true;
        req.errorText = params.errorText || 'failed';
      }
    });
  }

  async init() {
    await this.#send('Page.enable');
    await this.#send('Runtime.enable');
    await this.#send('Log.enable');
    await this.#send('Network.enable');
    await this.#send('DOM.enable');
    await this.setViewport(this.#viewport.width, this.#viewport.height, {
      deviceScaleFactor: this.#viewport.deviceScaleFactor ?? 1,
    });
    await this.#send('Page.addScriptToEvaluateOnNewDocument', {
      source: `(() => {
        const violations = [];
        Object.defineProperty(window, '__agyCspViolations', {
          value: violations,
          configurable: true,
          enumerable: false,
          writable: false,
        });
        document.addEventListener('securitypolicyviolation', (ev) => {
          violations.push({
            blockedURI: ev.blockedURI || '',
            violatedDirective: ev.violatedDirective || '',
            effectiveDirective: ev.effectiveDirective || '',
            sourceFile: ev.sourceFile || '',
            lineNumber: ev.lineNumber || 0,
            columnNumber: ev.columnNumber || 0,
          });
        });
      })();`,
    });
  }

  async addInitScript(source) {
    if (typeof source !== 'string') {
      throw new TypeError('addInitScript requires a source string.');
    }
    await this.#send('Page.addScriptToEvaluateOnNewDocument', { source });
  }

  async setViewport(width, height, { deviceScaleFactor = 1 } = {}) {
    if (!Number.isFinite(width) || width <= 0 || !Number.isFinite(height) || height <= 0) {
      throw new RangeError(`setViewport requires positive finite width and height, got (${width}, ${height}).`);
    }
    if (!Number.isFinite(deviceScaleFactor) || deviceScaleFactor <= 0) {
      throw new RangeError(`setViewport requires a positive finite deviceScaleFactor, got ${deviceScaleFactor}.`);
    }
    this.#viewport = { width, height, deviceScaleFactor };
    await this.#send('Emulation.setDeviceMetricsOverride', {
      width,
      height,
      deviceScaleFactor,
      mobile: false,
    });
  }

  async setTheme(theme, { cssVariables } = {}) {
    if (theme !== 'dark' && theme !== 'light') {
      throw new TypeError(`setTheme requires 'dark' or 'light', got ${JSON.stringify(theme)}.`);
    }
    await this.#send('Emulation.setEmulatedMedia', {
      features: [{ name: 'prefers-color-scheme', value: theme }],
    });
    await this.dispatchHostMessage({
      type: 'theme-change',
      payload: {
        cssVariables: {
          ...HOST_THEME_PALETTES[theme],
          ...(cssVariables || {}),
        },
      },
    });
    await this.waitFor(
      (expected) => document.documentElement.dataset.theme === expected,
      { args: [theme], message: `${theme} theme sync` },
    );
    await this.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
    );
  }

  async capturePng({
    fullPage = false,
    scrollContainerSelector = null,
    clip = null,
    omitBackground = false,
  } = {}) {
    const prev = {
      width: this.#viewport.width,
      height: this.#viewport.height,
      deviceScaleFactor: this.#viewport.deviceScaleFactor ?? 1,
    };
    try {
      if (fullPage === true && !clip) {
        if (scrollContainerSelector) {
          const info = await this.evaluate((sel) => {
            const el = document.querySelector(sel);
            if (!el) return { found: false, extraHeight: 0 };
            el.scrollTop = 0;
            return {
              found: true,
              extraHeight: Math.max(0, Math.ceil(el.scrollHeight - el.clientHeight)),
            };
          }, scrollContainerSelector);
          if (!info?.found) {
            throw new Error(`capturePng scrollContainerSelector not found: ${scrollContainerSelector}`);
          }
          if (info.extraHeight > 0) {
            await this.setViewport(prev.width, prev.height + info.extraHeight, {
              deviceScaleFactor: prev.deviceScaleFactor,
            });
            await this.evaluate(
              () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
            );
          }
        } else {
          const targetHeight = await this.evaluate(() => {
            window.scrollTo(0, 0);
            return Math.ceil(
              Math.max(
                document.documentElement.scrollHeight,
                document.body?.scrollHeight || 0,
                window.innerHeight,
              ),
            );
          });
          if (Number.isFinite(targetHeight) && targetHeight > prev.height) {
            await this.setViewport(prev.width, targetHeight, {
              deviceScaleFactor: prev.deviceScaleFactor,
            });
            await this.evaluate(
              () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))),
            );
          }
        }
      }

      const params = { format: 'png' };
      if (omitBackground) {
        params.omitBackground = true;
      }
      if (clip) {
        params.clip = { ...clip, scale: clip.scale ?? 1 };
      }
      const shot = await this.#send('Page.captureScreenshot', params, 15000);
      if (!shot?.data) {
        throw new Error('CDP Page.captureScreenshot returned empty image data.');
      }
      return Buffer.from(shot.data, 'base64');
    } finally {
      const curScale = this.#viewport.deviceScaleFactor ?? 1;
      if (
        this.#viewport.width !== prev.width ||
        this.#viewport.height !== prev.height ||
        curScale !== prev.deviceScaleFactor
      ) {
        await this.setViewport(prev.width, prev.height, {
          deviceScaleFactor: prev.deviceScaleFactor,
        });
      }
    }
  }

  #createLoadWaiter(timeoutMs) {
    let settled = false;
    let timer = null;
    let onLoad = null;
    const promise = new Promise((resolve, reject) => {
      onLoad = () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.#loadWaiters.delete(onLoad);
        resolve();
      };
      timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        this.#loadWaiters.delete(onLoad);
        reject(new Error(`Timed out waiting for page load event after ${timeoutMs}ms`));
      }, timeoutMs);
      this.#loadWaiters.add(onLoad);
    });
    const cancel = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (onLoad) this.#loadWaiters.delete(onLoad);
    };
    return { promise, cancel };
  }

  async goto(url, { timeoutMs = 12000 } = {}) {
    const load = this.#createLoadWaiter(timeoutMs);
    try {
      const nav = await this.#send('Page.navigate', { url }, timeoutMs);
      if (nav.errorText) {
        throw new Error(`Navigation to ${url} failed: ${nav.errorText}`);
      }
      await load.promise;
    } catch (err) {
      load.cancel();
      throw err;
    }
    await sleep(40);
  }

  async reload({ timeoutMs = 12000 } = {}) {
    const load = this.#createLoadWaiter(timeoutMs);
    try {
      await this.#send('Page.reload', { ignoreCache: false }, timeoutMs);
      await load.promise;
    } catch (err) {
      load.cancel();
      throw err;
    }
    await sleep(40);
  }

  async evaluate(fnOrExpr, ...args) {
    let expression;
    if (typeof fnOrExpr === 'function') {
      const serializedArgs = args.map((a) => JSON.stringify(a)).join(', ');
      expression = `(${fnOrExpr.toString()})(${serializedArgs})`;
    } else {
      expression = String(fnOrExpr);
    }
    const res = await this.#send('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
      userGesture: true,
    });
    if (res.exceptionDetails) {
      throw new Error(formatExceptionDetails(res.exceptionDetails));
    }
    return res.result?.value;
  }

  async waitFor(fn, { args = [], timeoutMs = 8000, pollMs = 30, message = '' } = {}) {
    return waitUntil(() => this.evaluate(fn, ...args), { timeoutMs, pollMs, message });
  }

  async waitForSelector(selector, { visible = true, timeoutMs = 8000 } = {}) {
    await this.waitFor(
      (sel, mustBeVisible) => {
        const el = document.querySelector(sel);
        if (!el) return false;
        if (!mustBeVisible) return true;
        const style = getComputedStyle(el);
        if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
          return false;
        }
        const rect = el.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
      },
      {
        args: [selector, visible],
        timeoutMs,
        message: `selector ${selector}${visible ? ' (visible)' : ''}`,
      },
    );
  }

  async #resolveActionTarget(selector, { requireEnabled = true, checkHitTest = true } = {}) {
    await this.waitForSelector(selector, { visible: true, timeoutMs: 8000 });
    const info = await this.evaluate(
      (sel, mustBeEnabled, doHitTest) => {
        const el = document.querySelector(sel);
        if (!el) return { ok: false, reason: `Element not found: ${sel}` };
        el.scrollIntoView({ block: 'center', inline: 'center' });
        const style = getComputedStyle(el);
        if (style.display === 'none' || style.visibility === 'hidden') {
          return { ok: false, reason: `Element is not visible: ${sel}` };
        }
        if (mustBeEnabled && (el.disabled || el.getAttribute('aria-disabled') === 'true')) {
          return { ok: false, reason: `Element is disabled: ${sel}` };
        }
        const rect = el.getBoundingClientRect();
        if (rect.width <= 0 || rect.height <= 0) {
          return { ok: false, reason: `Element has zero bounding box: ${sel}` };
        }
        const cx = Math.max(0, Math.min(window.innerWidth - 1, rect.left + rect.width / 2));
        const cy = Math.max(0, Math.min(window.innerHeight - 1, rect.top + rect.height / 2));
        if (
          rect.right < 0 ||
          rect.bottom < 0 ||
          rect.left > window.innerWidth ||
          rect.top > window.innerHeight
        ) {
          return { ok: false, reason: `Element is outside viewport: ${sel}` };
        }
        if (doHitTest) {
          const hit = document.elementFromPoint(cx, cy);
          if (!hit || (hit !== el && !el.contains(hit))) {
            const hitDesc = hit
              ? `${hit.tagName.toLowerCase()}${hit.id ? `#${hit.id}` : ''}${hit.className && typeof hit.className === 'string' ? `.${hit.className.trim().split(/\s+/).join('.')}` : ''}`
              : 'null';
            return {
              ok: false,
              reason: `Element ${sel} is occluded at (${Math.round(cx)}, ${Math.round(cy)}) by ${hitDesc}`,
            };
          }
        }
        return { ok: true, x: cx, y: cy };
      },
      selector,
      requireEnabled,
      checkHitTest,
    );
    if (!info || !info.ok) {
      throw new Error(info?.reason || `Cannot interact with ${selector}`);
    }
    return { x: info.x, y: info.y };
  }

  async click(selector, { shift = false, ctrl = false, alt = false, button = 'left', force = false } = {}) {
    const pt = await this.#resolveActionTarget(selector, {
      requireEnabled: !force,
      checkHitTest: !force,
    });
    const modifiers = (alt ? 1 : 0) | (ctrl ? 2 : 0) | (shift ? 8 : 0);
    const buttonsMask = button === 'right' ? 2 : button === 'middle' ? 4 : 1;
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mouseMoved',
      x: pt.x,
      y: pt.y,
      modifiers,
    });
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mousePressed',
      x: pt.x,
      y: pt.y,
      button,
      buttons: buttonsMask,
      clickCount: 1,
      modifiers,
    });
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mouseReleased',
      x: pt.x,
      y: pt.y,
      button,
      buttons: 0,
      clickCount: 1,
      modifiers,
    });
    await sleep(15);
  }

  async hover(selector) {
    const pt = await this.#resolveActionTarget(selector, {
      requireEnabled: false,
      checkHitTest: false,
    });
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mouseMoved',
      x: pt.x,
      y: pt.y,
    });
    await sleep(15);
  }

  async unhover() {
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mouseMoved',
      x: 1,
      y: 1,
    });
    await sleep(15);
  }

  async wheel(selector, deltaY, { shift = false, ctrl = false, alt = false } = {}) {
    const pt = await this.#resolveActionTarget(selector, {
      requireEnabled: false,
      checkHitTest: true,
    });
    const modifiers = (alt ? 1 : 0) | (ctrl ? 2 : 0) | (shift ? 8 : 0);
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mouseMoved',
      x: pt.x,
      y: pt.y,
      modifiers,
    });
    await this.#send('Input.dispatchMouseEvent', {
      type: 'mouseWheel',
      x: pt.x,
      y: pt.y,
      deltaX: 0,
      deltaY,
      modifiers,
    });
    await sleep(20);
  }

  async fill(selector, value) {
    await this.waitForSelector(selector, { visible: true, timeoutMs: 8000 });
    const res = await this.evaluate(
      (sel, val) => {
        const el = document.querySelector(sel);
        if (!el) return { ok: false, reason: `Element not found: ${sel}` };
        if (el.disabled) return { ok: false, reason: `Element is disabled: ${sel}` };
        el.focus();
        const proto =
          el instanceof HTMLTextAreaElement
            ? HTMLTextAreaElement.prototype
            : HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
        if (setter) {
          setter.call(el, String(val));
        } else {
          el.value = String(val);
        }
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { ok: true };
      },
      selector,
      value,
    );
    if (!res?.ok) throw new Error(res?.reason || `Failed to fill ${selector}`);
    await sleep(15);
  }

  async type(selector, text) {
    await this.click(selector);
    await this.#send('Input.insertText', { text: String(text) });
    await sleep(15);
  }

  async press(key, { modifiers = 0 } = {}) {
    const def = KEY_DEFS[key];
    const code = def?.code || (key.length === 1 ? `Key${key.toUpperCase()}` : key);
    const keyVal = def?.key || key;
    const vk = def?.vk || (key.length === 1 ? key.toUpperCase().charCodeAt(0) : 0);
    await this.#send('Input.dispatchKeyEvent', {
      type: 'rawKeyDown',
      key: keyVal,
      code,
      windowsVirtualKeyCode: vk,
      nativeVirtualKeyCode: vk,
      modifiers,
    });
    if (keyVal === 'Enter') {
      await this.#send('Input.dispatchKeyEvent', {
        type: 'char',
        text: '\r',
        unmodifiedText: '\r',
        key: keyVal,
        code,
        windowsVirtualKeyCode: vk,
        modifiers,
      });
    }
    await this.#send('Input.dispatchKeyEvent', {
      type: 'keyUp',
      key: keyVal,
      code,
      windowsVirtualKeyCode: vk,
      nativeVirtualKeyCode: vk,
      modifiers,
    });
    await sleep(15);
  }

  async #setSelectOption(selector, value, { visible = true, requireEnabled = true, requireMatch = true } = {}) {
    await this.waitForSelector(selector, { visible, timeoutMs: 8000 });
    const res = await this.evaluate(
      (sel, val, mustBeEnabled, mustMatchOption) => {
        const el = document.querySelector(sel);
        if (!el) return { ok: false, reason: `Select not found: ${sel}` };
        if (mustBeEnabled && el.disabled) return { ok: false, reason: `Select is disabled: ${sel}` };
        const strVal = String(val);
        if (mustMatchOption) {
          const match = Array.from(el.options || []).find((opt) => opt.value === strVal);
          if (!match) {
            return {
              ok: false,
              reason: `Option "${strVal}" not found in ${sel} (available: ${Array.from(el.options || []).map((o) => o.value).join(', ')})`,
            };
          }
        }
        el.value = strVal;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        if (el.value !== strVal) {
          return { ok: false, reason: `Failed to set select value '${strVal}' on ${sel}` };
        }
        return { ok: true };
      },
      selector,
      value,
      requireEnabled,
      requireMatch,
    );
    if (!res?.ok) throw new Error(res?.reason || `Failed to select ${value} in ${selector}`);
    await sleep(15);
  }

  async selectOption(selector, value) {
    await this.#setSelectOption(selector, value, {
      visible: true,
      requireEnabled: true,
      requireMatch: true,
    });
  }

  async setChecked(selector, checked) {
    await this.waitForSelector(selector, { visible: true, timeoutMs: 8000 });
    const current = await this.evaluate((sel) => {
      const el = document.querySelector(sel);
      return el ? Boolean(el.checked) : null;
    }, selector);
    if (current === null) throw new Error(`Checkbox not found: ${selector}`);
    if (current !== Boolean(checked)) {
      await this.click(selector);
    }
  }

  async paste(selector, text) {
    await this.waitForSelector(selector, { visible: true, timeoutMs: 8000 });
    await this.evaluate(
      (sel, pastedText) => {
        const el = document.querySelector(sel);
        if (!el) throw new Error(`Element not found for paste: ${sel}`);
        el.focus();
        let ev;
        try {
          const dt = new DataTransfer();
          dt.setData('text/plain', String(pastedText));
          ev = new ClipboardEvent('paste', {
            bubbles: true,
            cancelable: true,
            clipboardData: dt,
          });
        } catch {
          ev = new Event('paste', { bubbles: true, cancelable: true });
          Object.defineProperty(ev, 'clipboardData', {
            value: {
              getData: (type) => (type === 'text' || type === 'text/plain' ? String(pastedText) : ''),
            },
          });
        }
        el.dispatchEvent(ev);
      },
      selector,
      text,
    );
    await sleep(15);
  }

  async dispatchHostMessage(payload) {
    await this.evaluate((data) => {
      window.postMessage(data, '*');
    }, payload);
    await sleep(25);
  }

  async getText(selector) {
    return this.evaluate((sel) => {
      const el = document.querySelector(sel);
      return el ? (el.textContent || '').trim() : null;
    }, selector);
  }

  async getValue(selector) {
    return this.evaluate((sel) => {
      const el = document.querySelector(sel);
      return el ? String(el.value ?? '') : null;
    }, selector);
  }

  async isVisible(selector) {
    return this.evaluate((sel) => {
      const el = document.querySelector(sel);
      if (!el) return false;
      const style = getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
        return false;
      }
      const rect = el.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    }, selector);
  }

  async isDisabled(selector) {
    return this.evaluate((sel) => {
      const el = document.querySelector(sel);
      if (!el) return null;
      return Boolean(el.disabled || el.getAttribute('aria-disabled') === 'true');
    }, selector);
  }

  async waitForHidden(selector, { timeoutMs = 8000, message = '' } = {}) {
    await this.waitFor(
      (sel) => {
        const el = document.querySelector(sel);
        if (!el || el.classList.contains('hidden')) return true;
        const style = getComputedStyle(el);
        if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
          return true;
        }
        const rect = el.getBoundingClientRect();
        return rect.width <= 0 || rect.height <= 0;
      },
      {
        args: [selector],
        timeoutMs,
        message: message || `selector ${selector} hidden`,
      },
    );
  }

  async waitForText(selector, expected, { timeoutMs = 8000, message = '' } = {}) {
    const isRegex = expected instanceof RegExp;
    await this.waitFor(
      (sel, pattern, flags, useRegex) => {
        const el = document.querySelector(sel);
        if (!el) return false;
        const txt = (el.textContent || '').trim();
        if (useRegex) {
          return new RegExp(pattern, flags).test(txt);
        }
        return txt === pattern;
      },
      {
        args: [selector, isRegex ? expected.source : String(expected), isRegex ? expected.flags : '', isRegex],
        timeoutMs,
        message: message || `${selector} text matching ${expected}`,
      },
    );
  }

  async setSelectValue(selector, value) {
    await this.#setSelectOption(selector, value, {
      visible: false,
      requireEnabled: false,
      requireMatch: false,
    });
  }

  async clickTwoClickArm(selector, { guardMs = 300, timeoutMs = 8000, armedClass = 'armed' } = {}) {
    await this.click(selector);
    await this.waitFor(
      (sel, cls) => Boolean(document.querySelector(sel)?.classList.contains(cls)),
      { args: [selector, armedClass], timeoutMs, message: `${selector} ${armedClass} on first click` },
    );
    await sleep(guardMs);
    await this.click(selector);
  }

  async hasClass(selector, cls) {
    return this.evaluate(
      (sel, className) => {
        const el = document.querySelector(sel);
        return el ? el.classList.contains(className) : false;
      },
      selector,
      cls,
    );
  }

  async getAttr(selector, attr) {
    return this.evaluate(
      (sel, attrName) => {
        const el = document.querySelector(sel);
        return el ? el.getAttribute(attrName) : null;
      },
      selector,
      attr,
    );
  }

  async getRect(selector) {
    return this.evaluate((sel) => {
      const el = document.querySelector(sel);
      if (!el) return null;
      const r = el.getBoundingClientRect();
      return { left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height };
    }, selector);
  }

  async assertNoHorizontalOverflow({ tolerancePx = 2 } = {}) {
    const metrics = await this.evaluate(() => ({
      scrollWidth: document.documentElement.scrollWidth,
      innerWidth: window.innerWidth,
    }));
    if (metrics.scrollWidth > metrics.innerWidth + tolerancePx) {
      throw new Error(
        `Horizontal overflow detected: scrollWidth=${metrics.scrollWidth} > innerWidth=${metrics.innerWidth} + ${tolerancePx}`,
      );
    }
  }

  async getCspViolations() {
    const list = await this.evaluate(() =>
      Array.isArray(window.__agyCspViolations) ? window.__agyCspViolations : [],
    );
    return Array.isArray(list) ? list : [];
  }

  allowHttpStatus(pathOrRegex, status) {
    this.#allowedHttpStatuses.push({ match: pathOrRegex, status: Number(status) });
  }

  clearAllowedHttpStatuses() {
    this.#allowedHttpStatuses.length = 0;
  }

  #isAllowedHttpResponse(url, status) {
    const code = Number(status);
    return this.#allowedHttpStatuses.some((rule) => rule.status === code && matchesHttpRuleUrl(url, rule.match));
  }

  #isAllowedNetworkConsoleError(msg) {
    if (!msg.startsWith('[network] ')) return false;
    return this.#allowedHttpStatuses.some(
      (rule) => msg.includes(`status of ${rule.status}`) && matchesHttpRuleUrl(msg, rule.match),
    );
  }

  async assertThemeAndApiContract({
    token,
    darkBg = HOST_THEME_PALETTES.dark['--background'],
    darkFg = HOST_THEME_PALETTES.dark['--foreground'],
    lightBg = HOST_THEME_PALETTES.light['--background'],
    lightFg = HOST_THEME_PALETTES.light['--foreground'],
    apiPrefix = '/api/',
    minApiCalls = 1,
  } = {}) {
    if (!token) {
      throw new Error('assertThemeAndApiContract requires token.');
    }
    await this.dispatchHostMessage({
      type: 'theme-change',
      payload: {
        cssVariables: {
          ...HOST_THEME_PALETTES.dark,
          '--background': darkBg,
          '--foreground': darkFg,
        },
      },
    });
    await this.waitFor(() => document.documentElement.dataset.theme === 'dark', {
      message: 'dark theme sync',
    });
    await this.dispatchHostMessage({
      type: 'theme-change',
      payload: {
        cssVariables: {
          ...HOST_THEME_PALETTES.light,
          '--background': lightBg,
          '--foreground': lightFg,
        },
      },
    });
    await this.waitFor(() => document.documentElement.dataset.theme === 'light', {
      message: 'light theme sync',
    });

    const apiReqs = this.networkRequests.filter((r) => {
      try {
        return new URL(r.url).pathname.startsWith(apiPrefix);
      } catch {
        return false;
      }
    });
    if (apiReqs.length < minApiCalls) {
      throw new Error(`Expected at least ${minApiCalls} request(s) under ${apiPrefix}, got ${apiReqs.length}.`);
    }
    for (const r of apiReqs) {
      if (r.method !== 'POST') {
        throw new Error(`Expected POST for ${r.url}, got ${r.method}.`);
      }
      const hdrs = Object.fromEntries(
        Object.entries(r.requestHeaders || {}).map(([k, v]) => [k.toLowerCase(), v]),
      );
      if (hdrs['x-sidecar-token'] !== token) {
        throw new Error(`Missing or invalid X-Sidecar-Token header on ${r.url}.`);
      }
    }
  }

  resetDiagnostics() {
    this.consoleErrors.length = 0;
    this.pageErrors.length = 0;
    this.networkRequests.length = 0;
    this.#requestsById.clear();
    this.#allowedHttpStatuses.length = 0;
  }

  async assertClean({ allowStatuses = [], ignoreUrls = [], ignoreFavicon = true, allowModuleScripts = false } = {}) {
    const effectiveIgnore = ignoreFavicon ? [/\/favicon\.ico(?:[?#)\s]|$)/, ...ignoreUrls] : ignoreUrls;
    const csp = await this.getCspViolations();
    const errors = [];
    if (this.pageErrors.length > 0) {
      errors.push(`Page errors: ${this.pageErrors.join(' | ')}`);
    }
    if (this.consoleErrors.length > 0) {
      const filtered = this.consoleErrors.filter(
        (msg) => !shouldIgnoreUrl(msg, effectiveIgnore) && !this.#isAllowedNetworkConsoleError(msg),
      );
      if (filtered.length > 0) {
        errors.push(`Console errors: ${filtered.join(' | ')}`);
      }
    }
    if (csp.length > 0) {
      errors.push(`CSP violations: ${JSON.stringify(csp)}`);
    }
    const allowedSet = new Set(allowStatuses);
    const badNet = this.networkRequests.filter((r) => {
      if (shouldIgnoreUrl(r.url, effectiveIgnore)) return false;
      if (r.failed && r.errorText !== 'net::ERR_ABORTED') return true;
      if (r.status !== null && r.status >= 400 && !allowedSet.has(r.status) && !this.#isAllowedHttpResponse(r.url, r.status)) {
        return true;
      }
      return false;
    });
    if (badNet.length > 0) {
      errors.push(
        `Unexpected network errors: ${badNet.map((r) => `${r.method} ${r.url} => ${r.status ?? r.errorText}`).join(' | ')}`,
      );
    }
    if (!allowModuleScripts) {
      const moduleScripts = await this.evaluate(() =>
        Array.from(document.querySelectorAll('script[type]'))
          .filter((s) => /^module$/i.test(String(s.type || '').trim()))
          .map((s) => s.getAttribute('src') || '<inline>'),
      );
      if (moduleScripts.length > 0) {
        errors.push(
          `ES module <script type="module"> is incompatible with Antigravity's plugin:// scheme: ${moduleScripts.join(', ')}`,
        );
      }
      const corsScripts = this.networkRequests.filter(
        (r) =>
          !shouldIgnoreUrl(r.url, effectiveIgnore) &&
          r.resourceType === 'Script' &&
          String(r.secFetchMode || '').toLowerCase() === 'cors',
      );
      if (corsScripts.length > 0) {
        errors.push(
          `CORS-mode ES module / dynamic import() script fetch is incompatible with Antigravity's plugin:// scheme: ${corsScripts.map((r) => r.url).join(' | ')}`,
        );
      }
    }
    if (errors.length > 0) {
      throw new Error(errors.join('\n'));
    }
  }

  async captureFailureArtifacts({ outDir = '', testName = 'failure' } = {}) {
    const targetDir =
      outDir ||
      process.env.AGY_BROWSER_ARTIFACT_DIR ||
      path.join(os.tmpdir(), 'agy-browser-failures');
    fs.mkdirSync(targetDir, { recursive: true });
    failureArtifactSeq += 1;
    const stem = `${sanitizeFileStem(testName)}-${process.pid}-${Date.now()}-${failureArtifactSeq}`;
    const written = {};
    try {
      const shot = await this.#send('Page.captureScreenshot', { format: 'png' }, 8000);
      if (shot?.data) {
        const pngPath = path.join(targetDir, `${stem}.png`);
        fs.writeFileSync(pngPath, Buffer.from(shot.data, 'base64'));
        written.png = pngPath;
      }
    } catch {
      // Best-effort artifact capture
    }
    try {
      const html = await this.evaluate(() => document.documentElement?.outerHTML || '');
      const htmlPath = path.join(targetDir, `${stem}.html`);
      fs.writeFileSync(htmlPath, String(html), 'utf8');
      written.html = htmlPath;
    } catch {
      // Best-effort
    }
    try {
      const cspViolations = await this.getCspViolations();
      const diagPath = path.join(targetDir, `${stem}.diag.json`);
      fs.writeFileSync(
        diagPath,
        JSON.stringify(
          {
            testName,
            viewport: this.#viewport,
            consoleErrors: this.consoleErrors,
            pageErrors: this.pageErrors,
            cspViolations,
            networkRequests: this.networkRequests,
          },
          null,
          2,
        ),
        'utf8',
      );
      written.diag = diagPath;
    } catch {
      // Best-effort
    }
    return written;
  }

  async close() {
    if (this.#closed) return;
    this.#closed = true;
    for (const unsub of this.#unsubs) unsub();
    this.#unsubs.length = 0;
    try {
      await this.#cdp.send('Target.closeTarget', { targetId: this.#targetId }, undefined, 3000);
    } catch {
      // Browser may already be closing
    }
  }
}

export async function runWithFailureArtifacts(page, testName, fn, { outDir = '' } = {}) {
  try {
    return await fn();
  } catch (err) {
    if (page) {
      try {
        await page.captureFailureArtifacts({ outDir, testName });
      } catch {
        // Keep original test failure
      }
    }
    throw err;
  }
}

export async function launchBrowser({
  executablePath = null,
  viewport = DEFAULT_VIEWPORT,
  timeoutMs = 15000,
} = {}) {
  const exe = executablePath || resolveChromiumExecutable();
  if (!exe) {
    throw new Error('No Chromium/Chrome/Edge executable found. Set ANTIGRAVITY_TEST_BROWSER to override.');
  }
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'agy-cdp-'));
  const args = [
    '--headless=new',
    '--disable-gpu',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-background-networking',
    '--disable-sync',
    '--disable-extensions',
    '--metrics-recording-only',
    '--mute-audio',
    '--remote-debugging-port=0',
    `--window-size=${viewport.width},${viewport.height}`,
    `--user-data-dir=${userDataDir}`,
    '--disk-cache-size=1',
    '--media-cache-size=1',
    '--disable-gpu-shader-disk-cache',
    '--disable-component-update',
    'about:blank',
  ];

  const proc = spawn(exe, args, {
    stdio: ['ignore', 'ignore', 'pipe'],
    windowsHide: true,
  });

  let cdp;
  try {
    const wsUrl = await new Promise((resolve, reject) => {
      let stderrBuf = '';
      let settled = false;
      const finish = (err, val) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (err) reject(err);
        else resolve(val);
      };
      const timer = setTimeout(() => {
        killProcessTree(proc);
        finish(new Error(`Timed out waiting for Chromium DevTools endpoint after ${timeoutMs}ms.\n${stderrBuf}`));
      }, timeoutMs);

      proc.stderr.on('data', (chunk) => {
        stderrBuf += chunk.toString('utf8');
        const match = stderrBuf.match(/DevTools listening on (ws:\/\/[^\r\n]+)/);
        if (match) {
          finish(null, match[1]);
        }
      });
      proc.on('error', (err) => finish(err));
      proc.on('exit', (code, signal) => {
        finish(new Error(`Chromium exited before DevTools ready (code=${code}, signal=${signal}).\n${stderrBuf}`));
      });
    });

    cdp = await createCdpConnection(wsUrl, timeoutMs);
  } catch (err) {
    killProcessTree(proc);
    await removeDirWithRetry(userDataDir);
    throw err;
  }

  const pages = new Set();
  let closed = false;

  return {
    executablePath: exe,
    async newPage({ viewport: pageViewport = viewport } = {}) {
      const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
      const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
      const page = new BrowserPage(cdp, targetId, sessionId, pageViewport);
      await page.init();
      pages.add(page);
      const origClose = page.close.bind(page);
      page.close = async () => {
        pages.delete(page);
        await origClose();
      };
      return page;
    },
    async withPage(artifactName, fn, pageOpts = {}) {
      const page = await this.newPage(pageOpts);
      try {
        return await runWithFailureArtifacts(page, artifactName, () => fn(page));
      } finally {
        await page.close();
      }
    },
    async close() {
      if (closed) return;
      closed = true;
      for (const page of [...pages]) {
        await page.close();
      }
      try {
        await cdp.send('Browser.close', {}, undefined, 2000);
      } catch {
        // Fallback kill below
      }
      cdp.close();
      if (proc.exitCode === null) {
        await new Promise((resolve) => {
          const timer = setTimeout(resolve, 2000);
          proc.once('exit', () => {
            clearTimeout(timer);
            resolve();
          });
        });
      }
      if (proc.exitCode === null) {
        killProcessTree(proc);
      }
      await removeDirWithRetry(userDataDir);
    },
  };
}
