/**
 * Shared floating toast controller for Antigravity sidecar UIs.
 */
export function createToastController(
  elOrGetter,
  { defaultTtlMs = 3500, defaultIsError = false, dismissOnClick = true, env = globalThis } = {}
) {
  let timer = null;
  let boundEl = null;
  let destroyed = false;

  const setT = env?.setTimeout || setTimeout;
  const clearT = env?.clearTimeout || clearTimeout;

  const resolveEl = () => (typeof elOrGetter === 'function' ? elOrGetter() : elOrGetter) || null;

  const hide = () => {
    if (timer !== null) {
      clearT(timer);
      timer = null;
    }
    const el = resolveEl();
    if (!el) return;
    el.classList?.remove?.('visible');
    el.setAttribute?.('aria-hidden', 'true');
  };

  const onClick = () => hide();

  const show = (msg, opts = {}) => {
    if (destroyed) return false;
    const el = resolveEl();
    if (!el) return false;

    if (dismissOnClick && boundEl !== el) {
      boundEl?.removeEventListener?.('click', onClick);
      el.addEventListener?.('click', onClick);
      boundEl = el;
    }

    const { isError = defaultIsError, ttlMs = defaultTtlMs } = opts || {};
    if (timer !== null) {
      clearT(timer);
      timer = null;
    }

    el.textContent = String(msg ?? '');
    el.classList?.toggle?.('error', Boolean(isError));
    el.setAttribute?.('aria-hidden', 'false');
    el.classList?.add?.('visible');

    const parsedTtl = Number(ttlMs);
    if (Number.isFinite(parsedTtl) && parsedTtl > 0) {
      timer = setT(() => {
        timer = null;
        hide();
      }, Math.trunc(parsedTtl));
      if (typeof timer?.unref === 'function') {
        timer.unref();
      }
    }
    return true;
  };

  const destroy = () => {
    destroyed = true;
    hide();
    if (boundEl) {
      boundEl.removeEventListener?.('click', onClick);
      boundEl = null;
    }
  };

  return { show, hide, destroy };
}
