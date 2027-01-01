/**
 * Shared keyed two-click arm & countdown controller for Antigravity sidecar UIs.
 */

function normalizeTtl(ttlMs, fallback) {
  return ttlMs !== undefined && Number.isFinite(Number(ttlMs)) && Number(ttlMs) > 0
    ? Math.trunc(Number(ttlMs))
    : fallback;
}

function normalizeGuard(guardMs, fallback) {
  return guardMs !== undefined && Number.isFinite(Number(guardMs)) && Number(guardMs) >= 0
    ? Math.trunc(Number(guardMs))
    : fallback;
}

function mergePayload(base, incoming) {
  if (incoming === undefined) return base;
  if (
    base &&
    typeof base === 'object' &&
    !Array.isArray(base) &&
    incoming &&
    typeof incoming === 'object' &&
    !Array.isArray(incoming)
  ) {
    return { ...base, ...incoming };
  }
  return incoming;
}

function isThenable(value) {
  return Boolean(value && (typeof value === 'object' || typeof value === 'function') && typeof value.then === 'function');
}

export class TwoClickArmController {
  constructor({
    ttlMs = 1500,
    guardMs = 250,
    exclusive = false,
    now = () => Date.now(),
    prepare = null,
    confirm = null,
    onArm = null,
    onConfirm = null,
    onExpire = null,
    onCancel = null,
    onError = null,
    onPhaseChange = null,
  } = {}) {
    this._ttlMs = normalizeTtl(ttlMs, 1500);
    this._guardMs = normalizeGuard(guardMs, 250);
    this._exclusive = Boolean(exclusive);
    this._now = typeof now === 'function' ? now : () => Date.now();
    this._prepare = typeof prepare === 'function' ? prepare : null;
    this._confirm = typeof confirm === 'function' ? confirm : null;
    this._onArm = typeof onArm === 'function' ? onArm : null;
    this._onConfirm = typeof onConfirm === 'function' ? onConfirm : null;
    this._onExpire = typeof onExpire === 'function' ? onExpire : null;
    this._onCancel = typeof onCancel === 'function' ? onCancel : null;
    this._onError = typeof onError === 'function' ? onError : null;
    this._onPhaseChange = typeof onPhaseChange === 'function' ? onPhaseChange : null;
    this._slots = new Map();
    this._nextToken = 0;
  }

