const NODE_GLOBALS = {
  AbortController: 'readonly',
  AbortSignal: 'readonly',
  Buffer: 'readonly',
  URL: 'readonly',
  URLSearchParams: 'readonly',
  clearInterval: 'readonly',
  clearTimeout: 'readonly',
  console: 'readonly',
  process: 'readonly',
  queueMicrotask: 'readonly',
  setInterval: 'readonly',
  setTimeout: 'readonly',
  TextDecoder: 'readonly',
  TextEncoder: 'readonly',
  fetch: 'readonly',
  Response: 'readonly',
  Request: 'readonly',
  Headers: 'readonly',
  SharedArrayBuffer: 'readonly',
  Int32Array: 'readonly',
  Atomics: 'readonly',
  WebSocket: 'readonly',
  structuredClone: 'readonly',
};

const BROWSER_GLOBALS = {
  AbortController: 'readonly',
  AbortSignal: 'readonly',
  Blob: 'readonly',
  CustomEvent: 'readonly',
  DOMException: 'readonly',
  Event: 'readonly',
  EventSource: 'readonly',
  FormData: 'readonly',
  Headers: 'readonly',
  HTMLElement: 'readonly',
  MutationObserver: 'readonly',
  Node: 'readonly',
  Request: 'readonly',
  ResizeObserver: 'readonly',
  Response: 'readonly',
  URL: 'readonly',
  URLSearchParams: 'readonly',
  clearInterval: 'readonly',
  clearTimeout: 'readonly',
  console: 'readonly',
  document: 'readonly',
  fetch: 'readonly',
  getComputedStyle: 'readonly',
  history: 'readonly',
  localStorage: 'readonly',
  location: 'readonly',
  navigator: 'readonly',
  performance: 'readonly',
  requestAnimationFrame: 'readonly',
  cancelAnimationFrame: 'readonly',
  setInterval: 'readonly',
  setTimeout: 'readonly',
  structuredClone: 'readonly',
  window: 'readonly',
};

const BROWSER_TEST_GLOBALS = {
  ...NODE_GLOBALS,
  ...BROWSER_GLOBALS,
  ClipboardEvent: 'readonly',
  DataTransfer: 'readonly',
  Element: 'readonly',
  HTMLInputElement: 'readonly',
  HTMLTextAreaElement: 'readonly',
  Image: 'readonly',
  getComputedStyle: 'readonly',
};

export const SHARED_RULES = {
  'no-unused-vars': ['error', { argsIgnorePattern: '^_', caughtErrors: 'none' }],
  'no-undef': 'error',
  eqeqeq: ['error', 'always', { null: 'ignore' }],
  'no-var': 'error',
  'prefer-const': 'error',
  'no-eval': 'error',
  'no-implied-eval': 'error',
  'no-new-func': 'error',
};

export function createPluginEslintConfig({
  nodeFiles = ['**/*.mjs'],
  browserFiles = ['**/ui/*.js', '**/app.js'],
  browserTestFiles = [
    '**/test/headlessBrowser.mjs',
    '**/test/screenshotHarness.mjs',
    '**/tests/*Browser*.mjs',
    '**/tests/test_browser_ui*.mjs',
    '**/scripts/screenshots/*.mjs',
  ],
  ignores = ['**/node_modules/**', '**/dist/**', '**/shared/**'],
} = {}) {
  return [
    {
      ignores,
    },
    {
      files: nodeFiles,
      languageOptions: {
        ecmaVersion: 'latest',
        sourceType: 'module',
        globals: NODE_GLOBALS,
      },
      rules: SHARED_RULES,
    },
    {
      files: browserFiles,
      languageOptions: {
        ecmaVersion: 'latest',
        sourceType: 'module',
        globals: BROWSER_GLOBALS,
      },
      rules: SHARED_RULES,
    },
    {
      files: browserTestFiles,
      languageOptions: {
        ecmaVersion: 'latest',
        sourceType: 'module',
        globals: BROWSER_TEST_GLOBALS,
      },
      rules: SHARED_RULES,
    },
  ];
}

export default createPluginEslintConfig({
  nodeFiles: ['js/**/*.mjs', 'lint/**/*.mjs', 'test/**/*.mjs', 'tests/**/*.mjs'],
  browserFiles: ['ui/**/*.js', 'test/mockSidecarPreload.js'],
  browserTestFiles: [
    'test/headlessBrowser.mjs',
    'test/screenshotHarness.mjs',
    'tests/Test-PluginCommonBrowser.mjs',
  ],
  ignores: ['**/node_modules/**', '**/dist/**'],
});
