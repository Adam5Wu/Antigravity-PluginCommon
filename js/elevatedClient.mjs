import fs from 'node:fs';
import path from 'node:path';
import { StringDecoder } from 'node:string_decoder';
import { getAntigravityAppDataDir } from './dataDir.mjs';

export const REQUIRED_ELEVATED_PROTOCOL_VERSION = 2;

export const ELEVATED_EXIT_CODES = Object.freeze({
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

const OUTCOME_TO_EXIT_CODE = Object.freeze({
  CANCELLED: 1201,
  SESSION_NOT_INTERACTIVE: 1202,
  SIDECAR_UNAVAILABLE: 1203,
  RUNNER_UNAVAILABLE: 1204,
  RUNNER_INVALID: 1204,
  RUNNER_PRECONNECT_EXIT: 1204,
  SHA256_MISMATCH: 1205,
  INVALID_ARGS: 1206,
  KILLED: 1207,
  UAC_CANCELLED: 1223,
  DENIED_CLICK1: 1223,
  DENIED_UAC: 1223,
  TIMEOUT_CLICK1: 1460,
});

function mapOutcomeToExitCode(outcome) {
  return Object.hasOwn(OUTCOME_TO_EXIT_CODE, outcome) ? OUTCOME_TO_EXIT_CODE[outcome] : 1203;
}

const PARAM_KEY_RE = /^[A-Za-z0-9]+$/;
const ARRAY_PARAM_KEY_RE = /^-([A-Za-z0-9]+)$/;
const COLON_INJECTION_RE = /^-.*:/;
const CALLER_PLUGIN_RE = /^[a-z0-9-]+$/;

export function encodePowerShellWireArgs(paramsOrArray, { knownSwitches = null } = {}) {
  if (Array.isArray(paramsOrArray)) {
    const switchSet = knownSwitches instanceof Set ? knownSwitches : new Set(knownSwitches || []);
    const encoded = [];
    for (let i = 0; i < paramsOrArray.length; i += 1) {
      const rawToken = String(paramsOrArray[i] ?? '');
      const keyMatch = rawToken.match(ARRAY_PARAM_KEY_RE);
      if (!keyMatch) {
        throw new Error(`Invalid PowerShell wire parameter token '${rawToken}'.`);
      }
      const key = keyMatch[1];
      if (switchSet.has(key)) {
        encoded.push(`-${key}=true`);
        continue;
      }
      if (i + 1 >= paramsOrArray.length || paramsOrArray[i + 1] === undefined || paramsOrArray[i + 1] === null) {
        throw new Error(`Missing value for PowerShell wire parameter '-${key}'.`);
      }
      const val = String(paramsOrArray[i + 1]);
      i += 1;
      if (COLON_INJECTION_RE.test(val)) {
        throw new Error(`Disallowed colon-prefixed value for '-${key}': '${val}'.`);
      }
      encoded.push(`-${key}`, val);
    }
    return encoded;
  }

  if (!paramsOrArray || typeof paramsOrArray !== 'object') {
    throw new Error('PowerShell wire parameters must be a plain object or token array.');
  }

  const encoded = [];
  for (const [key, rawVal] of Object.entries(paramsOrArray)) {
    if (!PARAM_KEY_RE.test(key)) {
      throw new Error(`Invalid PowerShell wire parameter key '${key}'.`);
    }
    if (rawVal === undefined || rawVal === null || rawVal === false) {
      continue;
    }
    if (rawVal === true) {
      encoded.push(`-${key}=true`);
      continue;
    }
    const val = String(rawVal);
    if (COLON_INJECTION_RE.test(val)) {
      throw new Error(`Disallowed colon-prefixed value for '-${key}': '${val}'.`);
    }
    encoded.push(`-${key}`, val);
  }
  return encoded;
}

function stripBom(text) {
  return typeof text === 'string' && text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

function defaultResolveElevatedDataDir() {
  return path.join(getAntigravityAppDataDir(), 'sidecar_data', 'elevated-exec', 'broker', 'data');
}

export function inspectElevatedRuntime(dataDir, { isPidAlive } = {}) {
  const runtimePath = path.join(path.resolve(String(dataDir || '')), 'runtime.json');
  if (!fs.existsSync(runtimePath)) {
    return {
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
    };
  }

  let rt;
  try {
    rt = JSON.parse(stripBom(fs.readFileSync(runtimePath, 'utf8')));
  } catch (parseErr) {
    return {
      exists: true,
      parseError: parseErr?.message || String(parseErr),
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
    };
  }

  const port = Number(rt?.port || 0);
  const token = typeof rt?.token === 'string' ? rt.token.trim() : '';
  const pid = Number(rt?.pid || 0);
  const valid = Number.isInteger(port) && port >= 1 && port <= 65535 && Boolean(token);
  const alive = valid ? (typeof isPidAlive === 'function' ? Boolean(isPidAlive(pid)) : true) : false;

  const rawProtocolVersion = rt?.protocolVersion;
  let protocolVersion = null;
  if (rawProtocolVersion === undefined || rawProtocolVersion === null) {
    protocolVersion = 1;
  } else if (Number.isInteger(rawProtocolVersion) && rawProtocolVersion >= 1) {
    protocolVersion = rawProtocolVersion;
  }
  const protocolValid = protocolVersion !== null;
  const protocolSupported = protocolVersion === REQUIRED_ELEVATED_PROTOCOL_VERSION;
  const version = typeof rt?.version === 'string' && rt.version.trim() ? rt.version.trim() : null;

  return {
    exists: true,
    parseError: null,
    valid,
    alive,
    port,
    token,
    pid,
    protocolVersion,
    protocolValid,
    protocolSupported,
    version,
    runtimePath,
  };
}

export function createElevatedIpcClient({
  dataDirResolver = defaultResolveElevatedDataDir,
  callerPlugin = '',
  fetchImpl = globalThis.fetch,
} = {}) {
  if (callerPlugin && !CALLER_PLUGIN_RE.test(callerPlugin)) {
    throw new Error(`Invalid callerPlugin '${callerPlugin}': must match ^[a-z0-9-]+$.`);
  }
  if (typeof fetchImpl !== 'function') {
    throw new Error('A fetch implementation is required for createElevatedIpcClient.');
  }

  function resolveBrokerDir() {
    const dir = typeof dataDirResolver === 'function' ? dataDirResolver() : defaultResolveElevatedDataDir();
    if (!dir || typeof dir !== 'string') {
      throw new Error('Failed to resolve elevated-exec broker data directory.');
    }
    return path.resolve(dir);
  }

  function readRuntime() {
    const info = inspectElevatedRuntime(resolveBrokerDir());
    if (!info.exists) {
      const err = new Error('Elevated Execution broker runtime.json is missing.');
      err.exitCode = 1203;
      err.code = 1203;
      throw err;
    }
    if (info.parseError) {
      const err = new Error(`Invalid elevated-exec runtime.json: ${info.parseError}`);
      err.exitCode = 1203;
      err.code = 1203;
      throw err;
    }
    if (!info.valid) {
      const err = new Error('Elevated Execution broker runtime.json does not contain a valid port/token.');
      err.exitCode = 1203;
      err.code = 1203;
      throw err;
    }

    if (!info.protocolValid) {
      const err = new Error(
        `Elevated Execution broker reported an invalid IPC protocol version (v${REQUIRED_ELEVATED_PROTOCOL_VERSION} required). Update or restart the Elevated Execution plugin.`
      );
      err.exitCode = 1203;
      err.code = 'ELEVATED_PROTOCOL_UNSUPPORTED';
      err.detectedProtocolVersion = null;
      err.requiredProtocolVersion = REQUIRED_ELEVATED_PROTOCOL_VERSION;
      throw err;
    }

    if (!info.protocolSupported) {
      const msg =
        info.protocolVersion < REQUIRED_ELEVATED_PROTOCOL_VERSION
          ? `Elevated Execution broker is running an older IPC protocol (v${info.protocolVersion}; v${REQUIRED_ELEVATED_PROTOCOL_VERSION} required). Update the Elevated Execution plugin to v2.0.0+.`
          : `Elevated Execution broker is running a newer IPC protocol (v${info.protocolVersion}; v${REQUIRED_ELEVATED_PROTOCOL_VERSION} expected). Update the calling plugin.`;
      const err = new Error(msg);
      err.exitCode = 1203;
      err.code = 'ELEVATED_PROTOCOL_UNSUPPORTED';
      err.detectedProtocolVersion = info.protocolVersion;
      err.requiredProtocolVersion = REQUIRED_ELEVATED_PROTOCOL_VERSION;
      throw err;
    }

    return {
      port: info.port,
      token: info.token,
      pid: info.pid,
      protocolVersion: info.protocolVersion,
      version: info.version,
      runtimePath: info.runtimePath,
    };
  }

  async function request({
    mode = 'ScriptText',
    script,
    args = [],
    workDir,
    reason,
    encoding = 'auto',
    normalWindow = false,
    targetMeta = null,
    sourceMeta = null,
    onEvent = null,
  } = {}) {
    const rt = readRuntime();
    const url = `http://127.0.0.1:${rt.port}/ipc/requests`;
    const body = {
      protocolVersion: 2,
      ...(callerPlugin ? { callerPlugin } : {}),
      mode,
      reason,
      ...(mode === 'FilePath' ? {} : { script }),
      args: Array.isArray(args) ? args : [],
      workDir,
      encoding,
      normalWindow: Boolean(normalWindow),
      targetMeta,
      sourceMeta,
    };

    const resp = await fetchImpl(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${rt.token}`,
        'Content-Type': 'application/json; charset=utf-8',
        Accept: 'text/event-stream',
      },
      body: JSON.stringify(body),
    });

    if (!resp.ok) {
      let errJson = null;
      try {
        errJson = await resp.json();
      } catch {}
      const err = new Error(
        errJson?.message || errJson?.error || `elevated-exec returned HTTP ${resp.status}`
      );
      err.httpStatus = resp.status;
      err.outcome = errJson?.outcome || null;
      err.exitCode = errJson?.exitCode ?? null;
      throw err;
    }

    const stdoutLines = [];
    const stderrLines = [];
    let finalOutcome = null;
    let currentEvent = 'message';
    let dataLines = [];
    const decoder = new StringDecoder('utf8');
    let lineBuf = '';

    const processLine = (rawLine) => {
      const line = rawLine.replace(/\r$/, '');
      if (line === '') {
        if (dataLines.length > 0) {
          const payloadStr = dataLines.join('\n');
          dataLines = [];
          let payload = null;
          let parsedOk = false;
          try {
            payload = JSON.parse(payloadStr);
            parsedOk = true;
          } catch {
            payload = { text: payloadStr };
          }
          if (typeof onEvent === 'function') {
            onEvent(currentEvent, payload);
          }
          if (currentEvent === 'stdout' && payload?.text != null) {
            for (const l of String(payload.text).split(/\r?\n/)) {
              if (l) stdoutLines.push(l);
            }
          } else if (currentEvent === 'stderr' && payload?.text != null) {
            for (const l of String(payload.text).split(/\r?\n/)) {
              if (l) stderrLines.push(l);
            }
          } else if (currentEvent === 'outcome' || (currentEvent === 'done' && !finalOutcome)) {
            if (parsedOk && payload !== null && typeof payload === 'object' && !Array.isArray(payload)) {
              const rawOutcome = typeof payload.outcome === 'string' ? payload.outcome.trim() : '';
              const hasValidOutcome = rawOutcome.length > 0;
              const hasValidExitCode = Number.isInteger(payload.exitCode);
              const hasBadExitCode =
                payload.exitCode !== undefined && payload.exitCode !== null && !hasValidExitCode;
              if (!hasBadExitCode && (hasValidOutcome || hasValidExitCode)) {
                finalOutcome = {
                  ...payload,
                  ...(hasValidOutcome ? { outcome: rawOutcome } : {}),
                };
              }
            }
          }
        }
        currentEvent = 'message';
        return;
      }
      if (line.startsWith(':')) return;
      if (line.startsWith('event:')) {
        currentEvent = line.slice(6).trim();
      } else if (line.startsWith('data:')) {
        dataLines.push(line.slice(5).trimStart());
      }
    };

    if (resp.body && typeof resp.body.getReader === 'function') {
      const reader = resp.body.getReader();
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        lineBuf += decoder.write(Buffer.from(value));
        const parts = lineBuf.split('\n');
        lineBuf = parts.pop() || '';
        for (const part of parts) processLine(part);
      }
      lineBuf += decoder.end();
      if (lineBuf) {
        for (const part of lineBuf.split('\n')) processLine(part);
      }
      processLine('');
    } else {
      const fullText = await resp.text();
      for (const part of fullText.split('\n')) processLine(part);
      processLine('');
    }

    if (finalOutcome == null) {
      return {
        ok: false,
        outcome: 'SIDECAR_UNAVAILABLE',
        exitCode: 1203,
        message: 'IPC SSE stream ended before receiving an outcome event.',
        stdoutLines,
        stderrLines,
      };
    }

    const hasIntExit = Number.isInteger(finalOutcome.exitCode);
    const outcome = finalOutcome.outcome || (finalOutcome.exitCode === 0 ? 'COMPLETED' : 'FAILED');
    const exitCode = hasIntExit
      ? finalOutcome.exitCode
      : outcome === 'COMPLETED'
        ? 0
        : mapOutcomeToExitCode(outcome);
    return {
      ok: outcome === 'COMPLETED' && exitCode === 0,
      outcome,
      exitCode,
      message: finalOutcome.message || '',
      stdoutLines,
      stderrLines,
    };
  }

  return {
    readRuntime,
    request,
  };
}
