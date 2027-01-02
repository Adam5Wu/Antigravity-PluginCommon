import { execFile } from 'node:child_process';
import os from 'node:os';
import path from 'node:path';

const RESERVED_WIN_NAMES_RE = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i;
const RESERVED_RAMROOT_DIRS_RE = /^(builds|cache|temp|plugins|tests)$/i;
const SIDECAR_DATA_PLUGIN_RE = /(?:^|[\\/])sidecar_data[\\/]([^\\/]+)(?:[\\/]|$)/i;

export function getAntigravityAppDataDir({ env = process.env, homeDir = os.homedir() } = {}) {
  const override = typeof env?.ANTIGRAVITY_APP_DATA_DIR === 'string' ? env.ANTIGRAVITY_APP_DATA_DIR.trim() : '';
  if (override) {
    return path.resolve(override);
  }
  return path.join(homeDir, '.gemini', 'antigravity');
}

export function isForeignSidecarDataDir(exeDataDir, pluginId) {
  if (typeof exeDataDir !== 'string' || !exeDataDir.trim()) {
    return false;
  }
  if (typeof pluginId !== 'string' || !pluginId.trim()) {
    return false;
  }
  const norm = path.resolve(exeDataDir.trim()).replace(/[\\/]+$/, '');
  const match = SIDECAR_DATA_PLUGIN_RE.exec(norm);
  return Boolean(match && match[1].toLowerCase() !== pluginId.trim().toLowerCase());
}

export function resolveOwnSidecarDataDir({ pluginId, sidecarName, env = process.env, homeDir = os.homedir() } = {}) {
  if (!pluginId || typeof pluginId !== 'string' || !pluginId.trim()) {
    throw new Error('pluginId is required.');
  }
  if (!sidecarName || typeof sidecarName !== 'string' || !sidecarName.trim()) {
    throw new Error('sidecarName is required.');
  }
  const exeDataDir =
    typeof env?.ANTIGRAVITY_EXECUTABLE_DATA_DIR === 'string' ? env.ANTIGRAVITY_EXECUTABLE_DATA_DIR.trim() : '';
  if (exeDataDir && !isForeignSidecarDataDir(exeDataDir, pluginId)) {
    return path.resolve(exeDataDir);
  }
  return path.join(
    getAntigravityAppDataDir({ env, homeDir }),
    'sidecar_data',
    pluginId.trim(),
    sidecarName.trim(),
    'data'
  );
}

export function resolveCrbDataDir({ overrideDir = null, env = process.env, homeDir = os.homedir() } = {}) {
  const explicitOverride = typeof overrideDir === 'string' ? overrideDir.trim() : '';
  if (explicitOverride) {
    return path.resolve(explicitOverride);
  }
  // Test-harness-only override; NEVER reads ANTIGRAVITY_EXECUTABLE_DATA_DIR.
  const envOverride =
    typeof env?.CACHED_RAM_BUILD_DATA_DIR === 'string' ? env.CACHED_RAM_BUILD_DATA_DIR.trim() : '';
  if (envOverride) {
    return path.resolve(envOverride);
  }
  return path.join(
    getAntigravityAppDataDir({ env, homeDir }),
    'sidecar_data',
    'cached-ram-build',
    'manager',
    'data'
  );
}

export function isWindowsReservedName(name) {
  if (typeof name !== 'string') {
    return false;
  }
  const trimmed = name.trim();
  if (!trimmed) {
    return false;
  }
  const stem = trimmed.split('.')[0];
  return RESERVED_WIN_NAMES_RE.test(stem);
}

function invalidRootSubfolderError(message) {
  const err = new Error(message);
  err.httpStatus = 400;
  err.code = 'INVALID_ROOT_SUBFOLDER';
  return err;
}

