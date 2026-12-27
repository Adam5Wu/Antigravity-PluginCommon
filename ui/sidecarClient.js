/**
 * Shared authenticated sidecar HTTP/JSON client helpers for Antigravity side pane UIs.
 */

function isAbortSignal(value) {
  return Boolean(
    value &&
      typeof value === 'object' &&
      typeof value.aborted === 'boolean' &&
      typeof value.addEventListener === 'function'
  );
}

export function apiFetch(path, options = {}, env = globalThis) {
  const win = env?.window || env;
  if (typeof win?.sidecar?.fetch === 'function') {
    return win.sidecar.fetch(path, options);
  }
  const HeadersCtor = env?.Headers || Headers;
  const fetchFn = env?.fetch || fetch;
  const headers = new HeadersCtor(options.headers || {});
  if (options.body && !headers.has('Content-Type')) {
    headers.set('Content-Type', 'application/json');
  }
  return fetchFn(path, { ...options, headers });
}

export async function apiJson(path, options = {}, env = globalThis) {
  const { allowMalformedJson = false, throwOnOkFalse = true, ...fetchOptions } = options || {};
  const res = await apiFetch(path, fetchOptions, env);
  let data = null;
  try {
    data = await res.json();
  } catch {
    if (!allowMalformedJson) {
      const err = new Error(`HTTP ${res.status}`);
      err.httpStatus = res.status;
      throw err;
    }
    data = {};
  }
  if (!res.ok || (throwOnOkFalse && data?.ok === false)) {
    const err = new Error(data?.error || `HTTP ${res.status}`);
    err.httpStatus = res.status;
    err.code = data?.code ?? null;
    err.trust = data?.trust ?? null;
    err.resolutionPlan = data?.resolutionPlan ?? null;
    err.migrationPlan = data?.migrationPlan ?? null;
    err.state = data?.state ?? null;
    throw err;
  }
  return data;
}

export function apiPostJson(path, payload = {}, signalOrOptions = undefined, env = globalThis) {
  const extraOpts = isAbortSignal(signalOrOptions)
    ? { signal: signalOrOptions }
    : signalOrOptions && typeof signalOrOptions === 'object'
      ? { ...signalOrOptions }
      : {};
  return apiJson(
    path,
    {
      ...extraOpts,
      method: 'POST',
      body: JSON.stringify(payload ?? {}),
    },
    env
  );
}

export const apiPost = apiPostJson;
