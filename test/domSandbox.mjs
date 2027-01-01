export function makeClassList(initial = [], onChange = null) {
  const set = new Set(initial);
  const notify = () => {
    if (typeof onChange === 'function') {
      onChange(Array.from(set).join(' '));
    }
  };
  return {
    add: (...cls) => {
      for (const c of cls) {
        if (c) set.add(String(c));
      }
      notify();
    },
    remove: (...cls) => {
      for (const c of cls) {
        set.delete(String(c));
      }
      notify();
    },
    toggle: (c, force) => {
      const token = String(c);
      let next;
      if (force === undefined) {
        if (set.has(token)) {
          set.delete(token);
          next = false;
        } else {
          set.add(token);
          next = true;
        }
      } else if (force) {
        set.add(token);
        next = true;
      } else {
        set.delete(token);
        next = false;
      }
      notify();
      return next;
    },
    contains: (c) => set.has(String(c)),
    toString: () => Array.from(set).join(' '),
  };
}

function makeTextNode(text) {
  const node = {
    nodeType: 3,
    _parent: null,
    _data: String(text ?? ''),
    get parentNode() {
      return node._parent;
    },
    set parentNode(val) {
      node._parent = val;
    },
    get data() {
      return node._data;
    },
    set data(val) {
      node._data = String(val ?? '');
    },
    get textContent() {
      return node._data;
    },
    set textContent(val) {
      node._data = String(val ?? '');
    },
    appendData: (str) => {
      node._data += String(str ?? '');
    },
    remove: () => {
      if (node._parent && Array.isArray(node._parent.children)) {
        const idx = node._parent.children.indexOf(node);
        if (idx !== -1) node._parent.children.splice(idx, 1);
      }
      node._parent = null;
    },
  };
  return node;
}