export function validateRootSubfolder(raw) {
  if (raw === null || raw === undefined || raw === '') {
    return '';
  }
  if (typeof raw !== 'string') {
    throw invalidRootSubfolderError('rootSubfolder must be a string.');
  }
  if (/\s/.test(raw)) {
    throw invalidRootSubfolderError(`Invalid rootSubfolder '${raw}': whitespace is not allowed.`);
  }
  if (raw.includes(':')) {
    throw invalidRootSubfolderError(`Invalid rootSubfolder '${raw}': drive letters and colons are not allowed.`);
  }
  if (raw.startsWith('\\') || raw.startsWith('/') || raw.endsWith('\\') || raw.endsWith('/')) {
    throw invalidRootSubfolderError(
      `Invalid rootSubfolder '${raw}': leading/trailing slashes and UNC paths are not allowed.`
    );
  }

  const norm = raw.replace(/\//g, '\\');
  if (norm.includes('\\\\')) {
    throw invalidRootSubfolderError(`Invalid rootSubfolder '${raw}': empty path segments are not allowed.`);
  }

  const segments = norm.split('\\');
  if (RESERVED_RAMROOT_DIRS_RE.test(segments[0])) {
    throw invalidRootSubfolderError(
      `Invalid rootSubfolder '${raw}': '${segments[0]}' is a reserved top-level RAMDisk folder name.`
    );
  }

  for (const seg of segments) {
    if (!seg || /^\.+$/.test(seg)) {
      throw invalidRootSubfolderError(
        `Invalid rootSubfolder '${raw}': empty, '.', '..', or dot-only segments are not allowed.`
      );
    }
    if (/[\x00-\x1f<>:"|?*]/.test(seg) || seg.endsWith('.')) {
      throw invalidRootSubfolderError(`Invalid rootSubfolder '${raw}': invalid Windows path characters.`);
    }
    if (isWindowsReservedName(seg)) {
      throw invalidRootSubfolderError(
        `Invalid rootSubfolder '${raw}': Windows reserved device name '${seg}' is not allowed.`
      );
    }
  }

  return segments.join('\\');
}

export function sanitizeCrbUserKey(username, userSid = '') {
  const rawUser = username == null ? '' : String(username).trim().toLowerCase();
  let safeUser = rawUser.replace(/[^a-z0-9._-]+/g, '_').replace(/^[._]+|[._]+$/g, '');
  if (!safeUser || /^\.+$/.test(safeUser)) {
    safeUser = 'user';
  }
  if (isWindowsReservedName(safeUser)) {
    safeUser = `u_${safeUser}`;
  }

  const sidStr = userSid == null ? '' : String(userSid).trim();
  const sidMatch = sidStr.match(/-(\d+)$/);
  const rid = sidMatch ? sidMatch[1] : '0';

  return `${safeUser}_${rid}`;
}

let cachedUserSid = null;

export function getCachedUserSid() {
  return cachedUserSid || '';
}

function resolveUserSidStrict(execFileImpl, timeoutMs) {
  return new Promise((resolve, reject) => {
    execFileImpl(
      'whoami.exe',
      ['/user', '/fo', 'csv', '/nh'],
      { timeout: timeoutMs, windowsHide: true },
      (err, stdout, stderr) => {
        if (err) {
          reject(new Error(`whoami.exe failed: ${String(stderr || err.message || err).trim()}`));
          return;
        }
        const match = String(stdout || '').match(/"(S-1-[0-9-]+)"/);
        if (!match) {
          reject(new Error('whoami.exe did not return a valid Windows user SID.'));
          return;
        }
        resolve(match[1]);
      }
    );
  });
}

// Fail-closed ACL hardening: throws if whoami.exe or icacls.exe fails or exits non-zero.
export async function hardenDataDirAcls(
  dirPath,
  { whoamiTimeoutMs = 10000, icaclsTimeoutMs = 15000, execFileImpl = execFile } = {}
) {
  const sid =
    execFileImpl === execFile && cachedUserSid
      ? cachedUserSid
      : await resolveUserSidStrict(execFileImpl, whoamiTimeoutMs);
  if (execFileImpl === execFile && sid) {
    cachedUserSid = sid;
  }
  await new Promise((resolve, reject) => {
    execFileImpl(
      'icacls.exe',
      [
        dirPath,
        '/inheritance:r',
        '/grant:r',
        '*S-1-5-18:(OI)(CI)F',
        '*S-1-5-32-544:(OI)(CI)F',
        `*${sid}:(OI)(CI)F`,
      ],
      { timeout: icaclsTimeoutMs, windowsHide: true },
      (err, _stdout, stderr) => {
        if (err) {
          reject(
            new Error(
              `icacls.exe ACL hardening failed for '${dirPath}': ${String(stderr || err.message || err).trim()}`
            )
          );
          return;
        }
        resolve();
      }
    );
  });
}
