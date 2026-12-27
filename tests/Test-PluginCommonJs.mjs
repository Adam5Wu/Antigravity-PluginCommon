import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

import {
  createSidecarApp,
  isEntrypoint,
  jsonError,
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
  const lifecycle = createSidecarApp({
    createApp: () => ({
      run: () => events.push('run'),
      stop: () => events.push('app.stop'),
    }),
    registerRoutes: () => events.push('routes'),
    onStart: () => events.push('onStart'),
    onShutdown: () => events.push('onShutdown'),
    cleanup: () => events.push('cleanup'),
  });

  assert.deepEqual(events, []);
  const { stop } = await lifecycle.start();
  assert.deepEqual(events, ['routes', 'onStart', 'run']);

  await stop('test');
  await stop('test-repeat');
  assert.deepEqual(events, ['routes', 'onStart', 'run', 'onShutdown', 'cleanup', 'app.stop']);

  const detach = registerShutdownHandlers(() => {});
  assert.equal(typeof detach, 'function');
  detach();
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
  assert.equal(ELEVATED_EXIT_CODES[0], 'OK');
  assert.equal(ELEVATED_EXIT_CODES[1201], 'CANCELLED');
  assert.equal(ELEVATED_EXIT_CODES[1202], 'PREFLIGHT_FAILED');
  assert.equal(ELEVATED_EXIT_CODES[1203], 'INVALID_REQUEST');
  assert.equal(ELEVATED_EXIT_CODES[1204], 'RUNNER_UNAVAILABLE');
  assert.equal(ELEVATED_EXIT_CODES[1205], 'EXECUTION_FAILED');
  assert.equal(ELEVATED_EXIT_CODES[1206], 'TIMEOUT');
  assert.equal(ELEVATED_EXIT_CODES[1207], 'BROKER_BUSY');
  assert.equal(ELEVATED_EXIT_CODES[1460], 'UAC_TIMEOUT');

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
      JSON.stringify({ port: 45123, token: 'tok-xyz', pid: process.pid })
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
    assert.equal(capturedReq.body.protocolVersion, 1);
    assert.equal(capturedReq.body.callerPlugin, 'cached-ram-build');
    assert.equal(res.ok, true);
    assert.equal(res.exitCode, 0);
    assert.deepEqual(res.stdoutLines, ['line one', 'line two']);
    assert.equal(seenEvents.length, 3);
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
];

registerOrderedTests(test, jsUnitCases, { salt: 'Test-PluginCommonJs' });