  _clearTimers(slot) {
    if (!slot) return;
    if (slot.expireTimer !== null) {
      clearTimeout(slot.expireTimer);
      slot.expireTimer = null;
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

  _makeState(key, slot = null) {
    if (!slot) {
      return {
        key,
        phase: 'idle',
        armedAt: 0,
        expiresAt: 0,
        ttlMs: this._ttlMs,
        guardMs: this._guardMs,
        payload: null,
      };
    }
    return {
      key,
      phase: slot.phase,
      armedAt: slot.armedAt,
      expiresAt: slot.armedAt > 0 ? slot.armedAt + slot.ttlMs : 0,
      ttlMs: slot.ttlMs,
      guardMs: slot.guardMs,
      payload: slot.payload,
    };
  }

  _emitPhase(key, slot = null) {
    if (this._onPhaseChange) {
      this._onPhaseChange(key, this._makeState(key, slot));
    }
  }

  _cancelOtherSlots(exceptKey, reason = 'exclusive') {
    for (const [otherKey, otherSlot] of [...this._slots.entries()]) {
      if (otherKey !== exceptKey && otherSlot.phase !== 'submitting') {
        this.cancel(otherKey, reason);
      }
    }
  }

  _finishArm(key, slot, { ttlMs, guardMs, payload } = {}) {
    slot.phase = 'armed';
    slot.armedAt = this._now();
    slot.ttlMs = normalizeTtl(ttlMs, slot.ttlMs);
    slot.guardMs = normalizeGuard(guardMs, slot.guardMs);
    slot.payload = mergePayload(slot.payload, payload);
    slot.expireTimer = setTimeout(() => {
      const current = this._slots.get(key);
      if (current !== slot || current.phase !== 'armed') return;
      this._clearTimers(current);
      this._slots.delete(key);
      this._emitPhase(key, null);
      const expCtx = this._makeContext(current, { reason: 'expire' });
      if (this._onExpire) {
        this._onExpire(key, expCtx);
      } else if (this._onCancel) {
        this._onCancel(key, expCtx);
      }
    }, slot.ttlMs);
    if (typeof slot.expireTimer.unref === 'function') {
      slot.expireTimer.unref();
    }

    this._emitPhase(key, slot);
    if (this._onArm) {
      this._onArm(key, this._makeContext(slot));
    }
    return 'armed';
  }

  getState(key) {
    return this._makeState(key, this._slots.get(key) || null);
  }

  arm(key, { ttlMs, guardMs, payload } = {}) {
    const existing = this._slots.get(key);
    if (existing?.phase === 'submitting') {
      return 'busy';
    }
    if (existing) {
      this.cancel(key, 'rearm');
    }
    if (this._exclusive) {
      this._cancelOtherSlots(key, 'exclusive');
    }

    const slot = {
      key,
      phase: 'armed',
      token: ++this._nextToken,
      armedAt: 0,
      ttlMs: normalizeTtl(ttlMs, this._ttlMs),
      guardMs: normalizeGuard(guardMs, this._guardMs),
      payload: payload === undefined ? null : payload,
      expireTimer: null,
    };
    this._slots.set(key, slot);
    return this._finishArm(key, slot, { ttlMs, guardMs, payload });
  }

  trigger(key, { ttlMs, guardMs, payload } = {}) {
    const slot = this._slots.get(key);
    if (!slot) {
      if (!this._prepare) {
        return this.arm(key, { ttlMs, guardMs, payload });
      }
      if (this._exclusive) {
        this._cancelOtherSlots(key, 'exclusive');
      }
      const token = ++this._nextToken;
      const armingSlot = {
        key,
        phase: 'arming',
        token,
        armedAt: 0,
        ttlMs: normalizeTtl(ttlMs, this._ttlMs),
        guardMs: normalizeGuard(guardMs, this._guardMs),
        payload: payload === undefined ? null : payload,
        expireTimer: null,
      };
      this._slots.set(key, armingSlot);
      this._emitPhase(key, armingSlot);

      const onPrepared = (prep) => {
        if (
          this._slots.get(key) !== armingSlot ||
          armingSlot.token !== token ||
          armingSlot.phase !== 'arming'
        ) {
          return 'cancelled';
        }
        const nextTtl = prep?.ttlMs !== undefined ? prep.ttlMs : armingSlot.ttlMs;
        const nextGuard = prep?.guardMs !== undefined ? prep.guardMs : armingSlot.guardMs;
        const hasPrepPayload = prep && typeof prep === 'object' && 'payload' in prep;
        const nextPayload = hasPrepPayload ? prep.payload : undefined;
        return this._finishArm(key, armingSlot, {
          ttlMs: nextTtl,
          guardMs: nextGuard,
          payload: nextPayload,
        });
      };

      const onPrepError = (err) => {
        if (this._slots.get(key) === armingSlot && armingSlot.token === token) {
          this._slots.delete(key);
          this._emitPhase(key, null);
        }
        if (this._onError) {
          this._onError(key, err, this._makeContext(armingSlot));
          return 'error';
        }
        throw err;
      };

      let prepResult;
      try {
        prepResult = this._prepare(key, this._makeContext(armingSlot));
      } catch (err) {
        return onPrepError(err);
      }
      if (isThenable(prepResult)) {
        return prepResult.then(onPrepared, onPrepError);
      }
      return onPrepared(prepResult);
    }

    if (slot.phase === 'arming' || slot.phase === 'submitting') {
      return 'busy';
    }

    const elapsed = this._now() - slot.armedAt;
    if (elapsed < slot.guardMs) {
      return 'guarded';
    }

    this._clearTimers(slot);
    slot.payload = mergePayload(slot.payload, payload);
    const confirmCtx = this._makeContext(slot);

    if (this._confirm) {
      const token = slot.token;
      slot.phase = 'submitting';
      this._emitPhase(key, slot);

      const finishSuccess = (res) => {
        if (this._slots.get(key) === slot && slot.token === token) {
          this._slots.delete(key);
          this._emitPhase(key, null);
        }
        if (this._onConfirm) {
          this._onConfirm(key, confirmCtx, res);
        }
        return 'confirmed';
      };

      const finishError = (err) => {
        if (this._slots.get(key) === slot && slot.token === token) {
          this._slots.delete(key);
          this._emitPhase(key, null);
        }
        if (this._onError) {
          this._onError(key, err, confirmCtx);
          return 'error';
        }
        throw err;
      };

      let confirmResult;
      try {
        confirmResult = this._confirm(key, confirmCtx);
      } catch (err) {
        return finishError(err);
      }
      if (isThenable(confirmResult)) {
        return confirmResult.then(finishSuccess, finishError);
      }
      return finishSuccess(confirmResult);
    }

    this._slots.delete(key);
    this._emitPhase(key, null);
    if (this._onConfirm) {
      const res = this._onConfirm(key, confirmCtx);
      if (isThenable(res) && this._onError) {
        res.catch((err) => this._onError(key, err, confirmCtx));
      }
    }
    return 'confirmed';
  }

  cancel(key, reason = 'cancel') {
    const slot = this._slots.get(key);
    if (!slot || slot.phase === 'submitting') {
      return false;
    }
    this._clearTimers(slot);
    this._slots.delete(key);
    this._emitPhase(key, null);
    const cancelCtx = this._makeContext(slot, { reason });
    if (this._onCancel) {
      this._onCancel(key, cancelCtx);
    }
    return true;
  }

  isArmed(key) {
    return this._slots.get(key)?.phase === 'armed';
  }

  destroy() {
    const entries = [...this._slots.entries()];
    this._slots.clear();
    for (const [key, slot] of entries) {
      this._clearTimers(slot);
      if (this._onPhaseChange) {
        try {
          this._onPhaseChange(key, this._makeState(key, null));
        } catch {
          // Ignore teardown listener errors
        }
      }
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

export function getArmStyleVars(armState, nowMs = Date.now()) {
  if (!armState || (armState.phase && armState.phase !== 'armed')) {
    return { '--agy-arm-ms': null, '--agy-arm-delay': null };
  }
  const ttlMs = Number(armState.ttlMs);
  if (!Number.isFinite(ttlMs) || ttlMs <= 0) {
    return { '--agy-arm-ms': null, '--agy-arm-delay': null };
  }
  const normTtl = Math.max(1, Math.trunc(ttlMs));
  const armedAt = Number.isFinite(Number(armState.armedAt)) ? Number(armState.armedAt) : nowMs;
  const elapsed = Math.max(0, Math.min(normTtl, Math.trunc(nowMs - armedAt)));
  return {
    '--agy-arm-ms': `${normTtl}ms`,
    '--agy-arm-delay': elapsed > 0 ? `-${elapsed}ms` : '0ms',
  };
}

function applyArmVars(btn, armState, nowMs) {
  if (!btn?.style) return;
  const vars = getArmStyleVars(armState, nowMs);
  for (const [prop, val] of Object.entries(vars)) {
    if (val === null) {
      btn.style.removeProperty?.(prop);
    } else {
      btn.style.setProperty?.(prop, val);
    }
  }
}

export function createTwoClickButtonManager({
  ttlMs = 1500,
  guardMs = 250,
  exclusive = true,
  now = () => Date.now(),
  isBusy = () => false,
  onArm = null,
  onConfirm = null,
  onExpire = null,
  onCancel = null,
  onError = null,
} = {}) {
  const slotMeta = new Map();
  let activeKey = '';

  const resolveLabelEl = (btn, explicitLabelEl) =>
    explicitLabelEl || btn?.querySelector?.('.agy-confirm-label') || null;

  const setIdleVisual = (key) => {
    if (activeKey === key) activeKey = '';
    const meta = slotMeta.get(key);
    if (!meta) return;
    const { btn, labelEl, idleAria, origLabel, onDisarm } = meta;
    btn?.classList?.remove?.('armed');
    applyArmVars(btn, null, now());
    const lbl = resolveLabelEl(btn, labelEl);
    if (lbl && origLabel != null) {
      lbl.textContent = origLabel;
    }
    if (btn && idleAria) {
      btn.setAttribute?.('aria-label', idleAria);
    }
    if (typeof onDisarm === 'function') {
      onDisarm(key, meta);
    }
  };

  const controller = new TwoClickArmController({
    ttlMs,
    guardMs,
    exclusive,
    now,
    onArm: (key, ctx) => {
      activeKey = key;
      const meta = slotMeta.get(key);
      if (meta) {
        const { btn, labelEl, armedLabel, armedAria } = meta;
        const lbl = resolveLabelEl(btn, labelEl);
        if (lbl) {
          if (lbl.dataset && !lbl.dataset.idleLabel && meta.origLabel) {
            lbl.dataset.idleLabel = meta.origLabel;
          }
          lbl.textContent = armedLabel ?? lbl.dataset?.confirmLabel ?? 'Confirm';
        }
        if (btn && armedAria) {
          btn.setAttribute?.('aria-label', armedAria);
        }
        applyArmVars(btn, { phase: 'armed', ...ctx }, now());
        btn?.classList?.remove?.('armed');
        void btn?.offsetWidth;
        btn?.classList?.add?.('armed');
      }
      if (typeof onArm === 'function') {
        onArm(key, ctx);
      }
    },
    onConfirm: (key, ctx) => {
      const meta = slotMeta.get(key);
      setIdleVisual(key);
      slotMeta.delete(key);
      meta?.onConfirmed?.(key, ctx);
      if (typeof onConfirm === 'function') {
        onConfirm(key, ctx);
      }
    },
    onExpire: (key, ctx) => {
      setIdleVisual(key);
      slotMeta.delete(key);
      if (typeof onExpire === 'function') {
        onExpire(key, ctx);
      } else if (typeof onCancel === 'function') {
        onCancel(key, ctx);
      }
    },
    onCancel: (key, ctx) => {
      setIdleVisual(key);
      slotMeta.delete(key);
      if (typeof onCancel === 'function') {
        onCancel(key, ctx);
      }
    },
    onError: (key, err, ctx) => {
      setIdleVisual(key);
      slotMeta.delete(key);
      if (typeof onError === 'function') {
        onError(key, err, ctx);
      }
    },
  });

  function triggerButton(btn, key, opts = {}) {
    if (!btn || btn.disabled || isBusy()) {
      return 'ignored';
    }
    const normKey = String(key ?? '');
    const existing = slotMeta.get(normKey);
    const lbl = resolveLabelEl(btn, opts.labelEl);
    const isAlreadyArmed = controller.isArmed(normKey);
    const origLabel =
      opts.idleLabel ??
      (isAlreadyArmed && existing?.origLabel != null
        ? existing.origLabel
        : lbl?.dataset?.idleLabel ?? lbl?.textContent ?? btn.textContent ?? '');

    slotMeta.set(normKey, {
      btn,
      labelEl: opts.labelEl || null,
      origLabel,
      armedLabel: opts.armedLabel ?? lbl?.dataset?.confirmLabel ?? 'Confirm',
      idleAria: opts.idleAria ?? existing?.idleAria ?? '',
      armedAria: opts.armedAria ?? existing?.armedAria ?? '',
      onDisarm: opts.onDisarm ?? existing?.onDisarm ?? null,
      onConfirmed:
        typeof opts.onConfirm === 'function'
          ? opts.onConfirm
          : typeof opts.onConfirmed === 'function'
            ? opts.onConfirmed
            : existing?.onConfirmed ?? null,
    });

    return controller.trigger(normKey, {
      ttlMs: opts.ttlMs,
      guardMs: opts.guardMs,
      payload: opts.payload,
    });
  }

  function register({
    id,
    btn,
    labelEl = null,
    idleLabel,
    armedLabel = 'Confirm',
    idleAria = '',
    armedAria = '',
    ttlMs: regTtl,
    guardMs: regGuard,
    onDisarm = null,
  }) {
    const slotPrefix = `${String(id ?? '')}:`;
    if (btn) {
      applyArmVars(btn, { phase: 'armed', ttlMs: normalizeTtl(regTtl, ttlMs), armedAt: now() }, now());
    }
    return {
      get armed() {
        return Boolean(
          activeKey && activeKey.startsWith(slotPrefix) && controller.isArmed(activeKey)
        );
      },
      get armedKey() {
        return this.armed ? activeKey.slice(slotPrefix.length) : '';
      },
      disarm(reason = 'disarm') {
        if (activeKey && activeKey.startsWith(slotPrefix)) {
          return controller.cancel(activeKey, reason);
        }
        return false;
      },
      handleClick(key = '', onConfirmed = null, extraOpts = {}) {
        const normSubKey = String(key ?? '');
        const fullKey = `${slotPrefix}${normSubKey}`;
        return triggerButton(btn, fullKey, {
          labelEl,
          idleLabel,
          armedLabel,
          idleAria,
          armedAria,
          ttlMs: regTtl,
          guardMs: regGuard,
          onDisarm,
          onConfirmed,
          ...extraOpts,
        });
      },
    };
  }

  function disarm(key, reason = 'disarm') {
    return controller.cancel(String(key ?? ''), reason);
  }

  function disarmAll(reason = 'disarm-all') {
    if (activeKey) {
      return controller.cancel(activeKey, reason);
    }
    return false;
  }

  function destroy() {
    activeKey = '';
    controller.destroy();
    slotMeta.clear();
  }

  return {
    controller,
    register,
    triggerButton,
    isArmed: (key) => controller.isArmed(String(key ?? '')),
    getArmedKey: () => (activeKey && controller.isArmed(activeKey) ? activeKey : ''),
    disarm,
    disarmAll,
    destroy,
  };
}
