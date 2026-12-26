/**
 * Contract-faithful preload.js test double matching host sidecar_sdk/preload.js.
 */
(function () {
  const config = (function () {
    const injected =
      typeof window.__ANTIGRAVITY_SIDECAR_CONFIG__ === 'object' &&
      window.__ANTIGRAVITY_SIDECAR_CONFIG__ !== null
        ? window.__ANTIGRAVITY_SIDECAR_CONFIG__
        : null;
    const rawSearch =
      typeof window.__ANTIGRAVITY_SIDECAR_SEARCH__ === 'string' &&
      window.__ANTIGRAVITY_SIDECAR_SEARCH__
        ? window.__ANTIGRAVITY_SIDECAR_SEARCH__
        : window.location.search || '';
    const search = rawSearch && !rawSearch.startsWith('?') ? `?${rawSearch}` : rawSearch;
    const params = new URLSearchParams(search);
    const token =
      (injected && typeof injected.token === 'string' ? injected.token : null) ??
      params.get('token');
    const conversationId =
      (injected && typeof injected.conversationId === 'string' ? injected.conversationId : null) ??
      params.get('conversationId');
    return { token, conversationId };
  })();

  const { token, conversationId } = config;
  const openExternalCalls = [];
  window.__agyOpenExternalCalls = openExternalCalls;

  let currentWorkspaceUris = [];
  let hasInitialWorkspace = false;
  const workspaceListeners = new Set();
  const artifactCommentRemovedListeners = new Set();
  let resolveInitialWorkspace;
  const initialWorkspacePromise = new Promise((resolve) => {
    resolveInitialWorkspace = resolve;
  });

  function areUriArraysEqual(a, b) {
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) {
      if (a[i] !== b[i]) return false;
    }
    return true;
  }

  window.addEventListener('message', (event) => {
    if (event.data?.type === 'theme-change') {
      const vars = event.data.payload?.cssVariables || {};
      for (const [key, value] of Object.entries(vars)) {
        document.documentElement.style.setProperty(key, value);
      }
    } else if (event.data?.type === 'workspace-change') {
      const payload = event.data.payload ?? {};
      const next = Array.isArray(payload.workspaceUris) ? [...payload.workspaceUris] : [];
      const changed = !hasInitialWorkspace || !areUriArraysEqual(currentWorkspaceUris, next);
      currentWorkspaceUris = next;
      hasInitialWorkspace = true;
      resolveInitialWorkspace();
      if (changed) {
        for (const listener of workspaceListeners) {
          try {
            listener([...currentWorkspaceUris]);
          } catch (err) {
            console.error('workspace-change listener failed:', err);
          }
        }
      }
    } else if (
      event.data?.type === 'artifact-comment-removed' &&
      event.source === window.parent
    ) {
      const id = event.data.payload?.id;
      if (typeof id !== 'string') return;
      for (const listener of [...artifactCommentRemovedListeners]) {
        try {
          listener(id);
        } catch (err) {
          console.error('artifact-comment-removed listener failed:', err);
        }
      }
    }
  });

  const applyBodyStyles = () => {
    if (document.body) {
      document.body.style.margin = '0';
      document.body.style.padding = '0';
      document.body.style.background = 'var(--background, #fafafa)';
      document.body.style.color = 'var(--foreground, #333)';
      document.body.style.fontFamily =
        '-apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif';
    }
  };
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', applyBodyStyles);
  } else {
    applyBodyStyles();
  }

  function secureFetch(url, options = {}) {
    const headers = new Headers(options.headers || {});
    headers.set('Content-Type', 'application/json');
    if (token) {
      headers.set('X-Sidecar-Token', token);
    }
    return fetch(url, { ...options, headers });
  }

  function openExternal(rawUrl) {
    if (typeof rawUrl !== 'string') return;
    const trimmed = rawUrl.trim();
    if (!trimmed) return;
    let parsed;
    try {
      parsed = new URL(trimmed);
    } catch {
      return;
    }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return;
    openExternalCalls.push(parsed.href);
    if (window.parent && window.parent !== window) {
      window.parent.postMessage({ type: 'open-external', payload: { url: parsed.href } }, '*');
    }
  }

  window.sidecar = {
    conversationId,
    fetch: secureFetch,
    async getWorkspaceUris() {
      if (window.parent === window) return [];
      await initialWorkspacePromise;
      return [...currentWorkspaceUris];
    },
    onWorkspaceChange(listener) {
      if (typeof listener !== 'function') return () => {};
      workspaceListeners.add(listener);
      if (hasInitialWorkspace) {
        Promise.resolve().then(() => {
          if (workspaceListeners.has(listener)) {
            listener([...currentWorkspaceUris]);
          }
        });
      }
      return () => {
        workspaceListeners.delete(listener);
      };
    },
    agent: {
      async sendMessage(message, convId) {
        const res = await secureFetch('/_sidecar/send-message', {
          method: 'POST',
          body: JSON.stringify({ conversationId: convId || conversationId, message }),
        });
        if (!res.ok) throw new Error(await res.text());
        return res.json();
      },
      async startConversation(message, title) {
        const res = await secureFetch('/_sidecar/new-conversation', {
          method: 'POST',
          body: JSON.stringify({ message, title }),
        });
        if (!res.ok) throw new Error(await res.text());
        return res.json();
      },
      async getConversationMetadata(targetConversationId) {
        const res = await secureFetch('/_sidecar/get-conversation-metadata', {
          method: 'POST',
          body: JSON.stringify({ conversationId: targetConversationId }),
        });
        if (!res.ok) throw new Error(await res.text());
        return res.json();
      },
    },
    ui: {
      toggleAuxPane(request) {
        window.parent.postMessage({ type: 'toggle-aux-pane', payload: request }, '*');
      },
      toggleConversation(targetConversationId, options) {
        const payload =
          options && typeof options === 'object'
            ? { conversationId: targetConversationId, ...options }
            : { conversationId: targetConversationId };
        window.parent.postMessage({ type: 'toggle-conversation', payload }, '*');
      },
      closeConversation() {
        window.parent.postMessage({ type: 'close-conversation' }, '*');
      },
      addArtifactComment(commentPayload = {}) {
        window.parent.postMessage({ type: 'add-artifact-comment', payload: commentPayload }, '*');
      },
      replaceArtifactComment(commentPayload = {}) {
        window.parent.postMessage({ type: 'replace-artifact-comment', payload: commentPayload }, '*');
      },
      removeArtifactComment(id) {
        if (typeof id !== 'string' || !id.trim()) return;
        window.parent.postMessage({ type: 'remove-artifact-comment', payload: { id } }, '*');
      },
      onArtifactCommentRemoved(listener) {
        if (typeof listener !== 'function') return () => {};
        artifactCommentRemovedListeners.add(listener);
        return () => {
          artifactCommentRemovedListeners.delete(listener);
        };
      },
      setTabTitle(title) {
        window.parent.postMessage(
          { type: 'set-tab-title', payload: { title: typeof title === 'string' ? title : null } },
          '*',
        );
      },
      openExternal,
      openHostRoute() {
        return Promise.resolve(false);
      },
      connectPlugin(pluginIds) {
        window.parent.postMessage({ type: 'connect-plugin', payload: { pluginIds } }, '*');
      },
    },
    auth: {
      requestCredentialRefresh() {
        window.parent.postMessage({ type: 'request-credential-refresh' }, '*');
      },
    },
  };
})();
