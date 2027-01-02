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
  registerClassicUiRoutes,
  registerShutdownHandlers,
} from '../js/sidecarBootstrap.mjs';
import {
  getAntigravityAppDataDir,
  getCachedUserSid,
  hardenDataDirAcls,
  isForeignSidecarDataDir,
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
  encodePowerShellWireArgs,
  inspectElevatedRuntime,
} from '../js/elevatedClient.mjs';
import {
  writeFileAtomicAsync,
  writeFileAtomicSync,
  writeJsonAtomicSync,
} from '../js/fsAtomic.mjs';
import {
  deleteDirectorySafe,
  deleteDirectorySafeSync,
  emptyDirectoryReparseSafe,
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
  apiPostJson,
} from '../ui/sidecarClient.js';
import {
  observeThemeScheme,
  syncThemeScheme,
} from '../ui/themeSync.js';
import {
  TwoClickArmController,
  createTwoClickButtonManager,
  getArmStyleVars,
} from '../ui/twoClickArm.js';
import { createToastController } from '../ui/toast.js';
import {
  createDocumentWindowMock,
  makeClassList,
  makeElement,
} from '../test/domSandbox.mjs';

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
      pluginId: 'sample-plugin',
      sidecarName: 'monitor',
      env: { ANTIGRAVITY_EXECUTABLE_DATA_DIR: ownOverride, ANTIGRAVITY_APP_DATA_DIR: customApp },
      homeDir,
    }),
    path.resolve(ownOverride)
  );

  // Foreign sidecar_data/<other-plugin> must be ignored, while own sidecar_data/<pluginId> is honored
  const ownSidecarOverride = path.join(customApp, 'sidecar_data', 'Sample-Plugin', 'monitor', 'data');
  const foreignSidecarOverride = path.join(customApp, 'sidecar_data', 'other-plugin', 'broker', 'data');
  assert.equal(isForeignSidecarDataDir(ownSidecarOverride, 'sample-plugin'), false);
  assert.equal(isForeignSidecarDataDir(foreignSidecarOverride, 'sample-plugin'), true);
  assert.equal(isForeignSidecarDataDir(ownOverride, 'sample-plugin'), false);
  assert.equal(isForeignSidecarDataDir('', 'sample-plugin'), false);
  assert.equal(isForeignSidecarDataDir(null, 'sample-plugin'), false);
  assert.equal(isForeignSidecarDataDir(foreignSidecarOverride, ''), false);
  assert.equal(
    resolveOwnSidecarDataDir({
      pluginId: 'sample-plugin',
      sidecarName: 'monitor',
      env: { ANTIGRAVITY_EXECUTABLE_DATA_DIR: ownSidecarOverride, ANTIGRAVITY_APP_DATA_DIR: customApp },
      homeDir,
    }),
    path.resolve(ownSidecarOverride)
  );
  assert.equal(
    resolveOwnSidecarDataDir({
      pluginId: 'sample-plugin',
      sidecarName: 'monitor',
      env: { ANTIGRAVITY_EXECUTABLE_DATA_DIR: foreignSidecarOverride, ANTIGRAVITY_APP_DATA_DIR: customApp },
      homeDir,
    }),
    path.join(path.resolve(customApp), 'sidecar_data', 'sample-plugin', 'monitor', 'data')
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
    name: 'elevatedClient: exit codes, encodePowerShellWireArgs, and SSE IPC request',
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
    encodePowerShellWireArgs({
      Action: 'Mount',
      DriveLetter: 'R',
      ForceDismount: true,
      UninstallDriver: false,
      Label: '-DashStart',
    }),
    ['-Action', 'Mount', '-DriveLetter', 'R', '-ForceDismount=true', '-Label', '-DashStart']
  );

  assert.deepEqual(
    encodePowerShellWireArgs(['-Action', 'Unmount', '-ForceDismount'], {
      knownSwitches: ['ForceDismount'],
    }),
    ['-Action', 'Unmount', '-ForceDismount=true']
  );

  assert.throws(() => encodePowerShellWireArgs({ 'Bad-Key': '1' }));
  assert.throws(() => encodePowerShellWireArgs({ Action: '-Inject:Value' }));

  const tmpBrokerDir = makeTempDir('pc_elev_');
  try {
    const missingClient = createElevatedIpcClient({
      dataDirResolver: () => tmpBrokerDir,
      callerPlugin: 'sample-plugin',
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
      callerPlugin: 'sample-plugin',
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
    assert.equal(capturedReq.body.callerPlugin, 'sample-plugin');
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
      callerPlugin: 'sample-plugin',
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
      callerPlugin: 'sample-plugin',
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
      callerPlugin: 'sample-plugin',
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
        callerPlugin: 'sample-plugin',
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
      callerPlugin: 'sample-plugin',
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
    name: 'fsSafeDelete: unlinks NTFS junctions, file symlinks, async API, unsafe paths, and emptyDirectoryReparseSafeSync options',
    fn: async (t) => {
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

    // File symlink inside subDir (skipped cleanly on non-elevated Windows without symlink privilege)
    const targetFile = path.join(tmpRoot, 'target.txt');
    fs.writeFileSync(targetFile, 'original-content', 'utf8');
    const subDir = path.join(tmpRoot, 'sub_with_file_link');
    fs.mkdirSync(subDir);
    const fileLink = path.join(subDir, 'file-link.txt');
    let fileSymlinkCreated = false;
    try {
      fs.symlinkSync(targetFile, fileLink, 'file');
      fileSymlinkCreated = true;
    } catch (err) {
      if (err?.code !== 'EPERM' && err?.code !== 'EACCES') {
        throw err;
      }
    }
    if (fileSymlinkCreated) {
      assert.equal(deleteDirectorySafeSync(subDir), true);
      assert.equal(fs.existsSync(subDir), false);
      assert.equal(fs.existsSync(targetFile), true);
      assert.equal(fs.readFileSync(targetFile, 'utf8'), 'original-content');
      assert.equal(deleteDirectorySafeSync(path.join(subDir, 'missing-link')), false);
    } else {
      assert.equal(deleteDirectorySafeSync(path.join(subDir, 'missing-link')), false);
    }

    // Mocked lstatSync regression check for file-symlink reparse point unlink (always runs regardless of privilege)
    for (const rmdirErrCode of ['ENOENT', 'ENOTDIR']) {
      const mockFileLink = path.join(tmpRoot, `mock-file-link-${rmdirErrCode}.txt`);
      let unlinkCalls = 0;
      const origLstat = fs.lstatSync;
      const origRmdir = fs.rmdirSync;
      const origUnlink = fs.unlinkSync;
      const mLstat = t.mock.method(fs, 'lstatSync', (p, ...rest) => {
        if (p === mockFileLink) {
          return { isSymbolicLink: () => true, isDirectory: () => false };
        }
        return origLstat.call(fs, p, ...rest);
      });
      const mRmdir = t.mock.method(fs, 'rmdirSync', (p, ...rest) => {
        if (p === mockFileLink) {
          throw Object.assign(new Error(rmdirErrCode), { code: rmdirErrCode });
        }
        return origRmdir.call(fs, p, ...rest);
      });
      const mUnlink = t.mock.method(fs, 'unlinkSync', (p, ...rest) => {
        if (p === mockFileLink) {
          unlinkCalls += 1;
          return;
        }
        return origUnlink.call(fs, p, ...rest);
      });
      try {
        assert.equal(deleteDirectorySafeSync(mockFileLink), true);
        assert.equal(unlinkCalls, 1);
      } finally {
        mUnlink.mock.restore();
        mRmdir.mock.restore();
        mLstat.mock.restore();
      }
    }

    // excludeNames (case-insensitive) + async emptyDirectoryReparseSafe / deleteDirectorySafe
    const asyncContainer = path.join(tmpRoot, 'async_container');
    fs.mkdirSync(path.join(asyncContainer, 'keep_dir'), { recursive: true });
    fs.writeFileSync(path.join(asyncContainer, 'keep_dir', 'saved.txt'), 'ok');
    fs.writeFileSync(path.join(asyncContainer, 'drop.txt'), 'bye');
    const asyncJunc = path.join(asyncContainer, 'async_junc');
    if (process.platform === 'win32') {
      fs.symlinkSync(targetDir, asyncJunc, 'junction');
    } else {
      fs.symlinkSync(targetDir, asyncJunc);
    }
    const emptied = await emptyDirectoryReparseSafe(asyncContainer, { excludeNames: ['KEEP_DIR'] });
    assert.equal(emptied, true);
    assert.equal(fs.existsSync(path.join(asyncContainer, 'keep_dir', 'saved.txt')), true);
    assert.equal(fs.existsSync(path.join(asyncContainer, 'drop.txt')), false);
    assert.equal(fs.existsSync(asyncJunc), false);
    assert.equal(fs.readFileSync(sentinel, 'utf8'), 'untouched');
    assert.equal(await deleteDirectorySafe(asyncContainer), true);
    assert.equal(fs.existsSync(asyncContainer), false);

    // ensureExists creates missing dir; regular-file refusal vs deleteFile: true
    const missingDir = path.join(tmpRoot, 'created_missing');
    assert.equal(emptyDirectoryReparseSafeSync(missingDir, { ensureExists: true }), false);
    assert.equal(fs.statSync(missingDir).isDirectory(), true);

    const regFile = path.join(tmpRoot, 'regular.txt');
    fs.writeFileSync(regFile, 'file');
    assert.throws(() => emptyDirectoryReparseSafeSync(regFile), /regular file/i);
    assert.equal(emptyDirectoryReparseSafeSync(regFile, { deleteFile: true, ensureExists: true }), true);
    assert.equal(fs.statSync(regFile).isDirectory(), true);

    // Reparse-root refusal
    const rootJunc = path.join(tmpRoot, 'root_junc');
    if (process.platform === 'win32') {
      fs.symlinkSync(targetDir, rootJunc, 'junction');
    } else {
      fs.symlinkSync(targetDir, rootJunc);
    }
    assert.throws(() => emptyDirectoryReparseSafeSync(rootJunc), /reparse point/i);
    assert.equal(deleteDirectorySafeSync(rootJunc), true);
    assert.equal(fs.readFileSync(sentinel, 'utf8'), 'untouched');

    // Unsafe path rejections: drive roots, empty, UNC, device, volume-GUID, dot segments
    for (const badPath of [
      'C:\\',
      '',
      '.',
      '..',
      './',
      '../',
      'C:\\.',
      'C:\\..',
      '\\\\server\\share',
      '\\\\server\\share\\',
      '\\\\?\\UNC\\server\\share',
      '\\\\.\\C:\\',
      '\\\\.\\',
      '\\\\.\\UNC',
      '\\\\?\\C:\\',
      '\\\\?\\',
      '\\\\?\\Volume{12345678-1234-1234-1234-1234567890ab}',
      '\\\\.\\Volume{12345678-1234-1234-1234-1234567890ab}',
    ]) {
      assert.throws(() => deleteDirectorySafeSync(badPath), `deleteDirectorySafeSync must reject ${badPath}`);
      await assert.rejects(() => deleteDirectorySafe(badPath), `deleteDirectorySafe must reject ${badPath}`);
    }
  } finally {
    deleteDirectorySafeSync(tmpRoot);
  }
    },
  },
  {
    name: 'ui/twoClickArm: deterministic clock injection (now) for guard, expiration, and getState',
    fn: (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  try {
    let fakeNow = 10000;
    const events = [];
    const ctl = new TwoClickArmController({
      ttlMs: 1000,
      guardMs: 250,
      now: () => fakeNow,
      onArm: (k, ctx) => events.push(['arm', k, ctx.armedAt]),
      onConfirm: (k, ctx) => events.push(['confirm', k, ctx.armedAt]),
      onExpire: (k, ctx) => events.push(['expire', k, ctx.armedAt]),
    });

    assert.equal(ctl.getState('k1').phase, 'idle');
    assert.equal(ctl.trigger('k1'), 'armed');
    assert.deepEqual(ctl.getState('k1'), {
      key: 'k1',
      phase: 'armed',
      armedAt: 10000,
      expiresAt: 11000,
      ttlMs: 1000,
      guardMs: 250,
      payload: null,
    });
    fakeNow = 10200;
    t.mock.timers.tick(200);
    assert.equal(ctl.trigger('k1'), 'guarded');

    fakeNow = 10250;
    assert.equal(ctl.trigger('k1'), 'confirmed');
    assert.equal(ctl.isArmed('k1'), false);
    assert.equal(ctl.getState('k1').phase, 'idle');

    fakeNow = 20000;
    ctl.arm('scan', { ttlMs: 1000 });
    fakeNow = 20400;
    t.mock.timers.tick(400);
    assert.equal(ctl.isArmed('scan'), true);
    fakeNow = 21000;
    t.mock.timers.tick(600);
    assert.equal(ctl.isArmed('scan'), false);

    assert.deepEqual(events, [
      ['arm', 'k1', 10000],
      ['confirm', 'k1', 10000],
      ['arm', 'scan', 20000],
      ['expire', 'scan', 20000],
    ]);
  } finally {
    t.mock.timers.reset();
  }
    },
  },
  {
    name: 'ui/twoClickArm: keyed guard, confirm, exclusive mode, async prepare/confirm/onError, cancel & destroy',
    fn: async () => {
  const log = [];
  const ctl = new TwoClickArmController({
    ttlMs: 120,
    guardMs: 40,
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

  // Expiry invokes onExpire (Refresh -> Re-scan pattern)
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

  // Exclusive + async prepare + async confirm ('submitting') + onError recovery
  let now = 1000;
  const prepResolvers = [];
  let resolveConfirm;
  const phases = [];
  const errors = [];
  const cancels = [];
  const asyncCtl = new TwoClickArmController({
    ttlMs: 800,
    guardMs: 50,
    exclusive: true,
    now: () => now,
    prepare: () =>
      new Promise((resolve) => {
        prepResolvers.push(resolve);
      }),
    confirm: () =>
      new Promise((resolve) => {
        resolveConfirm = resolve;
      }),
    onPhaseChange: (k, st) => phases.push([k, st.phase]),
    onCancel: (k, ctx) => cancels.push([k, ctx.reason]),
    onError: (k, err) => errors.push([k, err.message]),
  });

  const pArmA = asyncCtl.trigger('a');
  assert.equal(asyncCtl.getState('a').phase, 'arming');
  assert.equal(asyncCtl.trigger('a'), 'busy');

  // Exclusive arming of 'b' cancels 'a' mid-prepare so stale resolvePrep returns 'cancelled'
  const pArmB = asyncCtl.trigger('b');
  prepResolvers[0]({ ttlMs: 600, payload: { stale: true } });
  prepResolvers[1]({ ttlMs: 600, payload: { ready: true } });
  assert.equal(await pArmA, 'cancelled');
  assert.equal(await pArmB, 'armed');
  assert.equal(asyncCtl.getState('b').phase, 'armed');

  // Confirm transitions to 'submitting'; second trigger/cancel/arm returns busy/false
  now += 100;
  const pConfirmB = asyncCtl.trigger('b');
  assert.equal(asyncCtl.getState('b').phase, 'submitting');
  assert.equal(asyncCtl.trigger('b'), 'busy');
  assert.equal(asyncCtl.arm('b'), 'busy');
  assert.equal(asyncCtl.cancel('b'), false);
  resolveConfirm('done');
  assert.equal(await pConfirmB, 'confirmed');
  assert.equal(asyncCtl.getState('b').phase, 'idle');

  // Error inside prepare and confirm invokes onError and resets to idle
  let rejectNext = false;
  const errCtl = new TwoClickArmController({
    ttlMs: 500,
    guardMs: 0,
    now: () => now,
    prepare: async () => {
      if (!rejectNext) throw new Error('prep-fail');
      return { payload: { ok: 1 } };
    },
    confirm: async () => {
      throw new Error('confirm-fail');
    },
    onError: (k, err) => errors.push([k, err.message]),
  });
  assert.equal(await errCtl.trigger('ep'), 'error');
  assert.equal(errCtl.getState('ep').phase, 'idle');
  rejectNext = true;
  assert.equal(await errCtl.trigger('ec'), 'armed');
  assert.equal(await errCtl.trigger('ec'), 'error');
  assert.equal(errCtl.getState('ec').phase, 'idle');

  asyncCtl.destroy();
  errCtl.destroy();
  assert.ok(cancels.some(([k, r]) => k === 'a' && r === 'exclusive'));
  assert.ok(phases.some(([k, ph]) => k === 'b' && ph === 'submitting'));
  assert.deepEqual(errors, [
    ['ep', 'prep-fail'],
    ['ec', 'confirm-fail'],
  ]);
    },
  },
  {
    name: 'ui/twoClickArm: getArmStyleVars and createTwoClickButtonManager',
    fn: () => {
  assert.deepEqual(getArmStyleVars(null, 1000), { '--agy-arm-ms': null, '--agy-arm-delay': null });
  assert.deepEqual(getArmStyleVars({ phase: 'idle', ttlMs: 1500, armedAt: 500 }, 1000), {
    '--agy-arm-ms': null,
    '--agy-arm-delay': null,
  });
  assert.deepEqual(getArmStyleVars({ phase: 'armed', ttlMs: 1500, armedAt: 1000 }, 1000), {
    '--agy-arm-ms': '1500ms',
    '--agy-arm-delay': '0ms',
  });
  assert.deepEqual(getArmStyleVars({ phase: 'armed', ttlMs: 1500, armedAt: 1000 }, 1350), {
    '--agy-arm-ms': '1500ms',
    '--agy-arm-delay': '-350ms',
  });

  let now = 5000;
  let busy = false;
  const events = [];
  const mgr = createTwoClickButtonManager({
    ttlMs: 1000,
    guardMs: 200,
    now: () => now,
    isBusy: () => busy,
    onConfirm: (k, ctx) => events.push(['mgr-confirm', k, ctx.payload]),
  });

  const btn1 = makeElement({ id: 'btn1', tagName: 'BUTTON' });
  const lbl1 = makeElement({ id: 'lbl1', tagName: 'SPAN' });
  lbl1.classList.add('agy-confirm-label');
  lbl1.textContent = 'Delete';
  lbl1.dataset.idleLabel = 'Delete';
  lbl1.dataset.confirmLabel = 'Confirm';
  btn1.appendChild(lbl1);

  const reg1 = mgr.register({
    id: 'del',
    btn: btn1,
    idleLabel: 'Delete',
    armedLabel: 'Confirm',
    idleAria: 'Delete item',
    armedAria: 'Confirm delete item',
    onDisarm: (k) => events.push(['disarm', k]),
  });

  assert.equal(reg1.handleClick('item1', (k) => events.push(['cb', k]), { payload: { id: 1 } }), 'armed');
  assert.equal(reg1.armed, true);
  assert.equal(reg1.armedKey, 'item1');
  assert.equal(btn1.classList.contains('armed'), true);
  assert.equal(lbl1.textContent, 'Confirm');
  assert.equal(btn1.getAttribute('aria-label'), 'Confirm delete item');
  assert.equal(btn1.style.getPropertyValue('--agy-arm-ms'), '1000ms');

  // Guarded inside guardMs
  now += 100;
  assert.equal(reg1.handleClick('item1'), 'guarded');

  // Disabled / busy ignored cleanly
  busy = true;
  assert.equal(reg1.handleClick('item1'), 'ignored');
  busy = false;
  btn1.disabled = true;
  assert.equal(reg1.handleClick('item1'), 'ignored');
  btn1.disabled = false;

  // Dynamic triggerButton exclusively disarms reg1 before arming dynBtn
  const dynBtn = makeElement({ id: 'dyn', tagName: 'BUTTON' });
  dynBtn.textContent = 'Remove';
  assert.equal(mgr.triggerButton(dynBtn, 'dyn:1', { armedLabel: 'Sure?' }), 'armed');
  assert.equal(reg1.armed, false);
  assert.equal(btn1.classList.contains('armed'), false);
  assert.equal(lbl1.textContent, 'Delete');
  assert.equal(btn1.getAttribute('aria-label'), 'Delete item');
  assert.equal(btn1.style.getPropertyValue('--agy-arm-ms'), '');
  assert.equal(mgr.getArmedKey(), 'dyn:1');

  now += 250;
  assert.equal(mgr.triggerButton(dynBtn, 'dyn:1', { payload: { ok: true } }), 'confirmed');
  assert.equal(dynBtn.classList.contains('armed'), false);
  assert.equal(mgr.getArmedKey(), '');

  mgr.destroy();
  assert.deepEqual(events, [
    ['disarm', 'del:item1'],
    ['mgr-confirm', 'dyn:1', { ok: true }],
  ]);
    },
  },
  {
    name: 'ui/toast: createToastController manages visibility, error tone, auto-hide TTL, click dismiss & destroy',
    fn: (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  try {
    const el = makeElement({ id: 'toast', tagName: 'DIV', syncDispatch: true });
    el.setAttribute('aria-hidden', 'true');

    const toast = createToastController(() => el, {
      defaultTtlMs: 500,
      defaultIsError: true,
    });

    assert.equal(toast.show('Boom'), true);
    assert.equal(el.textContent, 'Boom');
    assert.equal(el.classList.contains('visible'), true);
    assert.equal(el.classList.contains('error'), true);
    assert.equal(el.getAttribute('aria-hidden'), 'false');

    // Non-error override and timer reset
    t.mock.timers.tick(300);
    assert.equal(toast.show('Saved', { isError: false, ttlMs: 400 }), true);
    assert.equal(el.textContent, 'Saved');
    assert.equal(el.classList.contains('error'), false);

    // 250ms later (< 400ms), still visible because previous 500ms timer was cleared
    t.mock.timers.tick(250);
    assert.equal(el.classList.contains('visible'), true);

    t.mock.timers.tick(200);
    assert.equal(el.classList.contains('visible'), false);
    assert.equal(el.getAttribute('aria-hidden'), 'true');

    // Click-to-dismiss
    assert.equal(toast.show('Dismiss me', { ttlMs: 0 }), true);
    assert.equal(el.classList.contains('visible'), true);
    el.dispatch('click');
    assert.equal(el.classList.contains('visible'), false);
    assert.equal(el.getAttribute('aria-hidden'), 'true');

    // Destroy detaches and ignores further show() calls
    assert.equal(toast.show('Before destroy'), true);
    toast.destroy();
    assert.equal(el.classList.contains('visible'), false);
    assert.equal(toast.show('After destroy'), false);

    // Null element returns false cleanly
    const missingToast = createToastController(null);
    assert.equal(missingToast.show('ignored'), false);
    missingToast.destroy();
  } finally {
    t.mock.timers.reset();
  }
    },
  },
  {
    name: 'test/domSandbox: satisfies all 11 DOM mock contracts',
    fn: async () => {
  const dom = createDocumentWindowMock({
    syncDispatch: false,
    textContentClearMode: 'any',
    innerHTMLClearMode: 'empty',
    initialLocalStorage: { theme: 'dark' },
  });
  assert.equal(dom.localStorage.getItem('theme'), 'dark');

  // 1 & 2. Options factory + synchronized el.attrs / getAttribute(null) + lowercase HTML attrs
  const box = dom.makeElement({ id: 'box', tagName: 'div' });
  assert.equal(box.tagName, 'DIV');
  assert.equal(box.getAttribute('data-missing'), null);
  box.setAttribute('Data-Role', 'panel');
  assert.equal(box.attrs['data-role'], 'panel');
  assert.equal(box.getAttribute('data-role'), 'panel');
  assert.equal(box.hasAttribute('DATA-ROLE'), true);
  box.removeAttribute('data-role');
  assert.equal(box.hasAttribute('data-role'), false);

  // 3. createElementNS preserves lowercase tag & case-sensitive attrs
  const svg = dom.document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('viewBox', '0 0 24 24');
  assert.equal(svg.tagName, 'svg');
  assert.equal(svg.getAttribute('viewBox'), '0 0 24 24');
  assert.equal(svg.attrs.viewBox, '0 0 24 24');

  // 4, 5, 6. Fragments, text nodes, appendChild/append re-parenting & parent/child links
  const frag = dom.document.createDocumentFragment();
  const c1 = dom.document.createElement('span');
  const c2 = dom.document.createElement('button');
  frag.append('hello', c1, c2);
  box.appendChild(frag);
  assert.equal(frag.children.length, 0);
  assert.equal(box.firstChild.data, 'hello');
  assert.equal(box.firstElementChild, c1);
  assert.equal(box.childElementCount, 2);
  assert.equal(c1._parent, box);
  assert.equal(c1.parentNode, box);

  // Re-order existing child and re-parent across containers
  box.appendChild(c1);
  assert.equal(box.children.filter((n) => n === c1).length, 1);
  assert.equal(box.children[box.children.length - 1], c1);
  const other = dom.document.createElement('div');
  other.appendChild(c2);
  assert.equal(box.contains(c2), false);
  assert.equal(c2.parentNode, other);
  assert.throws(() => box.removeChild(c2), /not a child/);
  other.removeChild(c2);
  assert.equal(c2.parentNode, null);

  // 7. Bidirectional className <-> classList <-> setAttribute('class')
  const cl = makeClassList(['a']);
  assert.equal(cl.toggle('b'), true);
  assert.equal(cl.toggle('b'), false);
  box.className = 'alpha beta';
  assert.equal(box.classList.contains('alpha'), true);
  assert.equal(box.attrs.class, 'alpha beta');
  box.classList.add('gamma');
  assert.equal(box.className, 'alpha beta gamma');
  box.setAttribute('class', 'only');
  assert.equal(box.classList.contains('only'), true);
  assert.equal(box.classList.contains('alpha'), false);

  // 8. Configurable textContent / innerHTML clearing
  box.textContent = 'wiped';
  assert.equal(box.children.length, 0);
  const esprsDom = createDocumentWindowMock({ textContentClearMode: 'empty', innerHTMLClearMode: 'any' });
  const keepChildBox = esprsDom.document.createElement('div');
  keepChildBox.appendChild(esprsDom.document.createElement('span'));
  keepChildBox.textContent = 'non-empty';
  assert.equal(keepChildBox.children.length, 1);
  keepChildBox.textContent = '';
  assert.equal(keepChildBox.children.length, 0);

  // 9 & 10. Surface props + syncDispatch vs async dispatch
  const inp = dom.document.createElement('input');
  assert.equal(inp.type, 'text');
  inp.checked = true;
  inp.open = true;
  inp.selected = true;
  inp.focus();
  inp.select();
  const asyncEvents = [];
  inp.addEventListener('change', (e) => asyncEvents.push([1, e.target === inp, e.currentTarget === inp]));
  const fn2 = () => asyncEvents.push([2]);
  inp.addEventListener('change', fn2);
  inp.removeEventListener('change', fn2);
  await inp.dispatch('change');
  assert.deepEqual(asyncEvents, [[1, true, true]]);

  const syncDom = createDocumentWindowMock({ syncDispatch: true });
  const syncEl = syncDom.getEl('sync-btn');
  const syncOrder = [];
  syncEl.addEventListener('click', () => syncOrder.push('first'));
  syncEl.addEventListener('click', () => syncOrder.push('second'));
  syncEl.dispatch('click');
  assert.deepEqual(syncOrder, ['first', 'second']);

  // 11. querySelector & style.setProperty/removeProperty
  const host = dom.getEl('host');
  const qChild = dom.document.createElement('button');
  qChild.id = 'target-btn';
  qChild.classList.add('primary');
  qChild.dataset.role = 'confirm';
  qChild.setAttribute('data-readonly', 'true');
  host.appendChild(qChild);
  assert.equal(dom.document.querySelector('#host'), host);
  assert.equal(host.querySelector('.primary'), qChild);
  assert.equal(host.querySelector('#target-btn'), qChild);
  assert.equal(host.querySelector('BUTTON'), qChild);
  assert.equal(host.querySelector('[data-role="confirm"]'), qChild);
  assert.equal(host.querySelector('[data-readonly="true"]'), qChild);

  qChild.style.setProperty('--agy-arm-ms', '1500ms');
  assert.equal(qChild.style['--agy-arm-ms'], '1500ms');
  assert.equal(qChild.style.getPropertyValue('--agy-arm-ms'), '1500ms');
  qChild.style.removeProperty('--agy-arm-ms');
  assert.equal(qChild.style.getPropertyValue('--agy-arm-ms'), '');
    },
  },
  {
    name: 'ui/sidecarClient: preserves error metadata attachment, ok:false handling, and signal/malformed JSON options',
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
      const okRes = await apiPostJson('/api/state', { seq: 1 }, undefined, sidecarEnv);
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

      // Signal pass-through both as direct AbortSignal and as { signal } options object
      const ac = new AbortController();
      await apiPostJson('/api/direct-signal', { a: 1 }, ac.signal, fetchEnv);
      assert.equal(calls[2].opts.signal, ac.signal);
      await apiPostJson('/api/opts-signal', { b: 2 }, { signal: ac.signal }, fetchEnv);
      assert.equal(calls[3].opts.signal, ac.signal);

      // Structured error metadata attachment on !res.ok
      const errMetaEnv = {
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
        () => apiPostJson('/api/action', { action: 'install' }, undefined, errMetaEnv),
        (err) =>
          err.message === 'Untrusted archive' &&
          err.httpStatus === 409 &&
          err.code === 'AIM_TRUST_REQUIRED' &&
          err.data?.trust?.status === 'unpinned' &&
          err.data?.resolutionPlan?.options?.[0] === 'a' &&
          err.data?.migrationPlan?.mode === 'OnDisk' &&
          err.data?.state?.seq === 9 &&
          !Object.hasOwn(err, 'trust') &&
          !Object.hasOwn(err, 'resolutionPlan') &&
          !Object.hasOwn(err, 'migrationPlan') &&
          !Object.hasOwn(err, 'state')
      );

      // HTTP 200 with ok: false throws by default, and respects throwOnOkFalse: false
      const okFalseEnv = {
        Headers,
        fetch: async () => ({
          ok: true,
          status: 200,
          json: async () => ({ ok: false, error: 'Port leased', code: 'LEASED' }),
        }),
      };
      await assert.rejects(
        () => apiPostJson('/api/action', {}, {}, okFalseEnv),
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
      const recovered = await apiPostJson('/api/malformed-ok', {}, { allowMalformedJson: true }, badJson200Env);
      assert.deepEqual(recovered, {});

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
        () => apiPostJson('/api/malformed-err', {}, { allowMalformedJson: true }, badJson500Env),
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
          callerPlugin: 'sample-plugin',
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
  {
    name: 'sidecarBootstrap: createSidecarApp registerSignalHandlers:false, startup cleanup, and close fallback',
    fn: async () => {
      const watchedEvents = ['SIGINT', 'SIGTERM', 'SIGHUP', 'beforeExit'];
      const snapshotListeners = () => Object.fromEntries(watchedEvents.map((ev) => [ev, process.listenerCount(ev)]));

      // 1. registerSignalHandlers: false skips attaching process listeners + app.close() fallback
      const baseCounts = snapshotListeners();
      const closeEvents = [];
      const noSigLifecycle = createSidecarApp({
        createApp: () => ({
          run: () => ({ ok: true }),
          close: async () => closeEvents.push('app.close'),
        }),
        onStart: () => closeEvents.push('onStart'),
        onShutdown: (_app, reason) => closeEvents.push(`onShutdown:${reason}`),
        cleanup: (_app, reason) => closeEvents.push(`cleanup:${reason}`),
      });
      const noSigHandle = await noSigLifecycle.start({ registerSignalHandlers: false });
      assert.deepEqual(snapshotListeners(), baseCounts);
      await noSigHandle.stop('manual');
      assert.deepEqual(closeEvents, ['onStart', 'onShutdown:manual', 'cleanup:manual', 'app.close']);
      assert.deepEqual(snapshotListeners(), baseCounts);

      // 2. app.run() throws after onStart -> detaches signals, invokes onShutdown/cleanup, calls app.close(), rethrows
      const runFailEvents = [];
      const runFailLifecycle = createSidecarApp({
        createApp: () => ({
          run: () => {
            runFailEvents.push('run');
            throw new Error('run boom');
          },
          close: () => runFailEvents.push('app.close'),
        }),
        onStart: () => runFailEvents.push('onStart'),
        onShutdown: (_app, reason) => runFailEvents.push(`onShutdown:${reason}`),
        cleanup: (_app, reason) => runFailEvents.push(`cleanup:${reason}`),
        logger: { error: () => {} },
      });
      const preRunCounts = snapshotListeners();
      await assert.rejects(() => runFailLifecycle.start(), /run boom/);
      assert.deepEqual(snapshotListeners(), preRunCounts);
      assert.deepEqual(runFailEvents, ['onStart', 'run', 'onShutdown:start-error', 'cleanup:start-error', 'app.close']);

      // 3. onServer throws after onStart + app.run() -> detaches signals, runs hooks, stops app, rethrows
      const serverFailEvents = [];
      const serverFailLifecycle = createSidecarApp({
        createApp: () => ({
          run: () => {
            serverFailEvents.push('run');
            return { port: 1234 };
          },
          stop: () => serverFailEvents.push('app.stop'),
        }),
        onStart: () => serverFailEvents.push('onStart'),
        onServer: () => {
          serverFailEvents.push('onServer');
          throw new Error('onServer boom');
        },
        onShutdown: (_app, reason) => serverFailEvents.push(`onShutdown:${reason}`),
        cleanup: (_app, reason) => serverFailEvents.push(`cleanup:${reason}`),
        logger: { error: () => {} },
      });
      const preServerCounts = snapshotListeners();
      await assert.rejects(() => serverFailLifecycle.start(), /onServer boom/);
      assert.deepEqual(snapshotListeners(), preServerCounts);
      assert.deepEqual(serverFailEvents, [
        'onStart',
        'run',
        'onServer',
        'onShutdown:start-error',
        'cleanup:start-error',
        'app.stop',
      ]);

      // 4. onStart throws before app.run() -> detaches signals, runs hooks, does NOT stop unstarted app
      const startFailEvents = [];
      const startFailLifecycle = createSidecarApp({
        createApp: () => ({
          run: () => startFailEvents.push('run'),
          stop: () => startFailEvents.push('app.stop'),
        }),
        onStart: () => {
          startFailEvents.push('onStart');
          throw new Error('onStart boom');
        },
        onShutdown: (_app, reason) => startFailEvents.push(`onShutdown:${reason}`),
        cleanup: (_app, reason) => startFailEvents.push(`cleanup:${reason}`),
        logger: { error: () => {} },
      });
      await assert.rejects(() => startFailLifecycle.start(), /onStart boom/);
      assert.deepEqual(snapshotListeners(), preServerCounts);
      assert.deepEqual(startFailEvents, ['onStart', 'onShutdown:start-error', 'cleanup:start-error']);
    },
  },
  {
    name: 'sidecarBootstrap: readSidecarVersion supports { prefix: "" } vs default "v" prefix',
    fn: () => {
      const tmpRoot = makeTempDir('pc_ver_prefix_');
      try {
        const pluginDir = path.join(tmpRoot, 'plugin');
        const webRoot = path.join(pluginDir, 'sidecars', 'demo');
        fs.mkdirSync(webRoot, { recursive: true });

        fs.writeFileSync(path.join(pluginDir, 'plugin.json'), JSON.stringify({ version: '2.0.0' }), 'utf8');
        assert.equal(readSidecarVersion(webRoot), 'v2.0.0');
        assert.equal(readSidecarVersion(webRoot, { prefix: '' }), '2.0.0');
        assert.equal(readSidecarVersion(webRoot, { prefix: 'rel-' }), 'rel-2.0.0');

        fs.writeFileSync(path.join(webRoot, 'package.json'), JSON.stringify({ version: 'v3.1.4-rc.2' }), 'utf8');
        assert.equal(readSidecarVersion(webRoot), 'v3.1.4-rc.2');
        assert.equal(readSidecarVersion(webRoot, { prefix: '' }), '3.1.4-rc.2');
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'sidecarBootstrap: registerClassicUiRoutes serves dynamic bundle, mtime CSS, transformIndexHtml & no-store',
    fn: () => {
      const tmpRoot = makeTempDir('pc_ui_routes_');
      try {
        const pluginDir = path.join(tmpRoot, 'plugin');
        const sharedUiDir = path.join(pluginDir, 'shared', 'ui');
        const webRoot = path.join(pluginDir, 'sidecars', 'demo');
        const assetsDir = path.join(pluginDir, 'assets');
        fs.mkdirSync(sharedUiDir, { recursive: true });
        fs.mkdirSync(webRoot, { recursive: true });
        fs.mkdirSync(assetsDir, { recursive: true });

        fs.writeFileSync(path.join(pluginDir, 'plugin.json'), JSON.stringify({ version: '1.2.3' }), 'utf8');
        fs.writeFileSync(path.join(sharedUiDir, 'shared.js'), 'export const SHARED_MSG = "hello";\n', 'utf8');
        const depPath = path.join(webRoot, 'dep.js');
        fs.writeFileSync(depPath, 'export const VAL = "initial";\n', 'utf8');
        fs.writeFileSync(
          path.join(webRoot, 'app.js'),
          "import { SHARED_MSG } from '../../shared/ui/shared.js';\nimport { VAL } from './dep.js';\nexport const OUT = SHARED_MSG + ':' + VAL;\n",
          'utf8'
        );
        const cssPath = path.join(webRoot, 'styles.css');
        fs.writeFileSync(cssPath, 'body { color: #111; }\n', 'utf8');
        fs.writeFileSync(
          path.join(webRoot, 'index.html'),
          '<html><head><link rel="stylesheet" href="/styles.css"></head><body><span id="panel-version"><!--SIDECAR_VERSION--></span><script src="/app.js"></script></body></html>',
          'utf8'
        );
        const logoPath = path.join(assetsDir, 'logo.svg');
        fs.writeFileSync(logoPath, '<svg id="logo"/>', 'utf8');
        const extraPath = path.join(webRoot, 'extra.json');
        fs.writeFileSync(extraPath, '{"ok":true}', 'utf8');

        const pageHandlers = new Map();
        const apiHandlers = new Map();
        const mockApp = {
          page: (route, fn) => pageHandlers.set(route, fn),
          api: (route, fn, method) => apiHandlers.set(`${method}:${route}`, fn),
        };
        class MockResponse {
          constructor(body, init) {
            this.body = body;
            this.contentType = init.contentType;
            this.headers = init.headers;
          }
        }

        let pageCalls = 0;
        let seenBeforeTransform = '';
        const reg = registerClassicUiRoutes(mockApp, {
          webRoot,
          sharedUiDir,
          ResponseCtor: MockResponse,
          exposeGlobal: '__DEMO_UI__',
          logoPath,
          extraAssets: { '/extra.json': [extraPath, 'application/json; charset=utf-8'] },
          onPageRequest: () => {
            pageCalls += 1;
          },
          transformIndexHtml: (html) => {
            seenBeforeTransform = html;
            return html.replace('<script src="/app.js', '<script>window.__BOOT__=1;</script><script src="/app.js');
          },
          bootAssetVersion: 'bootfallback',
        });

        assert.equal(reg.panelVersion, 'v1.2.3');
        assert.equal(reg.getAssetVersion('nonexistent.css'), 'bootfallback');
        const cssVer1 = reg.getAssetVersion('styles.css');
        assert.equal(cssVer1, Math.trunc(fs.statSync(cssPath).mtimeMs).toString(36));

        const res1 = pageHandlers.get('/')();
        assert.equal(pageCalls, 1);
        assert.deepEqual(res1.headers, { 'Cache-Control': 'no-store' });
        assert.equal(res1.contentType, 'text/html; charset=utf-8');
        const hash1 = reg.bundleServer.getVersion();
        assert.match(hash1, /^[0-9a-f]{12}$/);
        assert.ok(seenBeforeTransform.includes(`href="/styles.css?v=${cssVer1}"`));
        assert.ok(seenBeforeTransform.includes(`src="/app.js?v=${hash1}"`));
        assert.ok(res1.body.includes(`<script>window.__BOOT__=1;</script><script src="/app.js?v=${hash1}"></script>`));
        assert.ok(res1.body.includes('<span id="panel-version">v1.2.3</span>'));

        const jsRes1 = apiHandlers.get('GET:/app.js')();
        assert.deepEqual(jsRes1.headers, { 'Cache-Control': 'no-store' });
        assert.equal(jsRes1.contentType, 'application/javascript; charset=utf-8');
        const ctx1 = vm.createContext({});
        new vm.Script(jsRes1.body).runInContext(ctx1);
        assert.equal(ctx1.__DEMO_UI__.OUT, 'hello:initial');

        // Mutate dependency & CSS mtimes -> watchMtimes: true rebuilds /app.js and updates /styles.css?v=
        fs.writeFileSync(depPath, 'export const VAL = "updated";\n', 'utf8');
        const bumped = new Date(Date.now() + 12_000);
        fs.utimesSync(depPath, bumped, bumped);
        fs.utimesSync(cssPath, bumped, bumped);

        const res2 = pageHandlers.get('/')();
        const hash2 = reg.bundleServer.getVersion();
        assert.notEqual(hash2, hash1);
        assert.ok(res2.body.includes(`src="/app.js?v=${hash2}"`));
        const jsRes2 = apiHandlers.get('GET:/app.js')();
        const ctx2 = vm.createContext({});
        new vm.Script(jsRes2.body).runInContext(ctx2);
        assert.equal(ctx2.__DEMO_UI__.OUT, 'hello:updated');

        const cssRes = apiHandlers.get('GET:/styles.css')();
        assert.deepEqual(cssRes.headers, { 'Cache-Control': 'no-store' });
        assert.equal(cssRes.contentType, 'text/css; charset=utf-8');
        assert.ok(cssRes.body.includes('color: #111'));

        const logoRes = apiHandlers.get('GET:/assets/logo.svg')();
        assert.deepEqual(logoRes.headers, { 'Cache-Control': 'no-store' });
        assert.equal(logoRes.contentType, 'image/svg+xml; charset=utf-8');
        assert.equal(logoRes.body, '<svg id="logo"/>');

        const extraRes = apiHandlers.get('GET:/extra.json')();
        assert.deepEqual(extraRes.headers, { 'Cache-Control': 'no-store' });
        assert.equal(extraRes.contentType, 'application/json; charset=utf-8');
        assert.equal(extraRes.body, '{"ok":true}');

        // Deleted styles.css falls back to bootAssetVersion cleanly
        fs.unlinkSync(cssPath);
        const resFallback = pageHandlers.get('/')();
        assert.ok(resFallback.body.includes('href="/styles.css?v=bootfallback"'));
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'elevatedClient: inspectElevatedRuntime handles missing, invalid JSON, valid/alive, dead PID, and protocol_unsupported',
    fn: () => {
      const tmpBrokerDir = makeTempDir('pc_inspect_rt_');
      try {
        const runtimePath = path.join(tmpBrokerDir, 'runtime.json');

        // Missing runtime.json
        assert.deepEqual(inspectElevatedRuntime(tmpBrokerDir), {
          exists: false,
          parseError: null,
          valid: false,
          alive: false,
          port: 0,
          token: '',
          pid: 0,
          protocolVersion: null,
          protocolValid: false,
          protocolSupported: false,
          version: null,
          runtimePath,
        });

        // Invalid JSON
        fs.writeFileSync(runtimePath, '{corrupt', 'utf8');
        const badJson = inspectElevatedRuntime(tmpBrokerDir);
        assert.equal(badJson.exists, true);
        assert.ok(typeof badJson.parseError === 'string' && badJson.parseError.length > 0);
        assert.equal(badJson.valid, false);
        assert.equal(badJson.alive, false);

        // Valid + alive (with UTF-8 BOM & whitespace-padded version)
        fs.writeFileSync(
          runtimePath,
          Buffer.concat([
            Buffer.from([0xef, 0xbb, 0xbf]),
            Buffer.from(
              JSON.stringify({ port: 45100, token: 'tok-ok', pid: 4242, protocolVersion: 2, version: ' 2.0.0 ' }),
              'utf8'
            ),
          ])
        );
        let seenPid = 0;
        const aliveInfo = inspectElevatedRuntime(tmpBrokerDir, {
          isPidAlive: (pid) => {
            seenPid = pid;
            return true;
          },
        });
        assert.equal(seenPid, 4242);
        assert.deepEqual(aliveInfo, {
          exists: true,
          parseError: null,
          valid: true,
          alive: true,
          port: 45100,
          token: 'tok-ok',
          pid: 4242,
          protocolVersion: 2,
          protocolValid: true,
          protocolSupported: true,
          version: '2.0.0',
          runtimePath,
        });

        // Dead PID
        const deadInfo = inspectElevatedRuntime(tmpBrokerDir, { isPidAlive: () => false });
        assert.equal(deadInfo.valid, true);
        assert.equal(deadInfo.alive, false);
        assert.equal(deadInfo.protocolSupported, true);

        // protocol_unsupported retains version
        fs.writeFileSync(
          runtimePath,
          JSON.stringify({ port: 45100, token: 'tok-old', pid: 4242, protocolVersion: 1, version: '1.9.0' }),
          'utf8'
        );
        const oldProto = inspectElevatedRuntime(tmpBrokerDir, { isPidAlive: () => true });
        assert.equal(oldProto.valid, true);
        assert.equal(oldProto.alive, true);
        assert.equal(oldProto.protocolVersion, 1);
        assert.equal(oldProto.protocolValid, true);
        assert.equal(oldProto.protocolSupported, false);
        assert.equal(oldProto.version, '1.9.0');

        fs.writeFileSync(
          runtimePath,
          JSON.stringify({ port: 45100, token: 'tok-new', pid: 4242, protocolVersion: 3, version: '3.0.0' }),
          'utf8'
        );
        const newProto = inspectElevatedRuntime(tmpBrokerDir, { isPidAlive: () => true });
        assert.equal(newProto.protocolVersion, 3);
        assert.equal(newProto.protocolValid, true);
        assert.equal(newProto.protocolSupported, false);
        assert.equal(newProto.version, '3.0.0');
      } finally {
        deleteDirectorySafeSync(tmpBrokerDir);
      }
    },
  },
  {
    name: 'fsAtomic: sync/async/JSON writers, Buffer/Uint8Array safety, retry contention & temp cleanup',
    fn: async () => {
      const tmpRoot = makeTempDir('pc_fs_atomic_');
      try {
        // 1. writeFileAtomicSync with ensureDir, string & Buffer/Uint8Array binary payloads
        const syncTarget = path.join(tmpRoot, 'nested', 'sync', 'data.bin');
        const rawBytes = Buffer.from([0xff, 0x00, 0xfe, 0x01, 0x41]);
        writeFileAtomicSync(syncTarget, rawBytes, { ensureDir: true });
        assert.deepEqual(fs.readFileSync(syncTarget), rawBytes);
        assert.equal(fs.readdirSync(path.dirname(syncTarget)).filter((n) => n.includes('.tmp.')).length, 0);

        const u8Payload = new Uint8Array([0x80, 0x81, 0x00, 0x7f]);
        const u8Target = path.join(tmpRoot, 'u8.bin');
        writeFileAtomicSync(u8Target, u8Payload);
        assert.deepEqual(fs.readFileSync(u8Target), Buffer.from(u8Payload));

        // 2. writeJsonAtomicSync with trailingNewline and ensureDir
        const jsonNoNl = path.join(tmpRoot, 'json', 'no_nl.json');
        const jsonWithNl = path.join(tmpRoot, 'json', 'with_nl.json');
        writeJsonAtomicSync(jsonNoNl, { a: 1 }, { ensureDir: true, trailingNewline: false });
        writeJsonAtomicSync(jsonWithNl, { a: 1 }, { ensureDir: true, trailingNewline: true, indent: 4 });
        assert.equal(fs.readFileSync(jsonNoNl, 'utf8').endsWith('\n'), false);
        assert.equal(fs.readFileSync(jsonWithNl, 'utf8'), '{\n    "a": 1\n}\n');

        // 3. writeFileAtomicAsync: async ensureDir + retry contention on EPERM/EBUSY
        const asyncTarget = path.join(tmpRoot, 'async_nested', 'dir', 'out.txt');
        const origRename = fs.promises.rename;
        let renameCalls = 0;
        let seenTmpName = '';
        fs.promises.rename = async (src, dst) => {
          renameCalls += 1;
          if (!seenTmpName) {
            seenTmpName = path.basename(src);
          }
          if (renameCalls === 1) {
            throw Object.assign(new Error('busy'), { code: 'EBUSY' });
          }
          if (renameCalls === 2) {
            throw Object.assign(new Error('perm'), { code: 'EPERM' });
          }
          return origRename.call(fs.promises, src, dst);
        };
        try {
          await writeFileAtomicAsync(asyncTarget, 'hello-async', {
            ensureDir: true,
            maxAttempts: 4,
            retryDelayMs: 5,
          });
        } finally {
          fs.promises.rename = origRename;
        }
        assert.equal(renameCalls, 3);
        assert.match(seenTmpName, new RegExp(`^out\\.txt\\.tmp\\.${process.pid}\\.[0-9a-f]{8}$`));
        assert.equal(fs.readFileSync(asyncTarget, 'utf8'), 'hello-async');
        assert.equal(fs.readdirSync(path.dirname(asyncTarget)).filter((n) => n.includes('.tmp.')).length, 0);

        // 4. Temp file unlinked on rename failure (sync & async)
        const dirAsTarget = path.join(tmpRoot, 'existing_dir');
        fs.mkdirSync(dirAsTarget);
        assert.throws(() => writeFileAtomicSync(dirAsTarget, 'fail'));
        assert.equal(fs.readdirSync(tmpRoot).filter((n) => n.includes('.tmp.')).length, 0);

        await assert.rejects(() =>
          writeFileAtomicAsync(dirAsTarget, Buffer.from([1, 2, 3]), { maxAttempts: 2, retryDelayMs: 1 })
        );
        assert.equal(fs.readdirSync(tmpRoot).filter((n) => n.includes('.tmp.')).length, 0);
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'dataDir: hardenDataDirAcls passes exact icacls args and fails closed on errors',
    fn: async () => {
      const calls = [];
      const okExec = (cmd, args, opts, cb) => {
        calls.push({ cmd, args, opts });
        if (cmd === 'whoami.exe') {
          cb(null, '"MYPC\\adam","S-1-5-21-100-200-1001"\r\n', '');
          return;
        }
        cb(null, 'processed 1 files', '');
      };

      await hardenDataDirAcls('C:\\TestData\\Dir', {
        whoamiTimeoutMs: 2000,
        icaclsTimeoutMs: 3000,
        execFileImpl: okExec,
      });
      assert.equal(calls.length, 2);
      assert.equal(calls[0].cmd, 'whoami.exe');
      assert.deepEqual(calls[0].args, ['/user', '/fo', 'csv', '/nh']);
      assert.equal(calls[0].opts.timeout, 2000);
      assert.equal(calls[0].opts.windowsHide, true);
      assert.equal(calls[1].cmd, 'icacls.exe');
      assert.deepEqual(calls[1].args, [
        'C:\\TestData\\Dir',
        '/inheritance:r',
        '/grant:r',
        '*S-1-5-18:(OI)(CI)F',
        '*S-1-5-32-544:(OI)(CI)F',
        '*S-1-5-21-100-200-1001:(OI)(CI)F',
      ]);
      assert.equal(calls[1].opts.timeout, 3000);

      await assert.rejects(
        () =>
          hardenDataDirAcls('C:\\TestData\\Dir', {
            execFileImpl: (_cmd, _args, _opts, cb) => cb(new Error('timed out'), '', 'ETIMEDOUT'),
          }),
        /whoami\.exe failed/
      );

      await assert.rejects(
        () =>
          hardenDataDirAcls('C:\\TestData\\Dir', {
            execFileImpl: (_cmd, _args, _opts, cb) => cb(null, '"MYPC\\adam","invalid-sid"', ''),
          }),
        /valid Windows user SID/
      );

      await assert.rejects(
        () =>
          hardenDataDirAcls('C:\\TestData\\Dir', {
            execFileImpl: (cmd, _args, _opts, cb) => {
              if (cmd === 'whoami.exe') {
                cb(null, '"MYPC\\adam","S-1-5-21-100-200-1001"', '');
                return;
              }
              cb(new Error('access denied'), '', 'Access is denied');
            },
          }),
        /icacls\.exe ACL hardening failed/
      );
    },
  },
  {
    name: 'dataDir: getCachedUserSid returns empty initially, ignores mock execFileImpl, and returns cached SID after real resolution',
    fn: async () => {
      assert.equal(getCachedUserSid(), '');

      // Mock execFileImpl must not populate cachedUserSid
      await hardenDataDirAcls('C:\\TestData\\MockDir', {
        execFileImpl: (cmd, _args, _opts, cb) => {
          if (cmd === 'whoami.exe') {
            cb(null, '"MYPC\\mockuser","S-1-5-21-999-888-1001"\r\n', '');
            return;
          }
          cb(null, 'processed 1 files', '');
        },
      });
      assert.equal(getCachedUserSid(), '');

      // Real hardenDataDirAcls populates cachedUserSid and getCachedUserSid returns it synchronously
      const tmpAclDir = makeTempDir('pc_sid_cache_');
      try {
        await hardenDataDirAcls(tmpAclDir);
        const sid = getCachedUserSid();
        assert.equal(typeof sid, 'string');
        assert.match(sid, /^S-1-[0-9-]+$/);
        assert.equal(getCachedUserSid(), sid);

        // Subsequent mock call still does not overwrite cachedUserSid
        await hardenDataDirAcls('C:\\TestData\\MockDir2', {
          execFileImpl: (cmd, _args, _opts, cb) => {
            if (cmd === 'whoami.exe') {
              cb(null, '"MYPC\\other","S-1-5-21-111-222-1002"\r\n', '');
              return;
            }
            cb(null, 'processed 1 files', '');
          },
        });
        assert.equal(getCachedUserSid(), sid);
      } finally {
        deleteDirectorySafeSync(tmpAclDir);
      }
    },
  },
  {
    name: 'classicUiBundle: createClassicUiBundleServer reuses mtimes from buildClassicUiBundle without re-stat',
    fn: () => {
      const tmpRoot = makeTempDir('pc_bundle_mtime_reuse_');
      try {
        const depPath = path.join(tmpRoot, 'dep.js');
        const entryPath = path.join(tmpRoot, 'app.js');
        fs.writeFileSync(depPath, 'export const X = 1;\n', 'utf8');
        fs.writeFileSync(entryPath, "import { X } from './dep.js';\nexport const Y = X + 1;\n", 'utf8');

        const built = buildClassicUiBundle({ entryPath, allowedRoots: [tmpRoot] });
        assert.ok(built.fileMtimes instanceof Map);
        assert.equal(built.fileMtimes.size, 2);

        const realpathNative = fs.realpathSync.native || fs.realpathSync;
        const normalizeStatPath = (p) =>
          process.platform === 'win32' ? path.resolve(String(p)).toLowerCase() : path.resolve(String(p));
        const realEntry = normalizeStatPath(realpathNative(entryPath));
        const realDep = normalizeStatPath(realpathNative(depPath));
        const origStatSync = fs.statSync;
        const statCalls = [];
        let srv;
        fs.statSync = (p, ...rest) => {
          statCalls.push(normalizeStatPath(p));
          return origStatSync.call(fs, p, ...rest);
        };
        try {
          srv = createClassicUiBundleServer({
            entryPath: process.platform === 'win32' ? entryPath.toUpperCase() : entryPath,
            allowedRoots: [tmpRoot],
            watchMtimes: true,
          });
        } finally {
          fs.statSync = origStatSync;
        }

        // Only buildClassicUiBundle's single stat per module during server construction; zero duplicate recordMtimes stats
        assert.equal(statCalls.filter((p) => p === realEntry).length, 1);
        assert.equal(statCalls.filter((p) => p === realDep).length, 1);
        assert.equal(srv.getVersion(), built.hash);
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
  {
    name: 'sidecarBootstrap: registerClassicUiRoutes prepends themeTokens.css, appends components.css, hides /shared/ route, and combines CSS mtime',
    fn: () => {
      const tmpRoot = makeTempDir('pc_ui_tokens_');
      try {
        const pluginDir = path.join(tmpRoot, 'plugin');
        const sharedUiDir = path.join(pluginDir, 'shared', 'ui');
        const webRoot = path.join(pluginDir, 'sidecars', 'demo');
        fs.mkdirSync(sharedUiDir, { recursive: true });
        fs.mkdirSync(webRoot, { recursive: true });

        fs.writeFileSync(path.join(pluginDir, 'plugin.json'), JSON.stringify({ version: '1.0.0' }), 'utf8');
        fs.writeFileSync(path.join(webRoot, 'app.js'), 'export const READY = true;\n', 'utf8');
        fs.writeFileSync(
          path.join(webRoot, 'index.html'),
          '<html><head><link rel="stylesheet" href="/styles.css"></head><body><script src="/app.js"></script></body></html>',
          'utf8'
        );
        const cssPath = path.join(webRoot, 'styles.css');
        // Deliberately omit trailing newline to verify clean newline join before componentsCss
        fs.writeFileSync(cssPath, '.panel { color: var(--agy-fg); }', 'utf8');
        const tokensPath = path.join(sharedUiDir, 'themeTokens.css');
        // Deliberately omit trailing newline to verify clean newline join before pluginCss
        fs.writeFileSync(tokensPath, ':root { --agy-fg: #1d1f21; }', 'utf8');
        const componentsPath = path.join(sharedUiDir, 'components.css');
        fs.writeFileSync(componentsPath, '.agy-toast { position: fixed; }\n', 'utf8');

        const pageHandlers = new Map();
        const apiHandlers = new Map();
        const mockApp = {
          page: (route, fn) => pageHandlers.set(route, fn),
          api: (route, fn, method) => apiHandlers.set(`${method}:${route}`, fn),
        };
        class MockResponse {
          constructor(body, init) {
            this.body = body;
            this.contentType = init.contentType;
            this.headers = init.headers;
          }
        }

        const reg = registerClassicUiRoutes(mockApp, {
          webRoot,
          sharedUiDir,
          ResponseCtor: MockResponse,
          bootAssetVersion: 'bootfallback',
        });

        // No /shared/ui/themeTokens.css, /shared/ui/components.css, or /shared/* route exposed
        assert.equal(apiHandlers.has('GET:/shared/ui/themeTokens.css'), false);
        assert.equal(apiHandlers.has('GET:/shared/ui/components.css'), false);
        assert.equal(pageHandlers.has('/shared/ui/themeTokens.css'), false);
        assert.equal(
          [...apiHandlers.keys(), ...pageHandlers.keys()].some((k) => k.includes('/shared/')),
          false
        );

        // GET /styles.css prepends themeTokens.css ahead of webRoot/styles.css and appends components.css after
        const cssRes = apiHandlers.get('GET:/styles.css')();
        assert.equal(cssRes.contentType, 'text/css; charset=utf-8');
        assert.deepEqual(cssRes.headers, { 'Cache-Control': 'no-store' });
        assert.equal(
          cssRes.body,
          ':root { --agy-fg: #1d1f21; }\n.panel { color: var(--agy-fg); }\n.agy-toast { position: fixed; }\n'
        );

        // Combined 3-part mtime version changes when styles.css, themeTokens.css, or components.css mtime changes
        const expectedStylesVer = Math.trunc(fs.statSync(cssPath).mtimeMs).toString(36);
        const expectedTokensVer = Math.trunc(fs.statSync(tokensPath).mtimeMs).toString(36);
        const expectedComponentsVer = Math.trunc(fs.statSync(componentsPath).mtimeMs).toString(36);
        const v1 = reg.getAssetVersion('styles.css');
        assert.equal(v1, `${expectedStylesVer}-${expectedTokensVer}-${expectedComponentsVer}`);
        assert.ok(pageHandlers.get('/')().body.includes(`href="/styles.css?v=${v1}"`));

        const bumpedCss = new Date(Date.now() + 10_000);
        fs.utimesSync(cssPath, bumpedCss, bumpedCss);
        const v2 = reg.getAssetVersion('styles.css');
        assert.notEqual(v2, v1);

        const bumpedTokens = new Date(Date.now() + 25_000);
        fs.utimesSync(tokensPath, bumpedTokens, bumpedTokens);
        const v3 = reg.getAssetVersion('styles.css');
        assert.notEqual(v3, v2);

        const bumpedComponents = new Date(Date.now() + 40_000);
        fs.utimesSync(componentsPath, bumpedComponents, bumpedComponents);
        const v4 = reg.getAssetVersion('styles.css');
        assert.notEqual(v4, v3);
        assert.ok(pageHandlers.get('/')().body.includes(`href="/styles.css?v=${v4}"`));

        // Missing webRoot/styles.css falls back to bootAssetVersion even while shared CSS exists
        fs.unlinkSync(cssPath);
        assert.equal(reg.getAssetVersion('styles.css'), 'bootfallback');

        // Restore styles.css and remove components.css -> omits missing components.css cleanly
        fs.writeFileSync(cssPath, '.panel { color: #222; }\n', 'utf8');
        fs.unlinkSync(componentsPath);
        const restoredStylesVer = Math.trunc(fs.statSync(cssPath).mtimeMs).toString(36);
        const curTokensVer = Math.trunc(fs.statSync(tokensPath).mtimeMs).toString(36);
        assert.equal(reg.getAssetVersion('styles.css'), `${restoredStylesVer}-${curTokensVer}`);
        assert.equal(
          apiHandlers.get('GET:/styles.css')().body,
          ':root { --agy-fg: #1d1f21; }\n.panel { color: #222; }\n'
        );

        // Remove themeTokens.css too -> falls back cleanly to primaryVer only
        fs.unlinkSync(tokensPath);
        assert.equal(reg.getAssetVersion('styles.css'), restoredStylesVer);
        assert.equal(apiHandlers.get('GET:/styles.css')().body, '.panel { color: #222; }\n');

        // Falsy sharedUiDir (null and '') never throws ERR_INVALID_ARG_TYPE and serves pluginCss directly
        for (const falsySharedUi of [null, '']) {
          const falsyApi = new Map();
          const falsyReg = registerClassicUiRoutes(
            {
              page: () => {},
              api: (route, fn, method) => falsyApi.set(`${method}:${route}`, fn),
            },
            {
              webRoot,
              sharedUiDir: falsySharedUi,
              ResponseCtor: MockResponse,
              bootAssetVersion: 'bootfallback',
            }
          );
          assert.equal(falsyReg.getAssetVersion('styles.css'), restoredStylesVer);
          assert.equal(falsyApi.get('GET:/styles.css')().body, '.panel { color: #222; }\n');
        }
      } finally {
        deleteDirectorySafeSync(tmpRoot);
      }
    },
  },
];

registerOrderedTests(test, jsUnitCases, { salt: 'Test-PluginCommonJs' });
