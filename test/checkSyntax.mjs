import { execFile } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const EXCLUDED_DIRS = new Set([
  '.git',
  'dist',
  'node_modules',
  '__pycache__',
  '.pytest_cache',
  '.ruff_cache',
]);

function discoverJsFiles(rootDir, { includeShared = false } = {}) {
  const discovered = [];
  const stack = [path.resolve(rootDir)];
  while (stack.length > 0) {
    const cur = stack.pop();
    let entries;
    try {
      entries = fs.readdirSync(cur, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink()) continue;
      const full = path.join(cur, ent.name);
      if (ent.isDirectory()) {
        if (EXCLUDED_DIRS.has(ent.name)) continue;
        if (!includeShared && ent.name === 'shared') continue;
        stack.push(full);
      } else if (ent.isFile()) {
        const ext = path.extname(ent.name).toLowerCase();
        if (ext === '.js' || ext === '.mjs') {
          discovered.push(full);
        }
      }
    }
  }
  discovered.sort();
  return discovered;
}

function parseArgs(argv) {
  const targets = [];
  let concurrency = 8;
  let json = false;
  let quiet = false;
  let includeShared = false;
  let useStdin = false;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--concurrency' && i + 1 < argv.length) {
      const parsed = Number.parseInt(argv[++i], 10);
      if (Number.isFinite(parsed) && parsed > 0) {
        concurrency = parsed;
      }
    } else if (arg === '--json') {
      json = true;
    } else if (arg === '--quiet') {
      quiet = true;
    } else if (arg === '--include-shared') {
      includeShared = true;
    } else if (arg === '--stdin') {
      useStdin = true;
    } else {
      targets.push(arg);
    }
  }

  return { targets, concurrency, json, quiet, includeShared, useStdin };
}

function checkSingleFile(filePath) {
  return new Promise((resolve) => {
    execFile(process.execPath, ['--check', filePath], { windowsHide: true }, (err, _stdout, stderr) => {
      if (err) {
        const code = typeof err.code === 'number' ? err.code : 1;
        resolve({
          ok: false,
          file: filePath,
          code,
          error: String(stderr || err.message || 'Syntax check failed').trim(),
        });
      } else {
        resolve({ ok: true, file: filePath });
      }
    });
  });
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const rawTargets = [...opts.targets];

  if (opts.useStdin) {
    const stdinText = fs.readFileSync(0, 'utf8').replace(/^\uFEFF/, '').trim();
    if (stdinText) {
      if (stdinText.startsWith('[')) {
        const parsed = JSON.parse(stdinText);
        if (Array.isArray(parsed)) {
          for (const item of parsed) {
            if (typeof item === 'string' && item.trim()) rawTargets.push(item.trim());
          }
        }
      } else {
        for (const line of stdinText.split(/\r?\n/)) {
          if (line.trim()) rawTargets.push(line.trim());
        }
      }
    }
  }

  const files = [];
  const seen = new Set();
  const addFile = (p) => {
    const resolved = path.resolve(p);
    if (!seen.has(resolved)) {
      seen.add(resolved);
      files.push(resolved);
    }
  };

  if (rawTargets.length === 0) {
    for (const f of discoverJsFiles(process.cwd(), { includeShared: opts.includeShared })) {
      addFile(f);
    }
  } else {
    for (const t of rawTargets) {
      const resolved = path.resolve(t);
      let st;
      try {
        st = fs.statSync(resolved);
      } catch {
        console.error(`Target not found: ${t}`);
        process.exit(1);
      }
      if (st.isDirectory()) {
        for (const f of discoverJsFiles(resolved, { includeShared: opts.includeShared })) {
          addFile(f);
        }
      } else if (st.isFile()) {
        addFile(resolved);
      }
    }
  }

  if (files.length === 0) {
    if (!opts.quiet) {
      console.log('checkSyntax.mjs: 0 files to check.');
    }
    return;
  }

  let cursor = 0;
  const failures = [];
  const workers = Array.from({ length: Math.min(opts.concurrency, files.length) }, async () => {
    while (cursor < files.length) {
      const idx = cursor++;
      const res = await checkSingleFile(files[idx]);
      if (!res.ok) {
        failures.push(res);
      }
    }
  });
  await Promise.all(workers);

  if (failures.length > 0) {
    if (opts.json) {
      process.stdout.write(`${JSON.stringify(failures)}\n`);
    } else {
      for (const f of failures) {
        process.stderr.write(`${f.file} (exit ${f.code}): ${f.error}\n`);
      }
    }
    process.exit(1);
  }

  if (!opts.quiet) {
    console.log(`checkSyntax.mjs: checked ${files.length} file(s) OK.`);
  }
}

main().catch((err) => {
  console.error(err?.stack || String(err));
  process.exit(1);
});
