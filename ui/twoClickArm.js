/**
 * Shared keyed two-click arm & countdown controller for Antigravity sidecar UIs.
 */
export class TwoClickArmController {
  constructor({
    ttlMs = 1500,
    guardMs = 250,
    tickIntervalMs = 50,
    now = () => Date.now(),
    onArm = null,
    onConfirm = null,
    onExpire = null,
    onCancel = null,
    onTick = null,
  } = {}) {
    this._ttlMs = Number.isFinite(Number(ttlMs)) && Number(ttlMs) > 0 ? Math.trunc(Number(ttlMs)) : 1500;
    this._guardMs = Number.isFinite(Number(guardMs)) && Number(guardMs) >= 0 ? Math.trunc(Number(guardMs)) : 250;
    this._tickIntervalMs =
      Number.isFinite(Number(tickIntervalMs)) && Number(tickIntervalMs) >= 16
        ? Math.trunc(Number(tickIntervalMs))
        : 50;
    this._now = typeof now === 'function' ? now : () => Date.now();
    this._onArm = typeof onArm === 'function' ? onArm : null;
    this._onConfirm = typeof onConfirm === 'function' ? onConfirm : null;
    this._onExpire = typeof onExpire === 'function' ? onExpire : null;
    this._onCancel = typeof onCancel === 'function' ? onCancel : null;
    this._onTick = typeof onTick === 'function' ? onTick : null;
    this._slots = new Map();
  }

  _clearTimers(slot) {
    if (!slot) return;
    if (slot.expireTimer !== null) {
      clearTimeout(slot.expireTimer);
      slot.expireTimer = null;
    }
    if (slot.tickTimer !== null) {
      clearInterval(slot.tickTimer);
      slot.tickTimer = null;
    }
  }

  _makeContext(slot, extra = undefined) {
    return {
      armedAt: slot.armedAt,
      ttlMs: slot.ttlMs,
      guardMs: slot.guardMs,
      payload: slot.payload,
      ...(extra || {}),
    };
  }

  arm(key, { ttlMs, guardMs, payload } = {}) {
    if (this._slots.has(key)) {
      this.cancel(key, 'rearm');
    }

    const effTtl =
      ttlMs !== undefined && Number.isFinite(Number(ttlMs)) && Number(ttlMs) > 0
        ? Math.trunc(Number(ttlMs))
        : this._ttlMs;
    const effGuard =
      guardMs !== undefined && Number.isFinite(Number(guardMs)) && Number(guardMs) >= 0
        ? Math.trunc(Number(guardMs))
        : this._guardMs;

    const slot = {
      key,
      armedAt: this._now(),
      ttlMs: effTtl,
      guardMs: effGuard,
      payload: payload === undefined ? null : payload,
      expireTimer: null,
      tickTimer: null,
    };
    this._slots.set(key, slot);

    const ctx = this._makeContext(slot);
    if (this._onArm) {
      this._onArm(key, ctx);
    }
    if (this._onTick) {
      this._onTick(key, 1, ctx);
      slot.tickTimer = setInterval(() => {
        const current = this._slots.get(key);
        if (!current) return;
        const elapsed = this._now() - current.armedAt;
        const ratio = Math.max(0, Math.min(1, 1 - elapsed / current.ttlMs));
        this._onTick(key, ratio, this._makeContext(current));
      }, this._tickIntervalMs);
      if (typeof slot.tickTimer.unref === 'function') {
        slot.tickTimer.unref();
      }
    }

    slot.expireTimer = setTimeout(() => {
      const current = this._slots.get(key);
      if (!current) return;
      this._clearTimers(current);
      this._slots.delete(key);
      const expCtx = this._makeContext(current, { reason: 'expire' });
      if (this._onTick) {
        this._onTick(key, 0, expCtx);
      }
      if (this._onExpire) {
        this._onExpire(key, expCtx);
      } else if (this._onCancel) {
        this._onCancel(key, expCtx);
      }
    }, effTtl);
    if (typeof slot.expireTimer.unref === 'function') {
      slot.expireTimer.unref();
    }

    return 'armed';
  }

  trigger(key, { ttlMs, guardMs, payload } = {}) {
    const slot = this._slots.get(key);
    if (!slot) {
      return this.arm(key, { ttlMs, guardMs, payload });
    }

    const elapsed = this._now() - slot.armedAt;
    if (elapsed < slot.guardMs) {
      return 'guarded';
    }

    this._clearTimers(slot);
    this._slots.delete(key);

    let mergedPayload = slot.payload;
    if (payload !== undefined) {
      if (
        mergedPayload &&
        typeof mergedPayload === 'object' &&
        !Array.isArray(mergedPayload) &&
        payload &&
        typeof payload === 'object' &&
        !Array.isArray(payload)
      ) {
        mergedPayload = { ...mergedPayload, ...payload };
      } else {
        mergedPayload = payload;
      }
    }

    const confirmCtx = this._makeContext({ ...slot, payload: mergedPayload });
    if (this._onTick) {
      this._onTick(key, 0, confirmCtx);
    }
    if (this._onConfirm) {
      this._onConfirm(key, confirmCtx);
    }
    return 'confirmed';
  }

  cancel(key, reason = 'cancel') {
    const slot = this._slots.get(key);
    if (!slot) {
      return false;
    }
    this._clearTimers(slot);
    this._slots.delete(key);
    const cancelCtx = this._makeContext(slot, { reason });
    if (this._onTick) {
      this._onTick(key, 0, cancelCtx);
    }
    if (this._onCancel) {
      this._onCancel(key, cancelCtx);
    }
    return true;
  }

  isArmed(key) {
    return this._slots.has(key);
  }

  destroy() {
    const entries = [...this._slots.entries()];
    this._slots.clear();
    for (const [key, slot] of entries) {
      this._clearTimers(slot);
      if (this._onCancel) {
        try {
          this._onCancel(key, this._makeContext(slot, { reason: 'destroy' }));
        } catch {
          // Ignore teardown listener errors
        }
      }
    }
  }
}
