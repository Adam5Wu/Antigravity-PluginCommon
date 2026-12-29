import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import vm from 'node:vm';

import {
  buildClassicUiBundle,
  createClassicUiBundleServer,
} from '../js/classicUiBundle.mjs';

import {
  constructSidecarApp,
  createSidecarApp,
  injectSidecarVersion,
  isEntrypoint,
  jsonError,
  loadSidecarSdk,
  readSidecarVersion,
  registerShutdownHandlers,
} from '../js/sidecarBootstrap.mjs';
import {
  getAntigravityAppDataDir,
  isWindowsReservedName,
  resolveCrbDataDir,
  resolveOwnSidecarDataDir,
  sanitizeCrbUserKey,
  validateRootSubfolder,
} from '../js/dataDir.mjs';
import {
  ELEVATED_EXIT_CODES,
  REQUIRED_ELEVATED_PROTOCOL_VERSION,
  createElevatedIpcClient,
  encodeProvisionerWireArgs,
} from '../js/elevatedClient.mjs';
import {
  deleteDirectorySafeSync,
  emptyDirectoryReparseSafeSync,
} from '../js/fsSafeDelete.mjs';
import {
  orderItems,
  registerOrderedTests,
  resolveTestOrder,
  runOrderedSubtests,
} from '../test/orderGuard.mjs';
import {
  apiFetch,
  apiJson,
  apiPost,
  apiPostJson,
} from '../ui/sidecarClient.js';
import {
  initThemeSync,
  observeThemeScheme,
  syncThemeScheme,
} from '../ui/themeSync.js';
import { TwoClickArmController } from '../ui/twoClickArm.js';