function parseAttrSelector(sel) {
  const m = sel.match(/^\[([A-Za-z0-9_-]+)(?:=(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]$/);
  if (!m) return null;
  const hasVal = m[2] !== undefined || m[3] !== undefined || m[4] !== undefined;
  return {
    name: m[1],
    hasVal,
    val: hasVal ? (m[2] ?? m[3] ?? m[4] ?? '') : null,
  };
}

function matchesSimpleSelector(node, selector) {
  if (!node || typeof node !== 'object' || node.nodeType === 3) return false;
  const sel = String(selector || '').trim();
  if (!sel) return false;
  if (sel.startsWith('.')) {
    const cls = sel.slice(1);
    return Boolean(
      node.classList?.contains?.(cls) ||
      String(node.className || '').split(/\s+/).filter(Boolean).includes(cls),
    );
  }
  if (sel.startsWith('#')) {
    return node.id === sel.slice(1);
  }
  const attrSpec = parseAttrSelector(sel);
  if (attrSpec) {
    let actual = null;
    if (attrSpec.name.startsWith('data-') && node.dataset) {
      const camel = attrSpec.name.slice(5).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
      if (node.dataset[camel] !== undefined) {
        actual = String(node.dataset[camel]);
      } else if (node.dataset[attrSpec.name.slice(5)] !== undefined) {
        actual = String(node.dataset[attrSpec.name.slice(5)]);
      }
    }
    if (actual === null && typeof node.getAttribute === 'function') {
      actual = node.getAttribute(attrSpec.name);
    }
    if (!attrSpec.hasVal) {
      return actual !== null && actual !== undefined;
    }
    return actual === attrSpec.val;
  }
  return String(node.tagName || '').toUpperCase() === sel.toUpperCase();
}

function createStyleMock() {
  return {
    setProperty(k, v) {
      this[k] = String(v);
    },
    removeProperty(k) {
      const prev = Object.prototype.hasOwnProperty.call(this, k) ? this[k] : '';
      delete this[k];
      return prev;
    },
    getPropertyValue(k) {
      return Object.prototype.hasOwnProperty.call(this, k) ? String(this[k]) : '';
    },
  };
}

export function makeElement({
  id = '',
  tagName = 'DIV',
  namespaceURI = null,
  syncDispatch = false,
  textContentClearMode = 'any',
  innerHTMLClearMode = 'empty',
  clientWidth = 800,
  clientHeight = 100,
} = {}) {
  const listeners = new Map();
  const children = [];
  const attrs = {};
  let _text = '';
  let _innerHtml = '';
  let _className = '';
  let _classList = makeClassList([], (next) => {
    _className = next;
    if (next) {
      attrs.class = next;
    } else {
      delete attrs.class;
    }
  });

  const attrKey = (k) => (namespaceURI ? String(k) : String(k).toLowerCase());

  const detachChildren = () => {
    for (const ch of children) {
      if (ch && typeof ch === 'object') {
        ch._parent = null;
      }
    }
    children.length = 0;
  };

  const syncClassTokens = (val) => {
    _className = String(val ?? '');
    const tokens = _className.split(/\s+/).filter(Boolean);
    _classList = makeClassList(tokens, (next) => {
      _className = next;
      if (next) {
        attrs.class = next;
      } else {
        delete attrs.class;
      }
    });
    if (_className) {
      attrs.class = _className;
    } else {
      delete attrs.class;
    }
  };

  const el = {
    id,
    tagName: namespaceURI ? String(tagName) : String(tagName || 'DIV').toUpperCase(),
    namespaceURI,
    _parent: null,
    get parentNode() {
      return el._parent;
    },
    set parentNode(val) {
      el._parent = val;
    },
    type: (!namespaceURI && String(tagName || '').toUpperCase() === 'INPUT') ? 'text' : '',
    value: '',
    checked: false,
    disabled: false,
    open: false,
    selected: false,
    title: '',
    scrollTop: 0,
    scrollHeight: 0,
    clientWidth,
    clientHeight,
    offsetWidth: 0,
    style: createStyleMock(),
    dataset: {},
    attrs,
    children,
    get firstChild() {
      return children[0] || null;
    },
    get firstElementChild() {
      return children.find((c) => c && c.nodeType !== 3) || null;
    },
    get childElementCount() {
      return children.filter((c) => c && c.nodeType !== 3).length;
    },
    get textContent() {
      return _text;
    },
    set textContent(val) {
      _text = String(val ?? '');
      if (textContentClearMode === 'any' || (textContentClearMode === 'empty' && _text === '')) {
        detachChildren();
      }
    },
    get innerHTML() {
      return _innerHtml;
    },
    set innerHTML(val) {
      _innerHtml = String(val ?? '');
      if (innerHTMLClearMode === 'any' || (innerHTMLClearMode === 'empty' && _innerHtml === '')) {
        detachChildren();
      }
    },
    get className() {
      return _className;
    },
    set className(val) {
      syncClassTokens(val);
    },
    get classList() {
      return _classList;
    },
    setAttribute: (k, v) => {
      const key = attrKey(k);
      const str = String(v);
      attrs[key] = str;
      if (key === 'class') {
        syncClassTokens(str);
      }
    },
    getAttribute: (k) => {
      const key = attrKey(k);
      return Object.prototype.hasOwnProperty.call(attrs, key) ? attrs[key] : null;
    },
    hasAttribute: (k) => Object.prototype.hasOwnProperty.call(attrs, attrKey(k)),
    removeAttribute: (k) => {
      const key = attrKey(k);
      delete attrs[key];
      if (key === 'class') {
        syncClassTokens('');
      }
    },
    appendChild: (node) => {
      appendSingleNode(node);
      return node;
    },
    append: (...nodes) => {
      for (const node of nodes) {
        appendSingleNode(node);
      }
    },
    removeChild: (ch) => {
      const idx = children.indexOf(ch);
      if (idx < 0) {
        throw new Error('removeChild: not a child');
      }
      children.splice(idx, 1);
      if (ch && typeof ch === 'object') {
        ch._parent = null;
      }
      return ch;
    },
    remove: () => {
      if (el._parent && Array.isArray(el._parent.children)) {
        const idx = el._parent.children.indexOf(el);
        if (idx !== -1) el._parent.children.splice(idx, 1);
      }
      el._parent = null;
    },
    contains: (other) => {
      if (other === el) return true;
      for (const ch of children) {
        if (ch === other) return true;
        if (typeof ch?.contains === 'function' && ch.contains(other)) return true;
      }
      return false;
    },
    querySelector: (selector) => {
      const dfs = (cur) => {
        for (const ch of cur.children || []) {
          if (matchesSimpleSelector(ch, selector)) return ch;
          const found = dfs(ch);
          if (found) return found;
        }
        return null;
      };
      return dfs(el);
    },
    focus: () => {},
    select: () => {},
    addEventListener: (type, fn) => {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener: (type, fn) => {
      const arr = listeners.get(type);
      if (arr) listeners.set(type, arr.filter((f) => f !== fn));
    },
    dispatch: (type, evt = {}) => {
      const list = [...(listeners.get(type) || [])];
      const evObj = { target: el, currentTarget: el, preventDefault: () => {}, stopPropagation: () => {}, ...evt };
      if (syncDispatch) {
        for (const fn of list) fn(evObj);
        return;
      }
      return (async () => {
        for (const fn of list) await fn(evObj);
      })();
    },
    dispatchEvent: (evt = {}) => {
      const type = evt?.type;
      if (!type) return syncDispatch ? true : Promise.resolve(true);
      const list = [...(listeners.get(type) || [])];
      if (syncDispatch) {
        for (const fn of list) fn(evt);
        return true;
      }
      return (async () => {
        for (const fn of list) await fn(evt);
        return true;
      })();
    },
  };

  function appendSingleNode(node) {
    if (node === null || node === undefined) return;
    if (typeof node === 'string' || typeof node === 'number') {
      const textNode = makeTextNode(node);
      textNode._parent = el;
      children.push(textNode);
      return;
    }
    if (node._isFragment) {
      for (const child of node.children) {
        if (child && typeof child === 'object') {
          child._parent = el;
        }
        children.push(child);
      }
      node.children.length = 0;
      return;
    }
    if (node._parent === el) {
      const prevIdx = children.indexOf(node);
      if (prevIdx !== -1) children.splice(prevIdx, 1);
    } else if (node._parent && typeof node.remove === 'function') {
      node.remove();
    }
    if (typeof node === 'object') {
      node._parent = el;
    }
    children.push(node);
  }

  return el;
}

function createLocalStorageMock(initialLocalStorage = {}) {
  const store = new Map(Object.entries(initialLocalStorage).map(([k, v]) => [String(k), String(v)]));
  return {
    getItem: (k) => (store.has(String(k)) ? store.get(String(k)) : null),
    setItem: (k, v) => {
      store.set(String(k), String(v));
    },
    removeItem: (k) => {
      store.delete(String(k));
    },
    clear: () => {
      store.clear();
    },
  };
}

export function createDocumentWindowMock(options = {}) {
  const {
    syncDispatch = false,
    textContentClearMode = 'any',
    innerHTMLClearMode = 'empty',
    initialLocalStorage = {},
    defaultClientWidth = 800,
    defaultClientHeight = 100,
    elementFactory = null,
    querySelectorImpl = null,
    querySelectorAllImpl = null,
  } = options;

  const elements = new Map();
  const docListeners = new Map();
  const winListeners = new Map();

  const createEl = (opts = {}) => {
    if (typeof elementFactory === 'function') {
      return elementFactory(opts);
    }
    return makeElement({
      syncDispatch,
      textContentClearMode,
      innerHTMLClearMode,
      clientWidth: defaultClientWidth,
      clientHeight: defaultClientHeight,
      ...opts,
    });
  };

  const getEl = (id) => {
    if (!elements.has(id)) {
      elements.set(id, createEl({ id, tagName: 'DIV' }));
    }
    return elements.get(id);
  };

  const localStorage = createLocalStorageMock(initialLocalStorage);
  const docEl = createEl({ id: 'html', tagName: 'HTML' });

  const createDocumentFragment = () => {
    const frag = {
      _isFragment: true,
      children: [],
      appendChild(n) {
        if (n && n._isFragment) {
          for (const child of n.children) {
            if (child && typeof child === 'object') {
              child._parent = frag;
            }
            frag.children.push(child);
          }
          n.children.length = 0;
        } else if (n !== null && n !== undefined) {
          if (n._parent === frag) {
            const idx = frag.children.indexOf(n);
            if (idx !== -1) frag.children.splice(idx, 1);
          } else if (n._parent && typeof n.remove === 'function') {
            n.remove();
          }
          if (typeof n === 'object') {
            n._parent = frag;
          }
          frag.children.push(n);
        }
        return n;
      },
      append(...nodes) {
        for (const n of nodes) {
          if (n === null || n === undefined) continue;
          if (typeof n === 'string' || typeof n === 'number') {
            const textNode = makeTextNode(n);
            textNode._parent = frag;
            frag.children.push(textNode);
          } else {
            frag.appendChild(n);
          }
        }
      },
    };
    return frag;
  };

  const doc = {
    documentElement: docEl,
    visibilityState: 'visible',
    activeElement: null,
    getElementById: getEl,
    createElement: (tag) => createEl({ id: '', tagName: String(tag || 'DIV').toUpperCase() }),
    createElementNS: (ns, tag) => createEl({ id: '', tagName: String(tag || ''), namespaceURI: ns }),
    createDocumentFragment,
    createTextNode: (text) => makeTextNode(text),
    querySelector: (sel) => {
      if (typeof querySelectorImpl === 'function') {
        const res = querySelectorImpl(sel);
        if (res !== undefined) return res;
      }
      if (typeof sel === 'string' && sel.startsWith('#')) {
        return elements.get(sel.slice(1)) || null;
      }
      for (const el of elements.values()) {
        if (matchesSimpleSelector(el, sel)) return el;
      }
      return null;
    },
    querySelectorAll: (sel) => {
      if (typeof querySelectorAllImpl === 'function') {
        return querySelectorAllImpl(sel);
      }
      const out = [];
      for (const el of elements.values()) {
        if (matchesSimpleSelector(el, sel)) out.push(el);
      }
      return out;
    },
    addEventListener: (type, fn) => {
      if (!docListeners.has(type)) docListeners.set(type, []);
      docListeners.get(type).push(fn);
    },
    removeEventListener: (type, fn) => {
      const arr = docListeners.get(type);
      if (arr) docListeners.set(type, arr.filter((f) => f !== fn));
    },
    dispatch: (type, evt = {}) => {
      const list = [...(docListeners.get(type) || [])];
      const evObj = { preventDefault: () => {}, stopPropagation: () => {}, ...evt };
      if (syncDispatch) {
        for (const fn of list) fn(evObj);
        return;
      }
      return (async () => {
        for (const fn of list) await fn(evObj);
      })();
    },
    dispatchEvent: (evt = {}) => {
      const type = evt?.type;
      if (!type) return syncDispatch ? true : Promise.resolve(true);
      const list = [...(docListeners.get(type) || [])];
      if (syncDispatch) {
        for (const fn of list) fn(evt);
        return true;
      }
      return (async () => {
        for (const fn of list) await fn(evt);
        return true;
      })();
    },
  };

  const win = {
    localStorage,
    addEventListener: (type, fn) => {
      if (!winListeners.has(type)) winListeners.set(type, []);
      winListeners.get(type).push(fn);
    },
    removeEventListener: (type, fn) => {
      const arr = winListeners.get(type);
      if (arr) winListeners.set(type, arr.filter((f) => f !== fn));
    },
    dispatch: (type, evt = {}) => {
      const list = [...(winListeners.get(type) || [])];
      const evObj = { preventDefault: () => {}, stopPropagation: () => {}, ...evt };
      if (syncDispatch) {
        for (const fn of list) fn(evObj);
        return;
      }
      return (async () => {
        for (const fn of list) await fn(evObj);
      })();
    },
    dispatchEvent: (evt = {}) => {
      const type = evt?.type;
      if (!type) return syncDispatch ? true : Promise.resolve(true);
      const list = [...(winListeners.get(type) || [])];
      if (syncDispatch) {
        for (const fn of list) fn(evt);
        return true;
      }
      return (async () => {
        for (const fn of list) await fn(evt);
        return true;
      })();
    },
  };

  return {
    document: doc,
    window: win,
    docEl,
    localStorage,
    elements,
    docListeners,
    winListeners,
    getEl,
    makeElement: createEl,
    dispatchDocEvent: doc.dispatch,
    dispatchWindowEvent: win.dispatch,
  };
}
