import fs from 'node:fs';
import path from 'node:path';

function assertSafeTargetPath(targetPath) {
  if (targetPath == null) {
    throw new Error(`Refusing to delete drive root or empty path: '${targetPath}'`);
  }
  const trimmed = String(targetPath).trim();
  const norm = trimmed.replace(/\//g, '\\');
  const normNoTrail = norm.replace(/\\+$/, '');
  const withoutDevicePrefix = normNoTrail.replace(/^\\\\[?.]\\(?:UNC\\)?/i, (m) => (/UNC\\$/i.test(m) ? '\\\\' : ''));
  const collapsed = withoutDevicePrefix ? path.win32.normalize(withoutDevicePrefix) : '';
  const resolved = collapsed ? path.win32.resolve(collapsed) : '';
  if (
    !trimmed ||
    /^[\\/]*\.{0,2}[\\/]*$/.test(norm) ||
    /^[\\/]*\.{0,2}[\\/]*$/.test(collapsed) ||
    /^\\\\[?.](?:\\UNC)?$/i.test(normNoTrail) ||
    /^\\\\[?.]\\Volume\{[^}]+\}$/i.test(normNoTrail) ||
    /^Volume\{[^}]+\}[\\/]*$/i.test(collapsed) ||
    /^[A-Za-z]:(?:\.{0,2}[\\/]*)$/.test(withoutDevicePrefix) ||
    /^[A-Za-z]:(?:\.{0,2}[\\/]*)$/.test(collapsed) ||
    /^[A-Za-z]:[\\/]*$/.test(resolved) ||
    /^\\\\[^\\]+(?:\\[^\\]+)?\\?$/.test(withoutDevicePrefix) ||
    /^\\\\[^\\]+(?:\\[^\\]+)?\\?$/.test(collapsed)
  ) {
    throw new Error(`Refusing to delete drive root or empty path: '${targetPath}'`);
  }
  return trimmed;
}

function sleepSync(ms) {
  if (ms <= 0) return;
  try {
    const sab = new SharedArrayBuffer(4);
    const view = new Int32Array(sab);
    Atomics.wait(view, 0, 0, ms);
  } catch {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      // Fallback spin for runtimes without SharedArrayBuffer
    }
  }
}

function unlinkReparsePointSync(trimmed) {
  try {
    fs.rmdirSync(trimmed);
    return true;
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    try {
      fs.unlinkSync(trimmed);
      return true;
    } catch (err2) {
      if (err2?.code === 'ENOENT') return false;
      if (err2?.code === 'EPERM' || err2?.code === 'EACCES') {
        try { fs.chmodSync(trimmed, 0o666); } catch {}
        try {
          fs.rmdirSync(trimmed);
          return true;
        } catch (err3) {
          if (err3?.code === 'ENOENT') return false;
          try {
            fs.unlinkSync(trimmed);
            return true;
          } catch (err4) {
            if (err4?.code === 'ENOENT') return false;
            throw err4;
          }
        }
      }
      throw err2;
    }
  }
}

function unlinkFileSync(trimmed) {
  try {
    fs.unlinkSync(trimmed);
    return true;
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    if (err?.code === 'EPERM' || err?.code === 'EACCES') {
      try { fs.chmodSync(trimmed, 0o666); } catch {}
      try {
        fs.unlinkSync(trimmed);
        return true;
      } catch (err2) {
        if (err2?.code === 'ENOENT') return false;
        throw err2;
      }
    }
    throw err;
  }
}

function rmdirWithRetrySync(trimmed, retries, retryDelayMs) {
  let lastErr = null;
  const attempts = Math.max(1, retries);
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    try {
      fs.rmdirSync(trimmed);
      return true;
    } catch (err) {
      if (err?.code === 'ENOENT') return false;
      lastErr = err;
      if (err?.code === 'EPERM' || err?.code === 'EACCES') {
        try { fs.chmodSync(trimmed, 0o777); } catch {}
      }
      if (attempt < attempts && (err?.code === 'EBUSY' || err?.code === 'EPERM' || err?.code === 'EACCES' || err?.code === 'ENOTEMPTY')) {
        sleepSync(retryDelayMs * attempt);
        continue;
      }
      throw err;
    }
  }
  throw lastErr;
}

export function deleteDirectorySafeSync(targetPath, { retries = 3, retryDelayMs = 50 } = {}) {
  if (targetPath == null) return false;
  const trimmed = String(targetPath).trim();
  if (!trimmed) {
    throw new Error(`Refusing to delete drive root or empty path: '${targetPath}'`);
  }
  assertSafeTargetPath(trimmed);

  let st;
  try {
    st = fs.lstatSync(trimmed);
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }

  // Never descend into NTFS junctions or symlinks — unlink only the reparse point.
  if (st.isSymbolicLink()) {
    return unlinkReparsePointSync(trimmed);
  }

  if (!st.isDirectory()) {
    return unlinkFileSync(trimmed);
  }

  let entries;
  try {
    entries = fs.readdirSync(trimmed, { withFileTypes: true });
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }

  for (const ent of entries) {
    deleteDirectorySafeSync(path.join(trimmed, ent.name), { retries, retryDelayMs });
  }

  return rmdirWithRetrySync(trimmed, retries, retryDelayMs);
}

export function emptyDirectoryReparseSafeSync(
  dirPath,
  { excludeNames = [], ensureExists = false, deleteFile = false, retries = 3, retryDelayMs = 50 } = {}
) {
  const trimmed = assertSafeTargetPath(dirPath);
  let st;
  try {
    st = fs.lstatSync(trimmed);
  } catch (err) {
    if (err?.code === 'ENOENT') {
      if (ensureExists) {
        fs.mkdirSync(trimmed, { recursive: true });
      }
      return false;
    }
    throw err;
  }

  if (st.isSymbolicLink()) {
    throw new Error(`Refusing to clear contents of reparse point '${dirPath}'.`);
  }
  if (!st.isDirectory()) {
    if (deleteFile) {
      unlinkFileSync(trimmed);
      if (ensureExists) {
        fs.mkdirSync(trimmed, { recursive: true });
      }
      return true;
    }
    throw new Error(`Expected directory at '${dirPath}', found regular file.`);
  }

  const excludeSet = new Set(
    (Array.isArray(excludeNames) ? excludeNames : []).map((n) => String(n).toLowerCase())
  );

  const entries = fs.readdirSync(trimmed, { withFileTypes: true });
  let removedAny = false;
  for (const ent of entries) {
    if (excludeSet.has(ent.name.toLowerCase())) {
      continue;
    }
    if (deleteDirectorySafeSync(path.join(trimmed, ent.name), { retries, retryDelayMs })) {
      removedAny = true;
    }
  }
  return removedAny;
}

export async function deleteDirectorySafe(targetPath, opts = {}) {
  return deleteDirectorySafeSync(targetPath, opts);
}

export async function emptyDirectoryReparseSafe(dirPath, opts = {}) {
  return emptyDirectoryReparseSafeSync(dirPath, opts);
}
