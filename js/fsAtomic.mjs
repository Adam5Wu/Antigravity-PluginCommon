import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const RETRYABLE_RENAME_CODES = new Set(['EPERM', 'EACCES', 'EBUSY']);

function makeTempPath(resolvedTarget) {
  return `${resolvedTarget}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`;
}

export function writeFileAtomicSync(targetPath, content, { encoding = 'utf8', ensureDir = false } = {}) {
  const resolved = path.resolve(targetPath);
  if (ensureDir) {
    fs.mkdirSync(path.dirname(resolved), { recursive: true });
  }
  const tmpPath = makeTempPath(resolved);
  const writeEncoding = typeof content === 'string' ? encoding : undefined;
  try {
    fs.writeFileSync(tmpPath, content, writeEncoding);
    fs.renameSync(tmpPath, resolved);
  } catch (err) {
    try {
      fs.unlinkSync(tmpPath);
    } catch (unlinkErr) {
      if (unlinkErr?.code !== 'ENOENT') {
        // Ignore cleanup errors after original failure
      }
    }
    throw err;
  }
}

export async function writeFileAtomicAsync(
  targetPath,
  content,
  { encoding = 'utf8', ensureDir = false, maxAttempts = 6, retryDelayMs = 20 } = {}
) {
  const resolved = path.resolve(targetPath);
  if (ensureDir) {
    await fs.promises.mkdir(path.dirname(resolved), { recursive: true });
  }
  const tmpPath = makeTempPath(resolved);
  const writeEncoding = typeof content === 'string' ? encoding : undefined;
  const attempts = Math.max(1, Number(maxAttempts) || 1);
  try {
    await fs.promises.writeFile(tmpPath, content, writeEncoding);
    let lastErr = null;
    for (let attempt = 1; attempt <= attempts; attempt += 1) {
      try {
        await fs.promises.rename(tmpPath, resolved);
        return;
      } catch (err) {
        lastErr = err;
        if (!RETRYABLE_RENAME_CODES.has(err?.code) || attempt >= attempts) {
          throw err;
        }
        if (retryDelayMs > 0) {
          await new Promise((resolve) => setTimeout(resolve, retryDelayMs * attempt));
        }
      }
    }
    throw lastErr;
  } catch (err) {
    try {
      await fs.promises.unlink(tmpPath);
    } catch (unlinkErr) {
      if (unlinkErr?.code !== 'ENOENT') {
        // Ignore cleanup errors after original failure
      }
    }
    throw err;
  }
}

export function writeJsonAtomicSync(
  targetPath,
  obj,
  { indent = 2, trailingNewline = false, ensureDir = false } = {}
) {
  const jsonText = `${JSON.stringify(obj, null, indent)}${trailingNewline ? '\n' : ''}`;
  writeFileAtomicSync(targetPath, jsonText, { encoding: 'utf8', ensureDir });
}
