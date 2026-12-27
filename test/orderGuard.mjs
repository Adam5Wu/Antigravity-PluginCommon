import crypto from 'node:crypto';

const VALID_MODES = new Set(['shuffle', 'reverse', 'canonical']);
const MAX_INT32 = 2147483647;
let printedStandaloneBanner = false;

function normalizeMode(raw) {
  if (raw === undefined || raw === null || String(raw).trim() === '') {
    return 'shuffle';
  }
  const norm = String(raw).trim().toLowerCase();
  if (!VALID_MODES.has(norm)) {
    throw new Error(`Invalid test order mode '${raw}'. Expected shuffle, reverse, or canonical.`);
  }
  return norm;
}

function parseSeed(raw) {
  if (raw === undefined || raw === null || String(raw).trim() === '') {
    return null;
  }
  const text = String(raw).trim();
  if (!/^\d+$/.test(text)) {
    throw new Error(`Invalid test order seed '${raw}'. Expected positive Int32 in [1..${MAX_INT32}].`);
  }
  const num = Number.parseInt(text, 10);
  if (!Number.isSafeInteger(num) || num < 1 || num > MAX_INT32) {
    throw new Error(`Invalid test order seed '${raw}'. Expected positive Int32 in [1..${MAX_INT32}].`);
  }
  return num;
}

export function resolveTestOrder(env = process.env) {
  const envMap = env ?? process.env;
  const mode = normalizeMode(envMap.AGY_TEST_ORDER);
  const existingSeed = parseSeed(envMap.AGY_TEST_SEED);
  const hadSeed = existingSeed !== null;
  const seed = hadSeed ? existingSeed : crypto.randomInt(1, MAX_INT32 + 1);

  if (envMap === process.env && !hadSeed) {
    process.env.AGY_TEST_ORDER = mode;
    process.env.AGY_TEST_SEED = String(seed);
    if (!printedStandaloneBanner) {
      printedStandaloneBanner = true;
      console.log(`[ORDER] Mode=${mode} Seed=${seed} (replay: -Order ${mode} -OrderSeed ${seed})`);
    }
  }

  return { mode, seed };
}

function createMulberry32(seed32) {
  let state = seed32 >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function deriveSaltedSeed32(seed, salt) {
  const digest = crypto
    .createHash('sha256')
    .update(`${seed}:${salt == null ? '' : String(salt)}`)
    .digest();
  return digest.readUInt32LE(0);
}

export function orderItems(items, { mode, seed, salt = '' } = {}) {
  const list = Array.isArray(items) ? [...items] : Array.from(items || []);
  const resolved = mode == null || seed == null ? resolveTestOrder(process.env) : null;
  const effMode = mode != null ? normalizeMode(mode) : resolved.mode;
  const effSeed = seed != null ? parseSeed(seed) : resolved.seed;
  if (effSeed === null) {
    throw new Error('Test order seed must be a positive Int32.');
  }

  if (list.length <= 1 || effMode === 'canonical') {
    return list;
  }
  if (effMode === 'reverse') {
    return list.reverse();
  }

  const nextFloat = createMulberry32(deriveSaltedSeed32(effSeed, salt));
  for (let i = list.length - 1; i > 0; i -= 1) {
    const j = Math.floor(nextFloat() * (i + 1));
    const tmp = list[i];
    list[i] = list[j];
    list[j] = tmp;
  }
  return list;
}

function extractCaseOptions(testCase) {
  const opts = testCase?.options && typeof testCase.options === 'object' ? { ...testCase.options } : {};
  for (const key of ['skip', 'todo', 'only', 'timeout', 'concurrency', 'signal']) {
    if (testCase && testCase[key] !== undefined && opts[key] === undefined) {
      opts[key] = testCase[key];
    }
  }
  return Object.keys(opts).length > 0 ? opts : null;
}

export async function runOrderedSubtests(t, cases, { salt = '', mode, seed } = {}) {
  const ordered = orderItems(cases, { mode, seed, salt });
  for (const testCase of ordered) {
    const opts = extractCaseOptions(testCase);
    if (opts) {
      await t.test(testCase.name, opts, testCase.fn);
    } else {
      await t.test(testCase.name, testCase.fn);
    }
  }
}

export function registerOrderedTests(testFn, cases, { salt = '', mode, seed } = {}) {
  const ordered = orderItems(cases, { mode, seed, salt });
  for (const testCase of ordered) {
    const opts = extractCaseOptions(testCase);
    if (opts) {
      testFn(testCase.name, opts, testCase.fn);
    } else {
      testFn(testCase.name, testCase.fn);
    }
  }
}