function makeTempDir(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

const jsUnitCases = [
  {
    name: 'sidecarBootstrap: isEntrypoint handles query/hash and platform case rules',
    fn: () => {
  const tmpDir = makeTempDir('pc_entry_');
  try {
    const scriptPath = path.join(tmpDir, 'MyEntry.mjs');
    fs.writeFileSync(scriptPath, 'export {};\n');
    const urlWithQuery = `${pathToFileURL(scriptPath).href}?cacheBust=1#frag`;

    assert.equal(isEntrypoint(urlWithQuery, scriptPath), true);
    assert.equal(isEntrypoint(urlWithQuery, ''), false);
    assert.equal(isEntrypoint(urlWithQuery, path.join(tmpDir, 'Other.mjs')), false);

    const diffCasePath = path.join(tmpDir, 'myentry.mjs');
    if (process.platform === 'win32') {
      assert.equal(isEntrypoint(urlWithQuery, diffCasePath), true);
    } else {
      assert.equal(isEntrypoint(urlWithQuery, diffCasePath), false);
    }
  } finally {
    deleteDirectorySafeSync(tmpDir);
  }
    },
  },
  {
    name: 'sidecarBootstrap: jsonError and createSidecarApp lifecycle',
    fn: async () => {
  class MockResponse {
    constructor(body, init) {
      this.body = body;
      this.status = init.status;
      this.contentType = init.contentType;
    }
  }

  const errRes = jsonError(MockResponse, 'Bad range', 400, {
    code: 'INVALID_RANGE',
    extra: { field: 'start' },
  });
  assert.equal(errRes.status, 400);
  assert.equal(errRes.contentType, 'application/json; charset=utf-8');
  assert.deepEqual(JSON.parse(errRes.body), {
    ok: false,
    error: 'Bad range',
    code: 'INVALID_RANGE',
    field: 'start',
  });

  const events = [];
  let onServerArgs = null;
  const mockServer = { address: () => ({ port: 43210 }) };
  const lifecycle = createSidecarApp({
    createApp: () => ({
      run: () => {
        events.push('run');
        return mockServer;
      },
      stop: () => events.push('app.stop'),
    }),
    registerRoutes: () => events.push('routes'),
    onStart: () => events.push('onStart'),
    onServer: (server, app) => {
      events.push('onServer');
      onServerArgs = { server, app };
    },
    onShutdown: () => events.push('onShutdown'),
    cleanup: () => events.push('cleanup'),
  });

  assert.deepEqual(events, []);
  const { app, server, stop } = await lifecycle.start();
  assert.deepEqual(events, ['routes', 'onStart', 'run', 'onServer']);
  assert.equal(server, mockServer);
  assert.equal(onServerArgs.server, mockServer);
  assert.equal(onServerArgs.app, app);

  await stop('test');
  await stop('test-repeat');
  assert.deepEqual(events, ['routes', 'onStart', 'run', 'onServer', 'onShutdown', 'cleanup', 'app.stop']);

  const noAutoRun = await lifecycle.start({ autoRun: false });
  assert.equal(noAutoRun.server, null);
  await noAutoRun.stop('cleanup');

  const detach = registerShutdownHandlers(() => {});
  assert.equal(typeof detach, 'function');
  detach();
    },
  },
  {
    name: 'sidecarBootstrap: loadSidecarSdk and constructSidecarApp env scoping & fallback',
    fn: async () => {
  const tmpAppData = makeTempDir('pc_sdk_');
  try {
    const sdkDir = path.join(tmpAppData, 'lib', 'node_modules', 'sidecar_sdk');
    fs.mkdirSync(sdkDir, { recursive: true });
    fs.writeFileSync(
      path.join(sdkDir, 'index.mjs'),
      'export class SidecarApp {}\nexport class Response {}\n',
      'utf8'
    );

    const notFoundErr = Object.assign(new Error('Cannot find package sidecar_sdk'), {
      code: 'ERR_MODULE_NOT_FOUND',
    });
    const loadedFallback = await loadSidecarSdk({
      env: { ANTIGRAVITY_APP_DATA_DIR: tmpAppData },
      homeDir: tmpAppData,
      importFn: async (spec) => {
        if (spec === 'sidecar_sdk') throw notFoundErr;
        return import(spec);
      },
    });
    assert.equal(typeof loadedFallback.SidecarApp, 'function');
    assert.equal(typeof loadedFallback.Response, 'function');

    await assert.rejects(
      () =>
        loadSidecarSdk({
          env: { ANTIGRAVITY_APP_DATA_DIR: tmpAppData },
          homeDir: tmpAppData,
          importFn: async () => {
            throw new SyntaxError('boom');
          },
        }),
      /boom/
    );

    const fakeEnv = {
      ANTIGRAVITY_LS_ADDRESS: '127.0.0.1:9999',
      ANTIGRAVITY_SIDECAR_WEB_PORT: '1111',
    };
    let seenInsideCtor = null;
    class FakeSidecarApp {
      constructor() {
        seenInsideCtor = { ...fakeEnv };
      }
    }
    const built = await constructSidecarApp({
      SidecarApp: FakeSidecarApp,
      webPort: 0,
      uiToken: 'tok-123',
      env: fakeEnv,
    });
    assert.ok(built instanceof FakeSidecarApp);
    assert.deepEqual(seenInsideCtor, {
      ANTIGRAVITY_LS_ADDRESS: '127.0.0.1:9999',
      ANTIGRAVITY_CSRF_TOKEN: 'sidecar-local',
      ANTIGRAVITY_SIDECAR_WEB_PORT: '0',
      ANTIGRAVITY_SIDECAR_UI_TOKEN: 'tok-123',
    });
    assert.deepEqual(fakeEnv, {
      ANTIGRAVITY_LS_ADDRESS: '127.0.0.1:9999',
      ANTIGRAVITY_SIDECAR_WEB_PORT: '1111',
    });

    class ThrowingSidecarApp {
      constructor() {
        throw new Error('ctor failed');
      }
    }
    await assert.rejects(
      () =>
        constructSidecarApp({
          SidecarApp: ThrowingSidecarApp,
          webPort: 8080,
          uiToken: 'tok-err',
          env: fakeEnv,
        }),
      /ctor failed/
    );
    assert.deepEqual(fakeEnv, {
      ANTIGRAVITY_LS_ADDRESS: '127.0.0.1:9999',
      ANTIGRAVITY_SIDECAR_WEB_PORT: '1111',
    });
  } finally {
    deleteDirectorySafeSync(tmpAppData);
  }
    },
  },
  {
    name: 'dataDir: resolves app data, own sidecar, and CRB dir without env leakage',
    fn: () => {
  const homeDir = path.join('C:', 'Users', 'tester');
  assert.equal(
    getAntigravityAppDataDir({ env: {}, homeDir }),
    path.join(homeDir, '.gemini', 'antigravity')
  );

  const customApp = path.join(os.tmpdir(), 'custom_agy');
  assert.equal(
    getAntigravityAppDataDir({ env: { ANTIGRAVITY_APP_DATA_DIR: customApp }, homeDir }),
    path.resolve(customApp)
  );

  const ownOverride = path.join(os.tmpdir(), 'own_exe_dir');
  assert.equal(
    resolveOwnSidecarDataDir({
      pluginId: 'serial-monitor',
      sidecarName: 'monitor',
      env: { ANTIGRAVITY_EXECUTABLE_DATA_DIR: ownOverride, ANTIGRAVITY_APP_DATA_DIR: customApp },
      homeDir,
    }),
    path.resolve(ownOverride)
  );

  // resolveCrbDataDir must NEVER read ANTIGRAVITY_EXECUTABLE_DATA_DIR
  assert.equal(
    resolveCrbDataDir({
      env: { ANTIGRAVITY_EXECUTABLE_DATA_DIR: ownOverride, ANTIGRAVITY_APP_DATA_DIR: customApp },
      homeDir,
    }),
    path.join(path.resolve(customApp), 'sidecar_data', 'cached-ram-build', 'manager', 'data')
  );

  const crbOverride = path.join(os.tmpdir(), 'crb_override');
  assert.equal(
    resolveCrbDataDir({
      env: { ANTIGRAVITY_EXECUTABLE_DATA_DIR: ownOverride, CACHED_RAM_BUILD_DATA_DIR: crbOverride },
      homeDir,
    }),
    path.resolve(crbOverride)
  );
    },
  },
  {
    name: 'dataDir: isWindowsReservedName, validateRootSubfolder, and sanitizeCrbUserKey',
    fn: () => {
  assert.equal(isWindowsReservedName('CON'), true);
  assert.equal(isWindowsReservedName('con.txt'), true);
  assert.equal(isWindowsReservedName('NUL'), true);
  assert.equal(isWindowsReservedName('com1'), true);
  assert.equal(isWindowsReservedName('LPT9'), true);
  assert.equal(isWindowsReservedName('console'), false);
  assert.equal(isWindowsReservedName('COM0'), false);

  assert.equal(validateRootSubfolder(null), '');
  assert.equal(validateRootSubfolder(''), '');
  assert.equal(validateRootSubfolder('dev/work'), 'dev\\work');
  assert.equal(validateRootSubfolder('crb_root'), 'crb_root');

  const invalidCases = [
    'builds',
    'Cache',
    'temp/sub',
    'plugins',
    'tests',
    'Tests',
    'tests/sub',
    '.',
    '..',
    '...',
    'a/../b',
    'C:foo',
    '\\\\server\\share',
    '/leading',
    'trailing/',
    'a//b',
    'bad.',
    'CON',
    'a\\NUL.txt',
    'has space',
    'bad*char',
  ];
  for (const bad of invalidCases) {
    assert.throws(() => validateRootSubfolder(bad), `Expected rejection for '${bad}'`);
  }

  assert.equal(sanitizeCrbUserKey('Adam', 'S-1-5-21-123-456-1001'), 'adam_1001');
  assert.equal(sanitizeCrbUserKey('CONTOSO\\John.Doe', 'S-1-5-21-1-2-500'), 'contoso_john.doe_500');
  assert.equal(sanitizeCrbUserKey('CON', 'S-1-5-21-1-1002'), 'u_con_1002');
  assert.equal(sanitizeCrbUserKey('', ''), 'user_0');
  assert.equal(sanitizeCrbUserKey('...', 'invalid'), 'user_0');
    },
  },
  {
    name: 'elevatedClient: exit codes, encodeProvisionerWireArgs, and SSE IPC request',
    fn: async () => {
  assert.deepEqual(ELEVATED_EXIT_CODES, {
    0: 'OK',
    1201: 'CANCELLED',
    1202: 'SESSION_NOT_INTERACTIVE',
    1203: 'SIDECAR_UNAVAILABLE',
    1204: 'RUNNER_UNAVAILABLE',
    1205: 'SHA256_MISMATCH',
    1206: 'INVALID_ARGS',
    1207: 'KILLED',
    1223: 'UAC_CANCELLED',
    1460: 'TIMEOUT_CLICK1',
  });

  assert.deepEqual(
    encodeProvisionerWireArgs({
      Action: 'Mount',
      DriveLetter: 'R',
      ForceDismount: true,
      UninstallDriver: false,
      Label: '-DashStart',
    }),
    ['-Action', 'Mount', '-DriveLetter', 'R', '-ForceDismount=true', '-Label', '-DashStart']
  );

  assert.deepEqual(
    encodeProvisionerWireArgs(['-Action', 'Unmount', '-ForceDismount'], {
      knownSwitches: ['ForceDismount'],
    }),
    ['-Action', 'Unmount', '-ForceDismount=true']
  );

  assert.throws(() => encodeProvisionerWireArgs({ 'Bad-Key': '1' }));
  assert.throws(() => encodeProvisionerWireArgs({ Action: '-Inject:Value' }));

  const tmpBrokerDir = makeTempDir('pc_elev_');
  try {
    const missingClient = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'cached-ram-build',
      fetchImpl: async () => new Response(''),
    });
    assert.throws(() => missingClient.readRuntime(), (err) => err.exitCode === 1203);

    fs.writeFileSync(
      path.join(tmpBrokerDir, 'runtime.json'),
      JSON.stringify({ port: 45123, token: 'tok-xyz', pid: process.pid, protocolVersion: 2 })
    );

    const seenEvents = [];
    let capturedReq = null;
    const mockFetch = async (url, init) => {
      capturedReq = { url, init, body: JSON.parse(init.body) };
      const ssePayload = [
        'event: pending',
        'data: {"state":"AWAITING_CLICK1"}',
        '',
        'event: stdout',
        'data: {"text":"line one\\nline two"}',
        '',
        'event: outcome',
        'data: {"outcome":"COMPLETED","exitCode":0,"message":"done"}',
        '',
      ].join('\n');
      return new Response(ssePayload, {
        status: 200,
        headers: { 'Content-Type': 'text/event-stream' },
      });
    };

    const client = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'cached-ram-build',
      fetchImpl: mockFetch,
    });

    const res = await client.request({
      mode: 'ScriptText',
      script: 'Write-Output "hi"',
      args: ['-Action', 'Mount'],
      workDir: tmpBrokerDir,
      reason: 'Unit test',
      onEvent: (ev, payload) => seenEvents.push([ev, payload]),
    });

    assert.equal(capturedReq.url, 'http://127.0.0.1:45123/ipc/requests');
    assert.equal(capturedReq.init.headers.Authorization, 'Bearer tok-xyz');
    assert.equal(capturedReq.body.protocolVersion, 2);
    assert.equal(capturedReq.body.callerPlugin, 'cached-ram-build');
    assert.equal(Object.hasOwn(capturedReq.body, 'script'), true);
    assert.equal(capturedReq.body.script, 'Write-Output "hi"');
    assert.equal(res.ok, true);
    assert.equal(res.outcome, 'COMPLETED');
    assert.equal(res.exitCode, 0);
    assert.deepEqual(res.stdoutLines, ['line one', 'line two']);
    assert.equal(seenEvents.length, 3);

    // FilePath mode must send protocolVersion: 2 and omit the script property completely
    const filePathClient = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'elevated-exec',
      fetchImpl: mockFetch,
    });
    const fpRes = await filePathClient.request({
      mode: 'FilePath',
      script: 'should-be-omitted',
      args: ['/c', 'echo hi'],
      workDir: tmpBrokerDir,
      reason: 'FilePath unit test',
      targetMeta: { originalPath: 'C:\\Windows\\System32\\cmd.exe', canonicalPath: 'C:\\Windows\\System32\\cmd.exe' },
    });
    assert.equal(capturedReq.body.protocolVersion, 2);
    assert.equal(capturedReq.body.mode, 'FilePath');
    assert.equal(Object.hasOwn(capturedReq.body, 'script'), false);
    assert.equal('script' in capturedReq.body, false);
    assert.equal(fpRes.ok, true);

    // Truncated SSE EOF without outcome/done event must fail closed with 1203 SIDECAR_UNAVAILABLE
    const truncatedClient = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'cached-ram-build',
      fetchImpl: async () =>
        new Response(
          [
            'event: pending',
            'data: {"state":"AWAITING_CLICK1"}',
            '',
            'event: stdout',
            'data: {"text":"partial output"}',
            '',
          ].join('\n'),
          { status: 200, headers: { 'Content-Type': 'text/event-stream' } }
        ),
    });
    const truncRes = await truncatedClient.request({
      mode: 'ScriptText',
      script: 'Write-Output 1',
      workDir: tmpBrokerDir,
      reason: 'Truncated SSE test',
    });
    assert.deepEqual(truncRes, {
      ok: false,
      outcome: 'SIDECAR_UNAVAILABLE',
      exitCode: 1203,
      message: 'IPC SSE stream ended before receiving an outcome event.',
      stdoutLines: ['partial output'],
      stderrLines: [],
    });

    // Non-streaming resp.text() fallback EOF without outcome also fails closed with 1203
    const truncatedTextClient = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'cached-ram-build',
      fetchImpl: async () => ({
        ok: true,
        status: 200,
        body: null,
        text: async () => 'event: stderr\ndata: {"text":"oops"}\n\n',
      }),
    });
    const truncTextRes = await truncatedTextClient.request({
      mode: 'ScriptText',
      script: 'Write-Output 1',
      workDir: tmpBrokerDir,
      reason: 'Truncated SSE text fallback test',
    });
    assert.equal(truncTextRes.ok, false);
    assert.equal(truncTextRes.outcome, 'SIDECAR_UNAVAILABLE');
    assert.equal(truncTextRes.exitCode, 1203);
    assert.deepEqual(truncTextRes.stderrLines, ['oops']);

    // Malformed / empty / non-object outcome or done SSE payloads must fail closed with 1203 SIDECAR_UNAVAILABLE
    for (const badSse of [
      'event: outcome\ndata: {corrupt_json\n\n',
      'event: done\ndata: {bad\n\n',
      'event: outcome\ndata: {}\n\n',
      'event: outcome\ndata: "oops"\n\n',
      'event: outcome\ndata: []\n\n',
      'event: outcome\ndata: {"outcome":"   ","exitCode":null}\n\n',
      'event: outcome\ndata: {"outcome":"COMPLETED","exitCode":"0"}\n\n',
    ]) {
      const badClient = createElevatedIpcClient({
        dataDirResolver: () => tmpBrokerDir,
        callerPlugin: 'cached-ram-build',
        fetchImpl: async () =>
          new Response(badSse, {
            status: 200,
            headers: { 'Content-Type': 'text/event-stream' },
          }),
      });
      const badRes = await badClient.request({
        mode: 'ScriptText',
        script: 'Write-Output 1',
        workDir: tmpBrokerDir,
        reason: 'Malformed outcome SSE test',
      });
      assert.equal(badRes.ok, false, `Expected ok=false for ${JSON.stringify(badSse)}`);
      assert.equal(badRes.outcome, 'SIDECAR_UNAVAILABLE', `Expected SIDECAR_UNAVAILABLE for ${JSON.stringify(badSse)}`);
      assert.equal(badRes.exitCode, 1203, `Expected exitCode=1203 for ${JSON.stringify(badSse)}`);
    }

    // Valid non-COMPLETED outcome without exitCode must never default exitCode to 0
    const failedNoCodeClient = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'cached-ram-build',
      fetchImpl: async () =>
        new Response('event: outcome\ndata: {"outcome":"FAILED","message":"boom"}\n\n', {
          status: 200,
          headers: { 'Content-Type': 'text/event-stream' },
        }),
    });
    const failedNoCodeRes = await failedNoCodeClient.request({
      mode: 'ScriptText',
      script: 'Write-Output 1',
      workDir: tmpBrokerDir,
      reason: 'Non-COMPLETED without exitCode test',
    });
    assert.equal(failedNoCodeRes.ok, false);
    assert.equal(failedNoCodeRes.outcome, 'FAILED');
    assert.notEqual(failedNoCodeRes.exitCode, 0);
    assert.equal(failedNoCodeRes.exitCode, 1203);
    assert.equal(failedNoCodeRes.message, 'boom');
  } finally {
    deleteDirectorySafeSync(tmpBrokerDir);
  }
    },
  },
  {
    name: 'fsSafeDelete: unlinks NTFS junctions without traversing target',
    fn: () => {
  const tmpRoot = makeTempDir('pc_fs_');
  try {
    const targetDir = path.join(tmpRoot, 'target');
    fs.mkdirSync(targetDir);
    const sentinel = path.join(targetDir, 'keep.txt');
    fs.writeFileSync(sentinel, 'untouched');

    const container = path.join(tmpRoot, 'container');
    fs.mkdirSync(container);
    fs.writeFileSync(path.join(container, 'drop.txt'), 'bye');
    const junc = path.join(container, 'junc');

    if (process.platform === 'win32') {
      fs.symlinkSync(targetDir, junc, 'junction');
    } else {
      fs.symlinkSync(targetDir, junc);
    }

    emptyDirectoryReparseSafeSync(container);
    assert.equal(fs.existsSync(container), true);
    assert.equal(fs.readdirSync(container).length, 0);
    assert.equal(fs.readFileSync(sentinel, 'utf8'), 'untouched');

    assert.throws(() => deleteDirectorySafeSync('C:\\'));
    assert.throws(() => deleteDirectorySafeSync(''));
  } finally {
    deleteDirectorySafeSync(tmpRoot);
  }
    },
  },
  {
    name: 'ui/twoClickArm: keyed guard, confirm, onExpire, cancel, and destroy',
    fn: async () => {
  const log = [];
  const ctl = new TwoClickArmController({
    ttlMs: 120,
    guardMs: 40,
    tickIntervalMs: 25,
    onArm: (k, ctx) => log.push(['arm', k, ctx.payload]),
    onConfirm: (k, ctx) => log.push(['confirm', k, ctx.payload]),
    onExpire: (k, ctx) => log.push(['expire', k, ctx.payload]),
    onCancel: (k, ctx) => log.push(['cancel', k, ctx.reason]),
  });

  // Immediate click arms, second click inside guardMs is ignored ('guarded')
  assert.equal(ctl.trigger('k1', { payload: { a: 1 } }), 'armed');
  assert.equal(ctl.isArmed('k1'), true);
  assert.equal(ctl.trigger('k1'), 'guarded');
  assert.equal(ctl.isArmed('k1'), true);

  await new Promise((r) => setTimeout(r, 60));
  assert.equal(ctl.trigger('k1', { payload: { b: 2 } }), 'confirmed');
  assert.equal(ctl.isArmed('k1'), false);

  // Expiry invokes onExpire (ZW Refresh -> Re-scan pattern)
  ctl.arm('scan', { ttlMs: 60, payload: { mode: 'refresh' } });
  await new Promise((r) => setTimeout(r, 95));
  assert.equal(ctl.isArmed('scan'), false);

  // Cancel & destroy
  ctl.arm('reboot', { ttlMs: 500, payload: { bootSerial: 'ABC' } });
  assert.equal(ctl.cancel('reboot', 'esc'), true);
  assert.equal(ctl.cancel('reboot'), false);
  ctl.arm('d1', { ttlMs: 500 });
  ctl.destroy();
  assert.equal(ctl.isArmed('d1'), false);

  assert.deepEqual(log, [
    ['arm', 'k1', { a: 1 }],
    ['confirm', 'k1', { a: 1, b: 2 }],
    ['arm', 'scan', { mode: 'refresh' }],
    ['expire', 'scan', { mode: 'refresh' }],
    ['arm', 'reboot', { bootSerial: 'ABC' }],
    ['cancel', 'reboot', 'esc'],
    ['arm', 'd1', null],
    ['cancel', 'd1', 'destroy'],
  ]);
    },
  },
  {
    name: 'ui/sidecarClient: preserves CRB error attachment, ESP env/ok=false, and ZW signal/malformed JSON',
    fn: async () => {
      const calls = [];
      const sidecarEnv = {
        window: {
          sidecar: {
            fetch: async (url, opts) => {
              calls.push({ via: 'sidecar', url, opts });
              return { ok: true, status: 200, json: async () => ({ ok: true, items: [1] }) };
            },
          },
        },
      };
      const okRes = await apiPost('/api/state', { seq: 1 }, undefined, sidecarEnv);
      assert.deepEqual(okRes, { ok: true, items: [1] });
      assert.equal(calls[0].via, 'sidecar');
      assert.equal(calls[0].opts.method, 'POST');
      assert.equal(calls[0].opts.body, '{"seq":1}');

      const fetchEnv = {
        Headers,
        fetch: async (url, opts) => {
          calls.push({ via: 'fetch', url, opts });
          return { ok: true, status: 200, json: async () => ({ ok: true }) };
        },
      };
      await apiFetch('/api/ping', { method: 'POST', body: '{}' }, fetchEnv);
      assert.equal(calls[1].via, 'fetch');
      assert.equal(calls[1].opts.headers.get('Content-Type'), 'application/json');

      // Signal pass-through both as AbortSignal (CRB/EE) and as { signal } (ZW)
      const ac = new AbortController();
      await apiPostJson('/api/crb', { a: 1 }, ac.signal, fetchEnv);
      assert.equal(calls[2].opts.signal, ac.signal);
      await apiPost('/api/zw', { b: 2 }, { signal: ac.signal }, fetchEnv);
      assert.equal(calls[3].opts.signal, ac.signal);

      // CRB error metadata attachment on !res.ok
      const crbErrEnv = {
        Headers,
        fetch: async () => ({
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Untrusted archive',
            code: 'AIM_TRUST_REQUIRED',
            trust: { status: 'unpinned' },
            resolutionPlan: { options: ['a'] },
            migrationPlan: { mode: 'OnDisk' },
            state: { seq: 9 },
          }),
        }),
      };
      await assert.rejects(
        () => apiPostJson('/api/action', { action: 'install' }, undefined, crbErrEnv),
        (err) =>
          err.message === 'Untrusted archive' &&
          err.httpStatus === 409 &&
          err.code === 'AIM_TRUST_REQUIRED' &&
          err.trust?.status === 'unpinned' &&
          err.resolutionPlan?.options?.[0] === 'a' &&
          err.migrationPlan?.mode === 'OnDisk' &&
          err.state?.seq === 9
      );

      // ESP HTTP 200 with ok: false throws by default, and respects throwOnOkFalse: false
      const okFalseEnv = {
        Headers,
        fetch: async () => ({
          ok: true,
          status: 200,
          json: async () => ({ ok: false, error: 'Port leased', code: 'LEASED' }),
        }),
      };
      await assert.rejects(
        () => apiPost('/api/action', {}, {}, okFalseEnv),
        (err) => err.message === 'Port leased' && err.httpStatus === 200 && err.code === 'LEASED'
      );
      const rawOkFalse = await apiJson(
        '/api/action',
        { method: 'POST', body: '{}', throwOnOkFalse: false },
        okFalseEnv
      );
      assert.deepEqual(rawOkFalse, { ok: false, error: 'Port leased', code: 'LEASED' });

      // Malformed JSON: throws HTTP <status> by default, returns {} on 200 with allowMalformedJson: true
      const badJson200Env = {
        Headers,
        fetch: async () => ({
          ok: true,
          status: 200,
          json: async () => {
            throw new SyntaxError('Unexpected token');
          },
        }),
      };
      await assert.rejects(
        () => apiPostJson('/api/bad', {}, undefined, badJson200Env),
        (err) => err.message === 'HTTP 200' && err.httpStatus === 200
      );
      const zwRecovered = await apiPost('/api/zw-bad', {}, { allowMalformedJson: true }, badJson200Env);
      assert.deepEqual(zwRecovered, {});

      const badJson500Env = {
        Headers,
        fetch: async () => ({
          ok: false,
          status: 502,
          json: async () => {
            throw new SyntaxError('Bad gateway');
          },
        }),
      };
      await assert.rejects(
        () => apiPost('/api/zw-err', {}, { allowMalformedJson: true }, badJson500Env),
        (err) => err.message === 'HTTP 502' && err.httpStatus === 502
      );
    },
  },
  {
    name: 'ui/themeSync: --background hex/rgb parsing, per-document WeakMap probe reuse, and observer return',
    fn: () => {
      function createMockDom({ bgVar = '', probeColor = 'rgb(255, 255, 255)' } = {}) {
        const createdProbes = [];
        const appended = [];
        const observerCalls = [];
        const root = {
          dataset: {},
          appendChild(node) {
            node._parent = root;
            node.isConnected = true;
            appended.push(node);
            return node;
          },
        };
        const doc = {
          documentElement: root,
          createElement(tag) {
            const el = {
              tagName: tag,
              style: { cssText: '' },
              _parent: null,
              isConnected: false,
              remove() {
                this._parent = null;
                this.isConnected = false;
              },
            };
            createdProbes.push(el);
            return el;
          },
        };
        let currentBg = bgVar;
        let currentProbeColor = probeColor;
        class FakeMutationObserver {
          constructor(cb) {
            this.cb = cb;
            this.observed = [];
          }
          observe(target, opts) {
            this.observed.push({ target, opts });
            observerCalls.push(this);
          }
          disconnect() {}
          trigger() {
            this.cb();
          }
        }
        const env = {
          document: doc,
          MutationObserver: FakeMutationObserver,
          getComputedStyle(target) {
            if (target === root) {
              return {
                getPropertyValue(prop) {
                  return prop === '--background' ? currentBg : '';
                },
              };
            }
            return { color: currentProbeColor };
          },
        };
        return {
          doc,
          root,
          env,
          createdProbes,
          appended,
          observerCalls,
          setBg(v) {
            currentBg = v;
          },
          setProbeColor(c) {
            currentProbeColor = c;
          },
        };
      }

      // Direct --background hex parsing avoids probe creation
      const domDirect = createMockDom({ bgVar: '#1b1b1b' });
      assert.equal(syncThemeScheme(domDirect.env), 'dark');
      assert.equal(domDirect.root.dataset.theme, 'dark');
      assert.equal(domDirect.createdProbes.length, 0);

      domDirect.setBg('#fff');
      assert.equal(syncThemeScheme(domDirect.env), 'light');
      assert.equal(domDirect.root.dataset.theme, 'light');
      assert.equal(domDirect.createdProbes.length, 0);

      domDirect.setBg('color(srgb 0.1 0.1 0.1)');
      assert.equal(syncThemeScheme(domDirect.env), 'dark');

      // Probe fallback reuses probe per document and isolates across documents via WeakMap
      const domA = createMockDom({ bgVar: '', probeColor: 'rgb(20, 20, 20)' });
      const domB = createMockDom({ bgVar: '', probeColor: 'rgb(250, 250, 250)' });
      const obsA = observeThemeScheme(domA.env);
      assert.ok(obsA);
      assert.equal(initThemeSync, observeThemeScheme);
      assert.equal(domA.root.dataset.theme, 'dark');
      assert.equal(domA.createdProbes.length, 1);

      domA.setProbeColor('rgb(245, 245, 245)');
      obsA.trigger();
      assert.equal(domA.root.dataset.theme, 'light');
      assert.equal(domA.createdProbes.length, 1, 'probe reused on same document');

      const obsB = observeThemeScheme(domB.env);
      assert.ok(obsB);
      assert.equal(domB.root.dataset.theme, 'light');
      assert.equal(domB.createdProbes.length, 1, 'separate probe created for second document');
      assert.notEqual(domA.createdProbes[0], domB.createdProbes[0]);

      // Detached probe is recreated cleanly
      domA.createdProbes[0].remove();
      syncThemeScheme(domA.env);
      assert.equal(domA.createdProbes.length, 2);

      // Missing MutationObserver returns null gracefully
      assert.equal(observeThemeScheme({ document: domA.doc, getComputedStyle: domA.env.getComputedStyle }), null);
    },
  },
  {
    name: 'orderGuard: resolveTestOrder validates modes, seeds, and standalone env fallback',
    fn: () => {
      const def = resolveTestOrder({});
      assert.equal(def.mode, 'shuffle');
      assert.ok(Number.isSafeInteger(def.seed) && def.seed >= 1 && def.seed <= 2147483647);

      assert.deepEqual(
        resolveTestOrder({ AGY_TEST_ORDER: 'REVERSE', AGY_TEST_SEED: '4242' }),
        { mode: 'reverse', seed: 4242 }
      );
      assert.deepEqual(
        resolveTestOrder({ AGY_TEST_ORDER: 'canonical', AGY_TEST_SEED: '2147483647' }),
        { mode: 'canonical', seed: 2147483647 }
      );

      for (const badEnv of [
        { AGY_TEST_ORDER: 'bogus', AGY_TEST_SEED: '1' },
        { AGY_TEST_ORDER: 'shuffle', AGY_TEST_SEED: '0' },
        { AGY_TEST_ORDER: 'shuffle', AGY_TEST_SEED: '-7' },
        { AGY_TEST_ORDER: 'shuffle', AGY_TEST_SEED: '2147483648' },
        { AGY_TEST_ORDER: 'shuffle', AGY_TEST_SEED: 'abc' },
      ]) {
        assert.throws(() => resolveTestOrder(badEnv));
      }

      const savedOrder = process.env.AGY_TEST_ORDER;
      const savedSeed = process.env.AGY_TEST_SEED;
      try {
        delete process.env.AGY_TEST_ORDER;
        delete process.env.AGY_TEST_SEED;
        const standalone = resolveTestOrder();
        assert.equal(process.env.AGY_TEST_ORDER, standalone.mode);
        assert.equal(process.env.AGY_TEST_SEED, String(standalone.seed));
      } finally {
        if (savedOrder === undefined) delete process.env.AGY_TEST_ORDER;
        else process.env.AGY_TEST_ORDER = savedOrder;
        if (savedSeed === undefined) delete process.env.AGY_TEST_SEED;
        else process.env.AGY_TEST_SEED = savedSeed;
      }
    },
  },
  {
    name: 'orderGuard: orderItems deterministic shuffle, reverse, canonical, and salt separation',
    fn: () => {
      const items = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l'];
      const canon = orderItems(items, { mode: 'canonical', seed: 99, salt: 's1' });
      assert.deepEqual(canon, items);
      assert.notEqual(canon, items);

      const rev = orderItems(items, { mode: 'reverse', seed: 99, salt: 's1' });
      assert.deepEqual(rev, [...items].reverse());
      assert.deepEqual(items, ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l']);

      const s1a = orderItems(items, { mode: 'shuffle', seed: 123456, salt: 'alpha' });
      const s1b = orderItems(items, { mode: 'shuffle', seed: 123456, salt: 'alpha' });
      const s2 = orderItems(items, { mode: 'shuffle', seed: 654321, salt: 'alpha' });
      const sDiffSalt = orderItems(items, { mode: 'shuffle', seed: 123456, salt: 'beta' });

      assert.deepEqual(s1a, s1b);
      assert.deepEqual([...s1a].sort(), [...items].sort());
      assert.notDeepEqual(s1a, s2);
      assert.notDeepEqual(s1a, sDiffSalt);
    },
  },
  {
    name: 'orderGuard: registerOrderedTests and runOrderedSubtests forward options cleanly',
    fn: async (t) => {
      const recorded = [];
      const mockTestFn = (name, optsOrFn, maybeFn) => {
        if (typeof optsOrFn === 'function') {
          recorded.push({ name, opts: null, fn: optsOrFn });
        } else {
          recorded.push({ name, opts: optsOrFn, fn: maybeFn });
        }
      };
      const fnA = () => 'a';
      const fnB = () => 'b';
      const fnC = () => 'c';
      registerOrderedTests(
        mockTestFn,
        [
          { name: 'case-a', skip: true, fn: fnA },
          { name: 'case-b', options: { timeout: 2500 }, fn: fnB },
          { name: 'case-c', fn: fnC },
        ],
        { mode: 'reverse', seed: 77, salt: 'reg' }
      );
      assert.deepEqual(
        recorded.map((r) => [r.name, r.opts]),
        [
          ['case-c', null],
          ['case-b', { timeout: 2500 }],
          ['case-a', { skip: true }],
        ]
      );
      assert.equal(recorded[0].fn(), 'c');

      const seenSubtests = [];
      await runOrderedSubtests(
        t,
        [
          { name: 'sub-1', fn: () => seenSubtests.push('sub-1') },
          { name: 'sub-2', skip: 'intentional skip check', fn: () => seenSubtests.push('sub-2') },
          { name: 'sub-3', fn: () => seenSubtests.push('sub-3') },
        ],
        { mode: 'reverse', seed: 77, salt: 'sub' }
      );
      assert.deepEqual(seenSubtests, ['sub-3', 'sub-1']);
    },
  },
  {
    name: 'classicUiBundle: bundles multi-file ESM DAG, executes via node:vm, and supports exposeGlobal',
    fn: async () => {
      const tmpRoot = makeTempDir('pc_bundle_dag_');
      try {
        const sharedUiDir = path.join(tmpRoot, 'shared', 'ui');
        const sidecarDir = path.join(tmpRoot, 'sidecar');
        const sidecarUiDir = path.join(sidecarDir, 'ui');
        fs.mkdirSync(sharedUiDir, { recursive: true });
        fs.mkdirSync(sidecarUiDir, { recursive: true });

        fs.writeFileSync(
          path.join(sharedUiDir, 'sharedUtil.js'),
          [
            "export const SHARED_TAG = 'shared-v1';",
            'export async function asyncTag(prefix) {',
            '  return `${prefix}:${SHARED_TAG}`;',
            '}',
            'export class Counter {',
            '  constructor(start = 0) { this.n = start; }',
            '  inc() { this.n += 1; return this.n; }',
            '}',
            '',
          ].join('\n'),
          'utf8'
        );

        fs.writeFileSync(
          path.join(sidecarUiDir, 'side.js'),
          [
            'globalThis.__sideEffectCount = (globalThis.__sideEffectCount || 0) + 1;',
            'export const SIDE_FLAG = true;',
            '',
          ].join('\n'),
          'utf8'
        );

        fs.writeFileSync(
          path.join(sidecarUiDir, 'reexport.js'),
          [
            "import './side.js';",
            "export { SHARED_TAG as RENAMED_TAG, Counter } from '../../shared/ui/sharedUtil.js';",
            'export const SINGLE = 10, MULTI = 20;',
            'export const { a: objA, b = 99, ...objRest } = { a: 1, c: 3, d: 4 };',
            'export const [arrFirst, , arrThird = 30, ...arrRest] = [7, 8, undefined, 9, 10];',
            'function localOnly(x) { return x * 2; }',
            'const secret = 42;',
            'export { localOnly, secret as exportedSecret, };',
            '',
          ].join('\n'),
          'utf8'
        );

        const entryPath = path.join(sidecarDir, 'app.js');
        fs.writeFileSync(
          entryPath,
          [
            "import './ui/side.js';",
            'import {',
            '  RENAMED_TAG,',
            '  Counter as RenamedCounter,',
            '  SINGLE,',
            '  MULTI,',
            '  objA,',
            '  b,',
            '  objRest,',
            '  arrFirst,',
            '  arrThird,',
            '  arrRest,',
            '  localOnly,',
            '  exportedSecret,',
            "} from './ui/reexport.js';",
            "import { asyncTag } from '../shared/ui/sharedUtil.js';",
            'export function getSummary() {',
            '  const c = new RenamedCounter(5);',
            '  return {',
            '    tag: RENAMED_TAG,',
            '    count: c.inc(),',
            '    sum: SINGLE + MULTI,',
            '    objA, b, objRest,',
            '    arrFirst, arrThird, arrRest,',
            '    doubled: localOnly(exportedSecret),',
            '  };',
            '}',
            'export async function getAsyncSummary() {',
            '  return await asyncTag(RENAMED_TAG);',
            '}',
            'export const APP_READY = true;',
            '',
          ].join('\n'),
          'utf8'
        );

        const bundle = buildClassicUiBundle({
          entryPath,
          allowedRoots: [sidecarDir, sharedUiDir],
          exposeGlobal: '__TEST_APP__',
          banner: '/* classic-banner */',
        });

        assert.ok(bundle.code.startsWith('/* classic-banner */'));
        assert.match(bundle.hash, /^[0-9a-f]{12}$/);
        assert.equal(bundle.files.length, 4);
        assert.ok(typeof bundle.maxMtimeMs === 'number' && bundle.maxMtimeMs > 0);

        const ctx = vm.createContext({ console });
        new vm.Script(bundle.code).runInContext(ctx);
        assert.equal(ctx.__sideEffectCount, 1);
        assert.equal(ctx.__TEST_APP__.APP_READY, true);
        assert.deepEqual(JSON.parse(JSON.stringify(ctx.__TEST_APP__.getSummary())), {
          tag: 'shared-v1',
          count: 6,
          sum: 30,
          objA: 1,
          b: 99,
          objRest: { c: 3, d: 4 },
          arrFirst: 7,
          arrThird: 30,
          arrRest: [9, 10],
          doubled: 84,
        });
        assert.equal(await ctx.__TEST_APP__.getAsyncSummary(), 'shared-v1:shared-v1');

        const noGlobalBundle = buildClassicUiBundle({
          entryPath,
          allowedRoots: [sidecarDir, sharedUiDir],
        });
        const cleanCtx = vm.createContext({ console });
        new vm.Script(noGlobalBundle.code).runInContext(cleanCtx);
        assert.equal(cleanCtx.__TEST_APP__, undefined);
        assert.equal(cleanCtx.__sideEffectCount, 1);

        for (const badGlobal of ['', '123bad', 'bad-name', 42, {}]) {
          assert.throws(
            () => buildClassicUiBundle({ entryPath, allowedRoots: [sidecarDir, sharedUiDir], exposeGlobal: badGlobal }),
            TypeError
          );
        }
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'classicUiBundle: lexical scanner preserves comments, strings, nested templates, and regex/division',
    fn: () => {
      const tmpRoot = makeTempDir('pc_bundle_lex_');
      try {
        const entryPath = path.join(tmpRoot, 'lex.js');
        fs.writeFileSync(
          entryPath,
          [
            "// import { nope } from './nope.js'; export default 1;",
            "/* export * from './nope.js'; import.meta.url */",
            'const s1 = \'export default "str1"\';',
            'const s2 = "import { bad } from \'./missing.js\'";',
            'const tpl = `prefix ${ { a: "export default", b: `inner ${"import(\'x\')"}` }.a } suffix`;',
            'const re1 = /import\\s+x[/]y/g;',
            'const re2 = /[export/default]/i;',
            'const divVal = (20 / 4) / 2;',
            'function checkDivAfterRegex(x) {',
            "  return x / 2 + (/export\\s+\\*/.test('export *') ? 1 : 0);",
            '}',
            'export const LEX_RESULT = {',
            '  s1, s2, tpl,',
            '  re1Ok: re1.test("import x/y"),',
            '  re2Ok: re2.test("d"),',
            '  divVal,',
            '  check: checkDivAfterRegex(10),',
            '};',
            '',
          ].join('\n'),
          'utf8'
        );

        const bundle = buildClassicUiBundle({
          entryPath,
          allowedRoots: [tmpRoot],
          exposeGlobal: '__LEX__',
        });
        const ctx = vm.createContext({});
        new vm.Script(bundle.code).runInContext(ctx);
        assert.deepEqual(JSON.parse(JSON.stringify(ctx.__LEX__.LEX_RESULT)), {
          s1: 'export default "str1"',
          s2: "import { bad } from './missing.js'",
          tpl: 'prefix export default suffix',
          re1Ok: true,
          re2Ok: true,
          divVal: 2.5,
          check: 6,
        });
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'classicUiBundle: createClassicUiBundleServer caches, rebuilds on transitive mtime change, and deduplicates case',
    fn: () => {
      const tmpRoot = makeTempDir('pc_bundle_srv_');
      try {
        const depPath = path.join(tmpRoot, 'dep.js');
        const midPath = path.join(tmpRoot, 'mid.js');
        const entryPath = path.join(tmpRoot, 'app.js');

        fs.writeFileSync(depPath, 'globalThis.__depInit = (globalThis.__depInit || 0) + 1;\nexport const VAL = 1;\n', 'utf8');
        fs.writeFileSync(
          midPath,
          process.platform === 'win32'
            ? "import { VAL as V2 } from './Dep.js';\nexport const MID = V2 + 10;\n"
            : "import { VAL as V2 } from './dep.js';\nexport const MID = V2 + 10;\n",
          'utf8'
        );
        fs.writeFileSync(
          entryPath,
          "import { VAL } from './dep.js';\nimport { MID } from './mid.js';\nexport const OUT = VAL + MID;\n",
          'utf8'
        );

        const server = createClassicUiBundleServer({
          entryPath,
          allowedRoots: [tmpRoot],
          exposeGlobal: '__SRV__',
          watchMtimes: true,
        });
        const b1 = server.getBundle();
        assert.equal(server.getVersion(), b1.hash);
        assert.equal(server.getBundle(), b1);
        assert.equal(b1.files.length, 3, 'dep.js must not be bundled twice');

        const ctx1 = vm.createContext({});
        new vm.Script(b1.code).runInContext(ctx1);
        assert.equal(ctx1.__depInit, 1);
        assert.equal(ctx1.__SRV__.OUT, 12);

        const staticServer = createClassicUiBundleServer({
          entryPath,
          allowedRoots: [tmpRoot],
          exposeGlobal: '__SRV_STATIC__',
          watchMtimes: false,
        });
        const sb1 = staticServer.getBundle();

        // Update transitive dependency and advance mtime deterministically
        fs.writeFileSync(depPath, 'globalThis.__depInit = (globalThis.__depInit || 0) + 1;\nexport const VAL = 100;\n', 'utf8');
        const bumpedTime = new Date(Date.now() + 10_000);
        fs.utimesSync(depPath, bumpedTime, bumpedTime);

        const b2 = server.getBundle();
        assert.notEqual(b2, b1);
        assert.notEqual(b2.hash, b1.hash);
        assert.equal(server.getVersion(), b2.hash);
        const ctx2 = vm.createContext({});
        new vm.Script(b2.code).runInContext(ctx2);
        assert.equal(ctx2.__SRV__.OUT, 210);

        // watchMtimes: false keeps returning cached bundle
        assert.equal(staticServer.getBundle(), sb1);
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'classicUiBundle: fails closed on unsupported syntax, cycles, bad specifiers, and root traversal',
    fn: () => {
      const tmpRoot = makeTempDir('pc_bundle_err_');
      try {
        const rootDir = path.join(tmpRoot, 'allowed');
        const outsideDir = path.join(tmpRoot, 'outside');
        fs.mkdirSync(rootDir, { recursive: true });
        fs.mkdirSync(outsideDir, { recursive: true });
        fs.writeFileSync(path.join(rootDir, 'dep.js'), 'export const a = 1;\n', 'utf8');
        fs.writeFileSync(path.join(outsideDir, 'secret.js'), 'export const s = 1;\n', 'utf8');

        const badCases = [
          { label: 'export default', code: 'export default 1;\n' },
          { label: 'export *', code: "export * from './dep.js';\n" },
          { label: 'export let', code: 'export let x = 1;\n' },
          { label: 'export var', code: 'export var y = 2;\n' },
          { label: 'import * as', code: "import * as ns from './dep.js';\n" },
          { label: 'default import', code: "import Def from './dep.js';\n" },
          { label: 'default + named import', code: "import Def, { a } from './dep.js';\n" },
          { label: 'dynamic import()', code: "export function load() { return import('./dep.js'); }\n", pattern: /dynamic import/i },
          { label: 'dynamic import() before ASI block', code: 'export function f() { import("./dep.js")\n{ return 1; } }\n', pattern: /dynamic import/i },
          { label: 'import.meta', code: 'export const u = import.meta.url;\n' },
          { label: 'bare specifier', code: "import { x } from 'lodash';\n" },
          { label: 'https specifier', code: "import { x } from 'https://example.com/x.js';\n" },
          { label: 'absolute specifier', code: "import { x } from '/abs.js';\n" },
          { label: 'missing target', code: "import { x } from './missing.js';\n" },
          { label: 'outside allowedRoots', code: "import { s } from '../outside/secret.js';\n" },
        ];

        for (const c of badCases) {
          const badEntry = path.join(rootDir, 'bad_entry.js');
          fs.writeFileSync(badEntry, c.code, 'utf8');
          assert.throws(
            () => buildClassicUiBundle({ entryPath: badEntry, allowedRoots: [rootDir] }),
            c.pattern || Error,
            `Expected failure for ${c.label}`
          );
        }

        // Circular import
        const cycA = path.join(rootDir, 'cycA.js');
        const cycB = path.join(rootDir, 'cycB.js');
        fs.writeFileSync(cycA, "import { b } from './cycB.js';\nexport const a = b + 1;\n", 'utf8');
        fs.writeFileSync(cycB, "import { a } from './cycA.js';\nexport const b = a + 1;\n", 'utf8');
        assert.throws(
          () => buildClassicUiBundle({ entryPath: cycA, allowedRoots: [rootDir] }),
          /cycA\.js.*cycB\.js|circular/i
        );

        // Invalid allowedRoots & entry outside allowedRoots
        assert.throws(() => buildClassicUiBundle({ entryPath: path.join(rootDir, 'dep.js'), allowedRoots: [] }));
        assert.throws(() => buildClassicUiBundle({ entryPath: path.join(rootDir, 'dep.js'), allowedRoots: [path.join(tmpRoot, 'nope')] }));
        assert.throws(() => buildClassicUiBundle({ entryPath: path.join(outsideDir, 'secret.js'), allowedRoots: [rootDir] }));
        assert.throws(() => buildClassicUiBundle({ entryPath: path.join(rootDir, 'nonexistent.js'), allowedRoots: [rootDir] }));
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'classicUiBundle: regression checks for destructured defaults, ASI tagged templates, and method import()',
    fn: () => {
      const tmpRoot = makeTempDir('pc_bundle_reg_');
      try {
        const modSimple = path.join(tmpRoot, 'simple.js');
        const modNested = path.join(tmpRoot, 'nested.js');
        const modTagged = path.join(tmpRoot, 'tagged.js');

        fs.writeFileSync(
          modSimple,
          'export const { a = 1 } = {};\nexport const [x = [1, 2], y = { m: 3 }] = [];\n',
          'utf8'
        );

        fs.writeFileSync(
          modNested,
          [
            'const obj = { c: [9], extra: 7 };',
            'export const { a = { k: 1 }, b = [2, 3], c: [d, e = 1], ...rest } = obj',
            'export const [x = [1, 2], y = { m: 3 }] = []',
            'const helper = { import(v) { return v + 1; } };',
            'export const methodVal = helper.import(41);',
            '',
          ].join('\n'),
          'utf8'
        );

        fs.writeFileSync(
          modTagged,
          [
            'function tag(s) { return s[0]; }',
            'export const a = tag',
            '`hello`, b = 2;',
            '',
          ].join('\n'),
          'utf8'
        );

        const cases = [
          {
            entry: modSimple,
            globalName: '__REG_SIMPLE__',
            check: (exp) => {
              assert.equal(exp.a, 1);
              assert.deepEqual(JSON.parse(JSON.stringify({ x: exp.x, y: exp.y })), {
                x: [1, 2],
                y: { m: 3 },
              });
            },
          },
          {
            entry: modNested,
            globalName: '__REG_NESTED__',
            check: (exp) => {
              assert.deepEqual(JSON.parse(JSON.stringify({
                a: exp.a,
                b: exp.b,
                d: exp.d,
                e: exp.e,
                rest: exp.rest,
                x: exp.x,
                y: exp.y,
                methodVal: exp.methodVal,
              })), {
                a: { k: 1 },
                b: [2, 3],
                d: 9,
                e: 1,
                rest: { extra: 7 },
                x: [1, 2],
                y: { m: 3 },
                methodVal: 42,
              });
            },
          },
          {
            entry: modTagged,
            globalName: '__REG_TAGGED__',
            check: (exp) => {
              assert.equal(exp.a, 'hello');
              assert.equal(exp.b, 2);
            },
          },
        ];

        for (const c of cases) {
          const bundle = buildClassicUiBundle({
            entryPath: c.entry,
            allowedRoots: [tmpRoot],
            exposeGlobal: c.globalName,
          });
          const ctx = vm.createContext({});
          new vm.Script(bundle.code).runInContext(ctx);
          c.check(ctx[c.globalName]);
        }
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'sidecarBootstrap: readSidecarVersion and injectSidecarVersion handle primary, fallback, escaping, and $&',
    fn: () => {
      const tmpRoot = makeTempDir('pc_ver_');
      try {
        const pluginDir = path.join(tmpRoot, 'plugin');
        const webRoot = path.join(pluginDir, 'sidecars', 'demo');
        fs.mkdirSync(webRoot, { recursive: true });

        // Both missing -> ''
        assert.equal(readSidecarVersion(webRoot), '');
        assert.equal(readSidecarVersion(''), '');

        // Fallback to ../../plugin.json when package.json is absent
        const pluginJsonPath = path.join(pluginDir, 'plugin.json');
        fs.writeFileSync(pluginJsonPath, JSON.stringify({ version: '2.0.0' }), 'utf8');
        assert.equal(readSidecarVersion(webRoot), 'v2.0.0');

        // Primary package.json overrides plugin.json, trims leading v/V and whitespace, preserves pre-release
        const pkgJsonPath = path.join(webRoot, 'package.json');
        fs.writeFileSync(pkgJsonPath, JSON.stringify({ version: '  V3.1.4-beta.1  ' }), 'utf8');
        assert.equal(readSidecarVersion(webRoot), 'v3.1.4-beta.1');

        // Regression: BOM UTF-8 JSON and SemVer with both prerelease and build metadata
        fs.writeFileSync(
          pkgJsonPath,
          Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from(JSON.stringify({ version: 'v1.2.3-rc.1+build.4' }), 'utf8')])
        );
        assert.equal(readSidecarVersion(webRoot), 'v1.2.3-rc.1+build.4');

        // Malformed or invalid package.json falls back to plugin.json
        for (const badPkg of ['{bad-json', JSON.stringify({ version: '3.1' }), JSON.stringify({ version: 123 })]) {
          fs.writeFileSync(pkgJsonPath, badPkg, 'utf8');
          assert.equal(readSidecarVersion(webRoot), 'v2.0.0');
        }

        // Malformed/invalid plugin.json + invalid package.json -> ''
        for (const badPlugin of ['{bad', JSON.stringify({}), JSON.stringify({ version: 'latest' })]) {
          fs.writeFileSync(pluginJsonPath, badPlugin, 'utf8');
          assert.equal(readSidecarVersion(webRoot), '');
        }

        // injectSidecarVersion: basic, empty, HTML escaping, and $& / $$ replacement safety
        const tpl = '<span id="panel-version"><!--SIDECAR_VERSION--></span>';
        assert.equal(injectSidecarVersion(tpl, 'v2.0.0'), '<span id="panel-version">v2.0.0</span>');
        assert.equal(injectSidecarVersion(tpl, ''), '<span id="panel-version"></span>');
        assert.equal(injectSidecarVersion(tpl, null), '<span id="panel-version"></span>');
        assert.equal(
          injectSidecarVersion(tpl, 'v1.0.0<script>"&\'</script>'),
          '<span id="panel-version">v1.0.0&lt;script&gt;&quot;&amp;&#39;&lt;/script&gt;</span>'
        );
        assert.equal(
          injectSidecarVersion(tpl, 'v1.0.0-$&-$$'),
          '<span id="panel-version">v1.0.0-$&amp;-$$</span>'
        );
        assert.equal(
          injectSidecarVersion(tpl, 'v1.0.0-$$-$1'),
          '<span id="panel-version">v1.0.0-$$-$1</span>'
        );
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'elevatedClient: REQUIRED_ELEVATED_PROTOCOL_VERSION === 2 enforces runtime.json protocol before fetchImpl',
    fn: async () => {
      assert.equal(REQUIRED_ELEVATED_PROTOCOL_VERSION, 2);

      const tmpBrokerDir = makeTempDir('pc_elev_proto_');
      try {
        let fetchCalls = 0;
        const mockFetch = async () => {
          fetchCalls += 1;
          return new Response(
            'event: outcome\ndata: {"outcome":"COMPLETED","exitCode":0,"message":"ok"}\n\n',
            { status: 200, headers: { 'Content-Type': 'text/event-stream' } }
          );
        };

        const client = createElevatedIpcClient({
          dataDirResolver: () => tmpBrokerDir,
          callerPlugin: 'cached-ram-build',
          fetchImpl: mockFetch,
        });

        const runtimePath = path.join(tmpBrokerDir, 'runtime.json');

        // Valid protocolVersion: 2 with version string
        fs.writeFileSync(
          runtimePath,
          JSON.stringify({ port: 45123, token: 'tok-v2', pid: process.pid, protocolVersion: 2, version: '2.0.0' })
        );
        const rtWithVer = client.readRuntime();
        assert.equal(rtWithVer.protocolVersion, 2);
        assert.equal(rtWithVer.version, '2.0.0');
        const okRes = await client.request({
          mode: 'ScriptText',
          script: 'Write-Output 1',
          workDir: tmpBrokerDir,
          reason: 'v2 pass',
        });
        assert.equal(okRes.ok, true);
        assert.equal(fetchCalls, 1);

        // Valid protocolVersion: 2 without version string returns version: null
        fs.writeFileSync(
          runtimePath,
          JSON.stringify({ port: 45123, token: 'tok-v2', pid: process.pid, protocolVersion: 2 })
        );
        const rtNoVer = client.readRuntime();
        assert.equal(rtNoVer.protocolVersion, 2);
        assert.equal(rtNoVer.version, null);

        // Unsupported / malformed protocolVersion fails fast BEFORE fetchImpl is invoked
        fetchCalls = 0;
        const badCases = [
          { label: 'omitted', rt: { port: 45123, token: 'tok', pid: process.pid }, expectedDetected: 1, msgRe: /older/i },
          { label: 'null', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: null }, expectedDetected: 1, msgRe: /older/i },
          { label: 'v1', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: 1 }, expectedDetected: 1, msgRe: /older/i },
          { label: 'v3', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: 3 }, expectedDetected: 3, msgRe: /newer/i },
          { label: 'zero', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: 0 }, expectedDetected: null, msgRe: /protocol/i },
          { label: 'negative', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: -1 }, expectedDetected: null, msgRe: /protocol/i },
          { label: 'string "2"', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: '2' }, expectedDetected: null, msgRe: /protocol/i },
          { label: 'float 1.5', rt: { port: 45123, token: 'tok', pid: process.pid, protocolVersion: 1.5 }, expectedDetected: null, msgRe: /protocol/i },
        ];

        for (const c of badCases) {
          fs.writeFileSync(runtimePath, JSON.stringify(c.rt));
          const checkErr = (err) => {
            assert.equal(err.code, 'ELEVATED_PROTOCOL_UNSUPPORTED', `${c.label}: code`);
            assert.equal(err.exitCode, 1203, `${c.label}: exitCode`);
            assert.equal(err.detectedProtocolVersion, c.expectedDetected, `${c.label}: detectedProtocolVersion`);
            assert.equal(err.requiredProtocolVersion, 2, `${c.label}: requiredProtocolVersion`);
            assert.match(err.message, c.msgRe, `${c.label}: message`);
            return true;
          };
          assert.throws(() => client.readRuntime(), checkErr);
          await assert.rejects(
            () => client.request({
              mode: 'ScriptText',
              script: 'Write-Output 1',
              workDir: tmpBrokerDir,
              reason: `fail ${c.label}`,
            }),
            checkErr
          );
          assert.equal(fetchCalls, 0, `${c.label}: fetchImpl must not be called`);
        }
      } finally {
        deleteDirectorySafeSync(tmpBrokerDir);
      }
    },
  },
];

registerOrderedTests(test, jsUnitCases, { salt: 'Test-PluginCommonJs' });
