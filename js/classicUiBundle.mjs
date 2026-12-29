import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const realpathNative = fs.realpathSync.native || fs.realpathSync;

const VALID_GLOBAL_IDENTIFIER = /^[A-Za-z_$][A-Za-z0-9_$]*$/;
const RESERVED_GLOBAL_NAMES = new Set([
  'arguments',
  'await',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'debugger',
  'default',
  'delete',
  'do',
  'else',
  'enum',
  'eval',
  'export',
  'extends',
  'false',
  'finally',
  'for',
  'function',
  'if',
  'implements',
  'import',
  'in',
  'instanceof',
  'interface',
  'let',
  'new',
  'null',
  'package',
  'private',
  'protected',
  'public',
  'return',
  'static',
  'super',
  'switch',
  'this',
  'throw',
  'true',
  'try',
  'typeof',
  'var',
  'void',
  'while',
  'with',
  'yield',
]);

const REGEX_PREFIX_KEYWORDS = new Set([
  'return',
  'case',
  'throw',
  'in',
  'of',
  'typeof',
  'void',
  'delete',
  'new',
  'yield',
  'await',
  'else',
  'do',
]);

const REGEX_PREFIX_PUNCT = new Set([
  '(',
  '[',
  '{',
  ',',
  ';',
  ':',
  '=',
  '!',
  '?',
  '&',
  '|',
  '^',
  '~',
  '+',
  '-',
  '*',
  '/',
  '%',
  '<',
  '>',
  '=>',
  '==',
  '===',
  '!=',
  '!==',
  '<=',
  '>=',
  '&&',
  '||',
  '??',
  '<<',
  '>>',
  '>>>',
  '**',
  '...',
  '+=',
  '-=',
  '*=',
  '/=',
  '%=',
  '**=',
  '<<=',
  '>>=',
  '>>>=',
  '&=',
  '|=',
  '^=',
  '&&=',
  '||=',
  '??=',
]);

const MULTI_CHAR_PUNCT = [
  '>>>=',
  '===',
  '!==',
  '>>>',
  '<<=',
  '>>=',
  '**=',
  '&&=',
  '||=',
  '??=',
  '...',
  '=>',
  '++',
  '--',
  '**',
  '<<',
  '>>',
  '<=',
  '>=',
  '==',
  '!=',
  '&&',
  '||',
  '??',
  '?.',
  '+=',
  '-=',
  '*=',
  '/=',
  '%=',
  '&=',
  '|=',
  '^=',
];

const CONTINUATION_PREV_PUNCT = new Set([
  '=',
  '+',
  '-',
  '*',
  '/',
  '%',
  '**',
  '&&',
  '||',
  '??',
  '?',
  ':',
  '.',
  '?.',
  '=>',
  '<',
  '>',
  '<=',
  '>=',
  '==',
  '!=',
  '===',
  '!==',
  '&',
  '|',
  '^',
  '<<',
  '>>',
  '>>>',
  ',',
  '!',
  '~',
  '+=',
  '-=',
  '*=',
  '/=',
  '%=',
  '**=',
  '<<=',
  '>>=',
  '>>>=',
  '&=',
  '|=',
  '^=',
  '&&=',
  '||=',
  '??=',
]);

const CONTINUATION_PREV_KEYWORDS = new Set([
  'typeof',
  'void',
  'delete',
  'await',
  'new',
  'in',
  'instanceof',
]);

const CONTINUATION_NEXT_PUNCT = new Set([
  '.',
  '?.',
  '(',
  '[',
  '+',
  '-',
  '*',
  '/',
  '%',
  '**',
  '&&',
  '||',
  '??',
  '?',
  ':',
  '<',
  '>',
  '<=',
  '>=',
  '==',
  '!=',
  '===',
  '!==',
  '&',
  '|',
  '^',
  '<<',
  '>>',
  '>>>',
  ',',
]);

const CONTINUATION_NEXT_KEYWORDS = new Set(['in', 'instanceof']);

function canonicalPathKey(realPath) {
  return process.platform === 'win32' ? realPath.toLowerCase() : realPath;
}

function normalizeAllowedRoots(allowedRoots) {
  if (!Array.isArray(allowedRoots) || allowedRoots.length === 0) {
    throw new TypeError('buildClassicUiBundle requires a non-empty allowedRoots array.');
  }
  const seen = new Set();
  const normalized = [];
  for (const rawRoot of allowedRoots) {
    if (typeof rawRoot !== 'string' || !rawRoot.trim()) {
      throw new TypeError('allowedRoots entries must be non-empty directory path strings.');
    }
    const resolved = path.resolve(rawRoot);
    let realRoot;
    let stat;
    try {
      realRoot = realpathNative(resolved);
      stat = fs.statSync(realRoot);
    } catch (err) {
      throw new Error(`allowedRoots directory does not exist: '${rawRoot}' (${err.message})`);
    }
    if (!stat.isDirectory()) {
      throw new Error(`allowedRoots entry is not a directory: '${rawRoot}' -> '${realRoot}'`);
    }
    const key = canonicalPathKey(realRoot);
    if (seen.has(key)) continue;
    seen.add(key);
    const prefix = key.endsWith(path.sep) ? key : `${key}${path.sep}`;
    normalized.push({ realPath: realRoot, key, prefix });
  }
  return normalized;
}

function isWithinAllowedRoots(targetKey, normalizedRoots) {
  return normalizedRoots.some((root) => targetKey === root.key || targetKey.startsWith(root.prefix));
}

function isValidJsModuleExt(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  return ext === '.js' || ext === '.mjs';
}

function resolveEntryPath(entryPath, normalizedRoots) {
  if (typeof entryPath !== 'string' || !entryPath.trim()) {
    throw new TypeError('buildClassicUiBundle requires a non-empty entryPath string.');
  }
  const resolved = path.resolve(entryPath);
  let realEntry;
  let stat;
  try {
    realEntry = realpathNative(resolved);
    stat = fs.statSync(realEntry);
  } catch (err) {
    throw new Error(`entryPath does not exist: '${entryPath}' (${err.message})`);
  }
  if (!stat.isFile()) {
    throw new Error(`entryPath is not a file: '${entryPath}' -> '${realEntry}'`);
  }
  if (!isValidJsModuleExt(realEntry)) {
    throw new Error(`entryPath must be a .js or .mjs file: '${realEntry}'`);
  }
  const key = canonicalPathKey(realEntry);
  if (!isWithinAllowedRoots(key, normalizedRoots)) {
    throw new Error(`entryPath resolves outside allowedRoots: '${entryPath}' -> '${realEntry}'`);
  }
  return { realPath: realEntry, key, mtimeMs: stat.mtimeMs };
}

function resolveModuleTarget(specifier, fromFilePath, line, normalizedRoots) {
  if (typeof specifier !== 'string' || (!specifier.startsWith('./') && !specifier.startsWith('../'))) {
    throw new Error(
      `${fromFilePath}:${line}: Unsupported non-relative module specifier '${specifier}'`,
    );
  }
  const candidate = path.resolve(path.dirname(fromFilePath), specifier);
  let realTarget;
  let stat;
  try {
    realTarget = realpathNative(candidate);
    stat = fs.statSync(realTarget);
  } catch (err) {
    throw new Error(
      `${fromFilePath}:${line}: Cannot resolve module '${specifier}' -> '${candidate}' (${err.message})`,
    );
  }
  if (!stat.isFile()) {
    throw new Error(
      `${fromFilePath}:${line}: Module specifier '${specifier}' does not resolve to a file: '${realTarget}'`,
    );
  }
  if (!isValidJsModuleExt(realTarget)) {
    throw new Error(
      `${fromFilePath}:${line}: Module specifier '${specifier}' must resolve to a .js or .mjs file: '${realTarget}'`,
    );
  }
  const key = canonicalPathKey(realTarget);
  if (!isWithinAllowedRoots(key, normalizedRoots)) {
    throw new Error(
      `${fromFilePath}:${line}: Module specifier '${specifier}' resolves outside allowedRoots: '${realTarget}'`,
    );
  }
  return { realPath: realTarget, key, mtimeMs: stat.mtimeMs };
}

function decodeStringLiteral(raw, filePath, line) {
  const inner = raw.slice(1, -1);
  let out = '';
  for (let i = 0; i < inner.length; i += 1) {
    const ch = inner[i];
    if (ch !== '\\') {
      out += ch;
      continue;
    }
    i += 1;
    if (i >= inner.length) break;
    const esc = inner[i];
    if (esc === '\r') {
      if (inner[i + 1] === '\n') i += 1;
      continue;
    }
    if (esc === '\n' || esc === '\u2028' || esc === '\u2029') {
      continue;
    }
    switch (esc) {
      case 'n':
        out += '\n';
        break;
      case 'r':
        out += '\r';
        break;
      case 't':
        out += '\t';
        break;
      case 'b':
        out += '\b';
        break;
      case 'f':
        out += '\f';
        break;
      case 'v':
        out += '\v';
        break;
      case '0':
        if (i + 1 < inner.length && inner[i + 1] >= '0' && inner[i + 1] <= '7') {
          throw new Error(`${filePath}:${line}: Octal escape sequences are not allowed in strict mode`);
        }
        out += '\0';
        break;
      case 'x': {
        const hex = inner.slice(i + 1, i + 3);
        if (!/^[0-9A-Fa-f]{2}$/.test(hex)) {
          throw new Error(`${filePath}:${line}: Invalid hex escape in string literal`);
        }
        out += String.fromCharCode(parseInt(hex, 16));
        i += 2;
        break;
      }
      case 'u': {
        if (inner[i + 1] === '{') {
          const closeIdx = inner.indexOf('}', i + 2);
          if (closeIdx < 0) {
            throw new Error(`${filePath}:${line}: Invalid unicode escape in string literal`);
          }
          const hex = inner.slice(i + 2, closeIdx);
          if (!/^[0-9A-Fa-f]+$/.test(hex)) {
            throw new Error(`${filePath}:${line}: Invalid unicode escape in string literal`);
          }
          out += String.fromCodePoint(parseInt(hex, 16));
          i = closeIdx;
        } else {
          const hex = inner.slice(i + 1, i + 5);
          if (!/^[0-9A-Fa-f]{4}$/.test(hex)) {
            throw new Error(`${filePath}:${line}: Invalid unicode escape in string literal`);
          }
          out += String.fromCharCode(parseInt(hex, 16));
          i += 4;
        }
        break;
      }
      default:
        out += esc;
        break;
    }
  }
  return out;
}

function isIdentStart(ch) {
  if (!ch) return false;
  if (ch === '$' || ch === '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {
    return true;
  }
  return ch.charCodeAt(0) >= 0x80 && /[\p{ID_Start}]/u.test(ch);
}

function isIdentPart(ch) {
  if (!ch) return false;
  if (
    ch === '$' ||
    ch === '_' ||
    (ch >= 'a' && ch <= 'z') ||
    (ch >= 'A' && ch <= 'Z') ||
    (ch >= '0' && ch <= '9')
  ) {
    return true;
  }
  return ch.charCodeAt(0) >= 0x80 && /[\p{ID_Continue}\u200C\u200D]/u.test(ch);
}

function isWhitespaceChar(ch) {
  return (
    ch === ' ' ||
    ch === '\t' ||
    ch === '\r' ||
    ch === '\n' ||
    ch === '\v' ||
    ch === '\f' ||
    ch === '\u00A0' ||
    ch === '\uFEFF' ||
    ch === '\u2028' ||
    ch === '\u2029'
  );
}

function isRegexStart(prevToken, prevPrevToken) {
  if (!prevToken) return true;
  if (prevToken.type === 'template_head' || prevToken.type === 'template_middle') {
    return true;
  }
  if (prevToken.type === 'punct') {
    return REGEX_PREFIX_PUNCT.has(prevToken.value);
  }
  if (prevToken.type === 'ident') {
    const isMemberProp =
      prevPrevToken &&
      prevPrevToken.type === 'punct' &&
      (prevPrevToken.value === '.' || prevPrevToken.value === '?.');
    if (isMemberProp) return false;
    return REGEX_PREFIX_KEYWORDS.has(prevToken.value);
  }
  return false;
}

function tokenizeJs(src, filePath) {
  const tokens = [];
  let i = 0;
  let line = 1;
  let braceDepth = 0;
  let parenDepth = 0;
  let bracketDepth = 0;
  const templateStack = [];
  let prevNonTrivia = null;
  let prevPrevNonTrivia = null;

  const pushToken = (type, value, start, end, tokLine, b, p, k) => {
    const tok = {
      type,
      value,
      start,
      end,
      line: tokLine,
      braceDepth: b,
      parenDepth: p,
      bracketDepth: k,
    };
    tokens.push(tok);
    prevPrevNonTrivia = prevNonTrivia;
    prevNonTrivia = tok;
    return tok;
  };

  const scanTemplateSegment = (isInitial) => {
    const segStart = isInitial ? i : i - 1;
    const segStartLine = line;
    const entryBrace = braceDepth;
    const entryParen = parenDepth;
    const entryBracket = bracketDepth;
    if (isInitial) {
      i += 1; // consume opening `
    }
    while (i < src.length) {
      const ch = src[i];
      if (ch === '\\') {
        i += 1;
        if (i < src.length) {
          if (src[i] === '\r' && src[i + 1] === '\n') {
            line += 1;
            i += 2;
          } else {
            if (src[i] === '\n' || src[i] === '\u2028' || src[i] === '\u2029') {
              line += 1;
            }
            i += 1;
          }
        }
        continue;
      }
      if (ch === '`') {
        i += 1;
        const type = isInitial ? 'template_full' : 'template_tail';
        pushToken(type, src.slice(segStart, i), segStart, i, segStartLine, entryBrace, entryParen, entryBracket);
        return;
      }
      if (ch === '$' && src[i + 1] === '{') {
        i += 2;
        const type = isInitial ? 'template_head' : 'template_middle';
        templateStack.push(braceDepth);
        pushToken(type, src.slice(segStart, i), segStart, i, segStartLine, entryBrace, entryParen, entryBracket);
        braceDepth += 1;
        return;
      }
      if (ch === '\n' || ch === '\u2028' || ch === '\u2029') {
        line += 1;
      }
      i += 1;
    }
    throw new Error(`${filePath}:${segStartLine}: Unterminated template literal`);
  };

  while (i < src.length) {
    const ch = src[i];

    // Whitespace
    if (isWhitespaceChar(ch)) {
      if (ch === '\n' || ch === '\u2028' || ch === '\u2029') {
        line += 1;
      }
      i += 1;
      continue;
    }

    // Line comment
    if (ch === '/' && src[i + 1] === '/') {
      i += 2;
      while (i < src.length) {
        const c = src[i];
        if (c === '\n' || c === '\r' || c === '\u2028' || c === '\u2029') break;
        i += 1;
      }
      continue;
    }

    // Block comment
    if (ch === '/' && src[i + 1] === '*') {
      const startLine = line;
      i += 2;
      let closed = false;
      while (i < src.length) {
        if (src[i] === '*' && src[i + 1] === '/') {
          i += 2;
          closed = true;
          break;
        }
        if (src[i] === '\n' || src[i] === '\u2028' || src[i] === '\u2029') {
          line += 1;
        }
        i += 1;
      }
      if (!closed) {
        throw new Error(`${filePath}:${startLine}: Unterminated block comment`);
      }
      continue;
    }

    // String literals
    if (ch === '\'' || ch === '"') {
      const quote = ch;
      const start = i;
      const startLine = line;
      i += 1;
      let closed = false;
      while (i < src.length) {
        const c = src[i];
        if (c === '\\') {
          i += 1;
          if (i < src.length) {
            if (src[i] === '\r' && src[i + 1] === '\n') {
              line += 1;
              i += 2;
            } else {
              if (src[i] === '\n' || src[i] === '\u2028' || src[i] === '\u2029') {
                line += 1;
              }
              i += 1;
            }
          }
          continue;
        }
        if (c === quote) {
          i += 1;
          closed = true;
          break;
        }
        if (c === '\n' || c === '\r' || c === '\u2028' || c === '\u2029') {
          throw new Error(`${filePath}:${startLine}: Unterminated string literal`);
        }
        i += 1;
      }
      if (!closed) {
        throw new Error(`${filePath}:${startLine}: Unterminated string literal`);
      }
      pushToken('string', src.slice(start, i), start, i, startLine, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Template literal
    if (ch === '`') {
      scanTemplateSegment(true);
      continue;
    }

    // Regex literal vs division
    if (ch === '/' && isRegexStart(prevNonTrivia, prevPrevNonTrivia)) {
      const start = i;
      const startLine = line;
      i += 1;
      let inClass = false;
      let closed = false;
      while (i < src.length) {
        const c = src[i];
        if (c === '\\') {
          i += 1;
          if (i >= src.length || src[i] === '\n' || src[i] === '\r' || src[i] === '\u2028' || src[i] === '\u2029') {
            throw new Error(`${filePath}:${startLine}: Unterminated regular expression literal`);
          }
          i += 1;
          continue;
        }
        if (c === '[') {
          inClass = true;
          i += 1;
          continue;
        }
        if (c === ']' && inClass) {
          inClass = false;
          i += 1;
          continue;
        }
        if (c === '/' && !inClass) {
          i += 1;
          closed = true;
          break;
        }
        if (c === '\n' || c === '\r' || c === '\u2028' || c === '\u2029') {
          throw new Error(`${filePath}:${startLine}: Unterminated regular expression literal`);
        }
        i += 1;
      }
      if (!closed) {
        throw new Error(`${filePath}:${startLine}: Unterminated regular expression literal`);
      }
      while (i < src.length && isIdentPart(src[i])) {
        i += 1;
      }
      pushToken('regex', src.slice(start, i), start, i, startLine, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Closing brace that returns to an active template literal
    if (ch === '}') {
      if (templateStack.length > 0 && braceDepth - 1 === templateStack[templateStack.length - 1]) {
        braceDepth -= 1;
        templateStack.pop();
        i += 1;
        scanTemplateSegment(false);
        continue;
      }
      const start = i;
      braceDepth = Math.max(0, braceDepth - 1);
      i += 1;
      pushToken('punct', '}', start, i, line, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    if (ch === '{') {
      const start = i;
      i += 1;
      pushToken('punct', '{', start, i, line, braceDepth, parenDepth, bracketDepth);
      braceDepth += 1;
      continue;
    }

    if (ch === '(') {
      const start = i;
      i += 1;
      pushToken('punct', '(', start, i, line, braceDepth, parenDepth, bracketDepth);
      parenDepth += 1;
      continue;
    }

    if (ch === ')') {
      const start = i;
      parenDepth = Math.max(0, parenDepth - 1);
      i += 1;
      pushToken('punct', ')', start, i, line, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    if (ch === '[') {
      const start = i;
      i += 1;
      pushToken('punct', '[', start, i, line, braceDepth, parenDepth, bracketDepth);
      bracketDepth += 1;
      continue;
    }

    if (ch === ']') {
      const start = i;
      bracketDepth = Math.max(0, bracketDepth - 1);
      i += 1;
      pushToken('punct', ']', start, i, line, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Numbers (including .123 decimals)
    if (
      (ch >= '0' && ch <= '9') ||
      (ch === '.' && src[i + 1] >= '0' && src[i + 1] <= '9')
    ) {
      const start = i;
      const startLine = line;
      if (ch === '0' && (src[i + 1] === 'x' || src[i + 1] === 'X' || src[i + 1] === 'b' || src[i + 1] === 'B' || src[i + 1] === 'o' || src[i + 1] === 'O')) {
        i += 2;
        while (i < src.length && /[0-9A-Za-z_]/.test(src[i])) {
          i += 1;
        }
      } else {
        while (i < src.length && /[0-9_]/.test(src[i])) {
          i += 1;
        }
        if (src[i] === '.' && src[i + 1] !== '.') {
          i += 1;
          while (i < src.length && /[0-9_]/.test(src[i])) {
            i += 1;
          }
        }
        if ((src[i] === 'e' || src[i] === 'E')) {
          i += 1;
          if (src[i] === '+' || src[i] === '-') i += 1;
          while (i < src.length && /[0-9_]/.test(src[i])) {
            i += 1;
          }
        }
        if (src[i] === 'n') {
          i += 1;
        }
      }
      pushToken('number', src.slice(start, i), start, i, startLine, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Private identifiers (#foo)
    if (ch === '#' && isIdentStart(src[i + 1])) {
      const start = i;
      const startLine = line;
      i += 2;
      while (i < src.length && isIdentPart(src[i])) {
        i += 1;
      }
      pushToken('private_ident', src.slice(start, i), start, i, startLine, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Identifiers & keywords
    if (isIdentStart(ch)) {
      const start = i;
      const startLine = line;
      i += 1;
      while (i < src.length && isIdentPart(src[i])) {
        i += 1;
      }
      pushToken('ident', src.slice(start, i), start, i, startLine, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Multi-char punctuation (avoid ?.0 ternary followed by decimal)
    let matchedMulti = null;
    for (const op of MULTI_CHAR_PUNCT) {
      if (op === '?.' && src[i + 2] >= '0' && src[i + 2] <= '9') {
        continue;
      }
      if (src.startsWith(op, i)) {
        matchedMulti = op;
        break;
      }
    }
    if (matchedMulti) {
      const start = i;
      i += matchedMulti.length;
      pushToken('punct', matchedMulti, start, i, line, braceDepth, parenDepth, bracketDepth);
      continue;
    }

    // Single-char punctuation
    const start = i;
    i += 1;
    pushToken('punct', ch, start, i, line, braceDepth, parenDepth, bracketDepth);
  }

  return tokens;
}

function parseNamedClause(tokens, startIdx, filePath, allowStringExportName) {
  let idx = startIdx;
  const openBrace = tokens[idx];
  if (!openBrace || openBrace.type !== 'punct' || openBrace.value !== '{') {
    throw new Error(`${filePath}:${openBrace?.line || 1}: Expected '{' in import/export specifier list`);
  }
  idx += 1;
  const items = [];
  while (idx < tokens.length) {
    const tok = tokens[idx];
    if (tok.type === 'punct' && tok.value === '}') {
      return { items, nextIndex: idx + 1 };
    }
    let importedOrLocal;
    if (tok.type === 'ident') {
      importedOrLocal = { name: tok.value, isString: false, line: tok.line };
    } else if (allowStringExportName && tok.type === 'string') {
      importedOrLocal = { name: decodeStringLiteral(tok.value, filePath, tok.line), isString: true, line: tok.line };
    } else {
      throw new Error(`${filePath}:${tok.line}: Unexpected token '${tok.value}' in specifier list`);
    }
    idx += 1;
    let alias = importedOrLocal;
    const maybeAs = tokens[idx];
    if (maybeAs && maybeAs.type === 'ident' && maybeAs.value === 'as') {
      idx += 1;
      const aliasTok = tokens[idx];
      if (!aliasTok) {
        throw new Error(`${filePath}:${maybeAs.line}: Unexpected end of file after 'as'`);
      }
      if (aliasTok.type === 'ident') {
        alias = { name: aliasTok.value, isString: false, line: aliasTok.line };
      } else if (allowStringExportName && aliasTok.type === 'string') {
        alias = { name: decodeStringLiteral(aliasTok.value, filePath, aliasTok.line), isString: true, line: aliasTok.line };
      } else {
        throw new Error(`${filePath}:${aliasTok.line}: Expected identifier after 'as', got '${aliasTok.value}'`);
      }
      idx += 1;
    }
    items.push({ left: importedOrLocal, right: alias });
    const sep = tokens[idx];
    if (!sep) {
      throw new Error(`${filePath}:${tok.line}: Unterminated '{' specifier list`);
    }
    if (sep.type === 'punct' && sep.value === ',') {
      idx += 1;
      continue;
    }
    if (sep.type === 'punct' && sep.value === '}') {
      continue;
    }
    throw new Error(`${filePath}:${sep.line}: Expected ',' or '}' in specifier list, got '${sep.value}'`);
  }
  throw new Error(`${filePath}:${openBrace.line}: Unterminated '{' specifier list`);
}

function skipBalancedPair(tokens, openIdx, openChar, closeChar, filePath) {
  const openTok = tokens[openIdx];
  const targetBrace = openTok.braceDepth;
  const targetParen = openTok.parenDepth;
  const targetBracket = openTok.bracketDepth;
  let idx = openIdx + 1;
  while (idx < tokens.length) {
    const t = tokens[idx];
    if (
      t.type === 'punct' &&
      t.value === closeChar &&
      t.braceDepth === targetBrace &&
      t.parenDepth === targetParen &&
      t.bracketDepth === targetBracket
    ) {
      return idx + 1;
    }
    idx += 1;
  }
  throw new Error(`${filePath}:${openTok.line}: Unterminated '${openChar}'`);
}

function skipPatternDefault(tokens, eqIdx, stopCloseChar, innerBrace, innerParen, innerBracket, filePath) {
  const outerBrace = stopCloseChar === '}' ? innerBrace - 1 : innerBrace;
  const outerParen = innerParen;
  const outerBracket = stopCloseChar === ']' ? innerBracket - 1 : innerBracket;
  let idx = eqIdx + 1;
  while (idx < tokens.length) {
    const t = tokens[idx];
    if (
      t.braceDepth === innerBrace &&
      t.parenDepth === innerParen &&
      t.bracketDepth === innerBracket &&
      t.type === 'punct' &&
      t.value === ','
    ) {
      return idx;
    }
    if (
      t.braceDepth === outerBrace &&
      t.parenDepth === outerParen &&
      t.bracketDepth === outerBracket &&
      t.type === 'punct' &&
      t.value === stopCloseChar
    ) {
      return idx;
    }
    if (t.type === 'punct') {
      if (t.value === '{') {
        idx = skipBalancedPair(tokens, idx, '{', '}', filePath);
        continue;
      }
      if (t.value === '[') {
        idx = skipBalancedPair(tokens, idx, '[', ']', filePath);
        continue;
      }
      if (t.value === '(') {
        idx = skipBalancedPair(tokens, idx, '(', ')', filePath);
        continue;
      }
    }
    idx += 1;
  }
  const startTok = tokens[eqIdx];
  throw new Error(`${filePath}:${startTok?.line || 1}: Unterminated default initializer in destructuring pattern`);
}

function parseBindingPattern(tokens, startIdx, boundNames, filePath) {
  const tok = tokens[startIdx];
  if (!tok) {
    throw new Error(`${filePath}: Unexpected end of file in const binding pattern`);
  }
  if (tok.type === 'ident') {
    boundNames.push(tok.value);
    return startIdx + 1;
  }
  if (tok.type === 'punct' && tok.value === '{') {
    const innerBrace = tok.braceDepth + 1;
    const innerParen = tok.parenDepth;
    const innerBracket = tok.bracketDepth;
    let idx = startIdx + 1;
    while (idx < tokens.length) {
      const cur = tokens[idx];
      if (
        cur.type === 'punct' &&
        cur.value === '}' &&
        cur.braceDepth === tok.braceDepth &&
        cur.parenDepth === tok.parenDepth &&
        cur.bracketDepth === tok.bracketDepth
      ) {
        return idx + 1;
      }
      if (cur.type === 'punct' && cur.value === '...') {
        idx = parseBindingPattern(tokens, idx + 1, boundNames, filePath);
      } else if (cur.type === 'punct' && cur.value === '[') {
        idx = skipBalancedPair(tokens, idx, '[', ']', filePath);
        const colon = tokens[idx];
        if (!colon || colon.type !== 'punct' || colon.value !== ':') {
          throw new Error(`${filePath}:${cur.line}: Expected ':' after computed destructuring key`);
        }
        idx = parseBindingPattern(tokens, idx + 1, boundNames, filePath);
      } else if (cur.type === 'ident' || cur.type === 'string' || cur.type === 'number') {
        const afterKey = tokens[idx + 1];
        if (afterKey && afterKey.type === 'punct' && afterKey.value === ':') {
          idx = parseBindingPattern(tokens, idx + 2, boundNames, filePath);
        } else {
          if (cur.type !== 'ident') {
            throw new Error(`${filePath}:${cur.line}: Shorthand destructuring property must be an identifier`);
          }
          boundNames.push(cur.value);
          idx += 1;
        }
        const maybeEq = tokens[idx];
        if (maybeEq && maybeEq.type === 'punct' && maybeEq.value === '=') {
          idx = skipPatternDefault(tokens, idx, '}', innerBrace, innerParen, innerBracket, filePath);
        }
      } else {
        throw new Error(`${filePath}:${cur.line}: Unexpected token '${cur.value}' in object destructuring pattern`);
      }

      const sep = tokens[idx];
      if (sep && sep.type === 'punct' && sep.value === ',') {
        idx += 1;
      }
    }
    throw new Error(`${filePath}:${tok.line}: Unterminated '{' in object destructuring pattern`);
  }
  if (tok.type === 'punct' && tok.value === '[') {
    const innerBrace = tok.braceDepth;
    const innerParen = tok.parenDepth;
    const innerBracket = tok.bracketDepth + 1;
    let idx = startIdx + 1;
    while (idx < tokens.length) {
      const cur = tokens[idx];
      if (
        cur.type === 'punct' &&
        cur.value === ']' &&
        cur.braceDepth === tok.braceDepth &&
        cur.parenDepth === tok.parenDepth &&
        cur.bracketDepth === tok.bracketDepth
      ) {
        return idx + 1;
      }
      if (cur.type === 'punct' && cur.value === ',') {
        idx += 1;
        continue;
      }
      if (cur.type === 'punct' && cur.value === '...') {
        idx = parseBindingPattern(tokens, idx + 1, boundNames, filePath);
      } else {
        idx = parseBindingPattern(tokens, idx, boundNames, filePath);
        const maybeEq = tokens[idx];
        if (maybeEq && maybeEq.type === 'punct' && maybeEq.value === '=') {
          idx = skipPatternDefault(tokens, idx, ']', innerBrace, innerParen, innerBracket, filePath);
        }
      }

      const sep = tokens[idx];
      if (sep && sep.type === 'punct' && sep.value === ',') {
        idx += 1;
      }
    }
    throw new Error(`${filePath}:${tok.line}: Unterminated '[' in array destructuring pattern`);
  }
  throw new Error(`${filePath}:${tok.line}: Unexpected token '${tok.value}' in const binding`);
}

function isContinuationBoundary(prevTok, nextTok) {
  if (!prevTok || !nextTok) return false;
  if (prevTok.type === 'punct' && CONTINUATION_PREV_PUNCT.has(prevTok.value)) return true;
  if (prevTok.type === 'ident' && CONTINUATION_PREV_KEYWORDS.has(prevTok.value)) return true;
  if (nextTok.type === 'punct' && CONTINUATION_NEXT_PUNCT.has(nextTok.value)) return true;
  if (nextTok.type === 'ident' && CONTINUATION_NEXT_KEYWORDS.has(nextTok.value)) return true;
  if (nextTok.type === 'template_head' || nextTok.type === 'template_full') return true;
  return false;
}

function parseExportConstBindings(tokens, constIdx, filePath) {
  let idx = constIdx + 1;
  const boundNames = [];
  while (idx < tokens.length) {
    idx = parseBindingPattern(tokens, idx, boundNames, filePath);
    const eqTok = tokens[idx];
    if (!eqTok || eqTok.type !== 'punct' || eqTok.value !== '=') {
      throw new Error(`${filePath}:${eqTok?.line || tokens[constIdx].line}: Missing '=' in export const declaration`);
    }
    idx += 1;
    let prevTok = eqTok;
    let foundComma = false;
    while (idx < tokens.length) {
      const t = tokens[idx];
      const atTop = t.braceDepth === 0 && t.parenDepth === 0 && t.bracketDepth === 0;
      if (atTop && t.type === 'punct' && t.value === ';') {
        return { boundNames, nextIndex: idx + 1 };
      }
      if (atTop && t.type === 'punct' && t.value === ',') {
        idx += 1;
        foundComma = true;
        break;
      }
      if (
        atTop &&
        prevTok !== eqTok &&
        t.line > prevTok.line &&
        prevTok.braceDepth === 0 &&
        prevTok.parenDepth === 0 &&
        prevTok.bracketDepth === 0 &&
        !isContinuationBoundary(prevTok, t)
      ) {
        return { boundNames, nextIndex: idx };
      }
      prevTok = t;
      idx += 1;
    }
    if (!foundComma) {
      return { boundNames, nextIndex: idx };
    }
  }
  return { boundNames, nextIndex: idx };
}

function formatPropertyAccess(objName, propName, isValidIdent) {
  if (isValidIdent) {
    return `${objName}.${propName}`;
  }
  return `${objName}[${JSON.stringify(propName)}]`;
}

function transformModuleSource(src, filePath, normalizedRoots, resolveDepModuleId) {
  const cleanSrc = src.charCodeAt(0) === 0xfeff ? src.slice(1) : src;
  const tokens = tokenizeJs(cleanSrc, filePath);

  // First pass: fail-closed check for dynamic import( and import.meta anywhere in non-trivia code.
  for (let i = 0; i < tokens.length; i += 1) {
    const tok = tokens[i];
    if (tok.type !== 'ident' || tok.value !== 'import') continue;
    const prev = i > 0 ? tokens[i - 1] : null;
    if (prev && prev.type === 'punct' && (prev.value === '.' || prev.value === '?.')) {
      continue;
    }
    const next = tokens[i + 1];
    if (next && next.type === 'punct' && next.value === '(') {
      const afterParenIdx = skipBalancedPair(tokens, i + 1, '(', ')', filePath);
      const closeParen = tokens[afterParenIdx - 1];
      const afterParen = tokens[afterParenIdx];
      if (
        afterParen &&
        afterParen.type === 'punct' &&
        afterParen.value === '{' &&
        tok.braceDepth > 0 &&
        closeParen &&
        afterParen.line === closeParen.line
      ) {
        continue;
      }
      throw new Error(`${filePath}:${tok.line}: Dynamic import() is not supported in classic UI bundles`);
    }
    if (next && next.type === 'punct' && next.value === '.') {
      const afterDot = tokens[i + 2];
      if (afterDot && afterDot.type === 'ident' && afterDot.value === 'meta') {
        throw new Error(`${filePath}:${tok.line}: import.meta is not supported in classic UI bundles`);
      }
    }
  }

  const edits = [];
  const dependencies = [];
  const localExports = [];
  const exportedNames = new Set();
  let helperSeq = 0;

  const recordExportName = (name, line) => {
    if (exportedNames.has(name)) {
      throw new Error(`${filePath}:${line}: Duplicate export '${name}'`);
    }
    exportedNames.add(name);
  };

  for (let i = 0; i < tokens.length; i += 1) {
    const tok = tokens[i];
    const atTopLevel = tok.braceDepth === 0 && tok.parenDepth === 0 && tok.bracketDepth === 0;
    if (!atTopLevel || tok.type !== 'ident') continue;

    const prev = i > 0 ? tokens[i - 1] : null;
    if (prev && prev.type === 'punct' && (prev.value === '.' || prev.value === '?.')) {
      continue;
    }

    if (tok.value === 'import') {
      const next = tokens[i + 1];
      if (!next) {
        throw new Error(`${filePath}:${tok.line}: Incomplete import statement`);
      }
      if (next.type === 'punct' && next.value === '*') {
        throw new Error(`${filePath}:${tok.line}: Namespace import 'import * as ...' is not supported in classic UI bundles`);
      }
      if (next.type === 'ident') {
        throw new Error(`${filePath}:${tok.line}: Default import 'import ${next.value} ...' is not supported in classic UI bundles`);
      }
      if (next.type === 'string') {
        const specifier = decodeStringLiteral(next.value, filePath, next.line);
        const target = resolveModuleTarget(specifier, filePath, tok.line, normalizedRoots);
        const depId = resolveDepModuleId(target);
        dependencies.push(target);
        let endIdx = i + 2;
        if (tokens[endIdx] && tokens[endIdx].type === 'punct' && tokens[endIdx].value === ';') {
          endIdx += 1;
        }
        const stmtEnd = tokens[endIdx - 1].end;
        edits.push({
          start: tok.start,
          end: stmtEnd,
          replacement: `__require(${JSON.stringify(depId)});`,
        });
        i = endIdx - 1;
        continue;
      }
      if (next.type === 'punct' && next.value === '{') {
        const { items, nextIndex } = parseNamedClause(tokens, i + 1, filePath, true);
        const fromTok = tokens[nextIndex];
        const specTok = tokens[nextIndex + 1];
        if (!fromTok || fromTok.type !== 'ident' || fromTok.value !== 'from' || !specTok || specTok.type !== 'string') {
          throw new Error(`${filePath}:${tok.line}: Expected 'from "<specifier>"' in import statement`);
        }
        const specifier = decodeStringLiteral(specTok.value, filePath, specTok.line);
        const target = resolveModuleTarget(specifier, filePath, tok.line, normalizedRoots);
        const depId = resolveDepModuleId(target);
        dependencies.push(target);
        let endIdx = nextIndex + 2;
        if (tokens[endIdx] && tokens[endIdx].type === 'punct' && tokens[endIdx].value === ';') {
          endIdx += 1;
        }
        const stmtEnd = tokens[endIdx - 1].end;
        let replacement;
        if (items.length === 0) {
          replacement = `__require(${JSON.stringify(depId)});`;
        } else {
          for (const item of items) {
            if (item.right.isString) {
              throw new Error(`${filePath}:${item.right.line}: Local import binding must be an identifier`);
            }
          }
          helperSeq += 1;
          const tmpVar = `__imp_${helperSeq}`;
          const bindings = items.map((item) => {
            if (!item.left.isString && item.left.name === item.right.name) {
              return item.right.name;
            }
            const keyText = item.left.isString ? JSON.stringify(item.left.name) : item.left.name;
            return `${keyText}: ${item.right.name}`;
          });
          replacement = `const ${tmpVar} = __require(${JSON.stringify(depId)}); const { ${bindings.join(', ')} } = ${tmpVar};`;
        }
        edits.push({ start: tok.start, end: stmtEnd, replacement });
        i = endIdx - 1;
        continue;
      }
      throw new Error(`${filePath}:${tok.line}: Unsupported import syntax near '${next.value}'`);
    }

    if (tok.value === 'export') {
      const next = tokens[i + 1];
      if (!next) {
        throw new Error(`${filePath}:${tok.line}: Incomplete export statement`);
      }
      if (next.type === 'ident' && next.value === 'default') {
        throw new Error(`${filePath}:${tok.line}: 'export default' is not supported in classic UI bundles`);
      }
      if (next.type === 'punct' && next.value === '*') {
        throw new Error(`${filePath}:${tok.line}: 'export *' is not supported in classic UI bundles`);
      }
      if (next.type === 'ident' && (next.value === 'let' || next.value === 'var')) {
        throw new Error(`${filePath}:${tok.line}: 'export ${next.value}' is not supported in classic UI bundles`);
      }

      if (next.type === 'punct' && next.value === '{') {
        const { items, nextIndex } = parseNamedClause(tokens, i + 1, filePath, true);
        const maybeFrom = tokens[nextIndex];
        if (maybeFrom && maybeFrom.type === 'ident' && maybeFrom.value === 'from') {
          const specTok = tokens[nextIndex + 1];
          if (!specTok || specTok.type !== 'string') {
            throw new Error(`${filePath}:${tok.line}: Expected module specifier string after 'from'`);
          }
          const specifier = decodeStringLiteral(specTok.value, filePath, specTok.line);
          const target = resolveModuleTarget(specifier, filePath, tok.line, normalizedRoots);
          const depId = resolveDepModuleId(target);
          dependencies.push(target);
          let endIdx = nextIndex + 2;
          if (tokens[endIdx] && tokens[endIdx].type === 'punct' && tokens[endIdx].value === ';') {
            endIdx += 1;
          }
          const stmtEnd = tokens[endIdx - 1].end;
          let replacement;
          if (items.length === 0) {
            replacement = `__require(${JSON.stringify(depId)});`;
          } else {
            helperSeq += 1;
            const tmpVar = `__re_${helperSeq}`;
            const defs = items.map((item) => {
              recordExportName(item.right.name, item.right.line);
              const propAccess = formatPropertyAccess(tmpVar, item.left.name, !item.left.isString);
              return `Object.defineProperty(__exports, ${JSON.stringify(item.right.name)}, { enumerable: true, get: () => ${propAccess} });`;
            });
            replacement = `const ${tmpVar} = __require(${JSON.stringify(depId)}); ${defs.join(' ')}`;
          }
          edits.push({ start: tok.start, end: stmtEnd, replacement });
          i = endIdx - 1;
          continue;
        }

        // Local export { a, b as c };
        for (const item of items) {
          if (item.left.isString) {
            throw new Error(`${filePath}:${item.left.line}: Local export binding must be an identifier`);
          }
          recordExportName(item.right.name, item.right.line);
          localExports.push({ exported: item.right.name, local: item.left.name });
        }
        let endIdx = nextIndex;
        if (tokens[endIdx] && tokens[endIdx].type === 'punct' && tokens[endIdx].value === ';') {
          endIdx += 1;
        }
        const stmtEnd = tokens[endIdx - 1].end;
        edits.push({ start: tok.start, end: stmtEnd, replacement: '' });
        i = endIdx - 1;
        continue;
      }

      if (next.type === 'ident' && next.value === 'function') {
        let nameIdx = i + 2;
        if (tokens[nameIdx] && tokens[nameIdx].type === 'punct' && tokens[nameIdx].value === '*') {
          nameIdx += 1;
        }
        const nameTok = tokens[nameIdx];
        if (!nameTok || nameTok.type !== 'ident') {
          throw new Error(`${filePath}:${tok.line}: Expected function name after 'export function'`);
        }
        recordExportName(nameTok.value, nameTok.line);
        localExports.push({ exported: nameTok.value, local: nameTok.value });
        edits.push({ start: tok.start, end: next.start, replacement: '' });
        continue;
      }

      if (next.type === 'ident' && next.value === 'async') {
        const fnTok = tokens[i + 2];
        if (!fnTok || fnTok.type !== 'ident' || fnTok.value !== 'function') {
          throw new Error(`${filePath}:${tok.line}: Expected 'function' after 'export async'`);
        }
        let nameIdx = i + 3;
        if (tokens[nameIdx] && tokens[nameIdx].type === 'punct' && tokens[nameIdx].value === '*') {
          nameIdx += 1;
        }
        const nameTok = tokens[nameIdx];
        if (!nameTok || nameTok.type !== 'ident') {
          throw new Error(`${filePath}:${tok.line}: Expected function name after 'export async function'`);
        }
        recordExportName(nameTok.value, nameTok.line);
        localExports.push({ exported: nameTok.value, local: nameTok.value });
        edits.push({ start: tok.start, end: next.start, replacement: '' });
        continue;
      }

      if (next.type === 'ident' && next.value === 'class') {
        const nameTok = tokens[i + 2];
        if (!nameTok || nameTok.type !== 'ident') {
          throw new Error(`${filePath}:${tok.line}: Expected class name after 'export class'`);
        }
        recordExportName(nameTok.value, nameTok.line);
        localExports.push({ exported: nameTok.value, local: nameTok.value });
        edits.push({ start: tok.start, end: next.start, replacement: '' });
        continue;
      }

      if (next.type === 'ident' && next.value === 'const') {
        const { boundNames, nextIndex } = parseExportConstBindings(tokens, i + 1, filePath);
        for (const name of boundNames) {
          recordExportName(name, tok.line);
          localExports.push({ exported: name, local: name });
        }
        edits.push({ start: tok.start, end: next.start, replacement: '' });
        i = nextIndex - 1;
        continue;
      }

      throw new Error(`${filePath}:${tok.line}: Unsupported export syntax near '${next.value}'`);
    }
  }

  let transformed = '';
  let cursor = 0;
  for (const edit of edits) {
    transformed += cleanSrc.slice(cursor, edit.start);
    transformed += edit.replacement;
    cursor = edit.end;
  }
  transformed += cleanSrc.slice(cursor);

  if (localExports.length > 0) {
    const getters = localExports.map(
      (entry) =>
        `Object.defineProperty(__exports, ${JSON.stringify(entry.exported)}, { enumerable: true, get: () => ${entry.local} });`,
    );
    const sep = transformed.endsWith('\n') || transformed.length === 0 ? '' : '\n';
    transformed = `${transformed}${sep}${getters.join('\n')}\n`;
  }

  return { body: transformed, dependencies };
}

function indentModuleBody(body) {
  const trimmedEnd = body.replace(/\s+$/, '');
  if (!trimmedEnd) return '';
  return trimmedEnd
    .split('\n')
    .map((line) => (line.length > 0 ? `    ${line}` : ''))
    .join('\n');
}

export function buildClassicUiBundle({
  entryPath,
  allowedRoots,
  exposeGlobal = null,
  banner = '',
} = {}) {
  const normalizedRoots = normalizeAllowedRoots(allowedRoots);
  const entry = resolveEntryPath(entryPath, normalizedRoots);

  if (exposeGlobal !== null && exposeGlobal !== undefined) {
    if (
      typeof exposeGlobal !== 'string' ||
      !VALID_GLOBAL_IDENTIFIER.test(exposeGlobal) ||
      RESERVED_GLOBAL_NAMES.has(exposeGlobal)
    ) {
      throw new TypeError(
        `Invalid exposeGlobal identifier: '${String(exposeGlobal)}'`,
      );
    }
  }

  if (typeof banner !== 'string') {
    throw new TypeError('banner must be a string.');
  }

  const entryDir = path.dirname(entry.realPath);
  const moduleIdByKey = new Map();
  const resolveDepModuleId = (target) => {
    if (moduleIdByKey.has(target.key)) {
      return moduleIdByKey.get(target.key);
    }
    const rel = path.relative(entryDir, target.realPath).replace(/\\/g, '/') || path.basename(target.realPath);
    moduleIdByKey.set(target.key, rel);
    return rel;
  };
  const entryId = resolveDepModuleId(entry);

  const visitingStack = [];
  const visitingKeys = new Set();
  const visitedKeys = new Set();
  const orderedModules = [];

  const visit = (target) => {
    if (visitingKeys.has(target.key)) {
      const cycleStart = visitingStack.findIndex((item) => item.key === target.key);
      const chain = [
        ...visitingStack.slice(cycleStart).map((item) => item.realPath),
        target.realPath,
      ].join(' -> ');
      throw new Error(`Circular module dependency detected: ${chain}`);
    }
    if (visitedKeys.has(target.key)) {
      return;
    }

    visitingKeys.add(target.key);
    visitingStack.push(target);

    const moduleId = resolveDepModuleId(target);
    const rawSource = fs.readFileSync(target.realPath, 'utf8');
    const { body, dependencies } = transformModuleSource(
      rawSource,
      target.realPath,
      normalizedRoots,
      resolveDepModuleId,
    );

    for (const dep of dependencies) {
      visit(dep);
    }

    visitingStack.pop();
    visitingKeys.delete(target.key);
    visitedKeys.add(target.key);
    orderedModules.push({
      filePath: target.realPath,
      moduleId,
      body,
      mtimeMs: target.mtimeMs,
    });
  };

  visit(entry);

  const moduleFactories = orderedModules.map((mod) => {
    const indented = indentModuleBody(mod.body);
    const bodySection = indented ? `\n${indented}\n  ` : '';
    return `  __modules[${JSON.stringify(mod.moduleId)}] = function (__require, __exports) {${bodySection}};`;
  });

  const entryInvocation = exposeGlobal
    ? `  const __entryExports = __require(${JSON.stringify(entryId)});\n  globalThis[${JSON.stringify(exposeGlobal)}] = __entryExports;`
    : `  __require(${JSON.stringify(entryId)});`;

  const bannerPrefix = banner ? (banner.endsWith('\n') ? banner : `${banner}\n`) : '';
  const code = [
    `${bannerPrefix}(function () {`,
    "  'use strict';",
    '  const __modules = Object.create(null);',
    '  const __cache = Object.create(null);',
    '  function __require(id) {',
    '    if (Object.prototype.hasOwnProperty.call(__cache, id)) {',
    '      return __cache[id].exports;',
    '    }',
    '    const factory = __modules[id];',
    '    if (!factory) {',
    "      throw new Error('Unknown bundled module: ' + id);",
    '    }',
    '    const mod = { exports: Object.create(null) };',
    '    __cache[id] = mod;',
    '    factory(__require, mod.exports);',
    '    return mod.exports;',
    '  }',
    ...moduleFactories,
    entryInvocation,
    '})();',
    '',
  ].join('\n');

  const hash = crypto.createHash('sha256').update(code, 'utf8').digest('hex').slice(0, 12);
  const files = orderedModules.map((mod) => mod.filePath);
  const fileMtimes = new Map(orderedModules.map((mod) => [mod.filePath, mod.mtimeMs]));
  const maxMtimeMs = orderedModules.reduce((maxVal, mod) => Math.max(maxVal, mod.mtimeMs), 0);

  return { code, hash, files, fileMtimes, maxMtimeMs };
}

export function createClassicUiBundleServer({
  entryPath,
  allowedRoots,
  exposeGlobal = null,
  banner = '',
  watchMtimes = true,
} = {}) {
  const build = () =>
    buildClassicUiBundle({
      entryPath,
      allowedRoots,
      exposeGlobal,
      banner,
    });

  let currentBundle = build();
  let mtimesByFile = new Map();

  const recordMtimes = (bundle) => {
    if (bundle.fileMtimes instanceof Map) {
      mtimesByFile = bundle.fileMtimes;
      return;
    }
    const next = new Map();
    for (const file of bundle.files) {
      next.set(file, fs.statSync(file).mtimeMs);
    }
    mtimesByFile = next;
  };
  recordMtimes(currentBundle);

  const getBundle = () => {
    if (!watchMtimes) {
      return currentBundle;
    }
    let dirty = false;
    for (const [file, prevMtime] of mtimesByFile.entries()) {
      try {
        if (fs.statSync(file).mtimeMs !== prevMtime) {
          dirty = true;
          break;
        }
      } catch {
        dirty = true;
        break;
      }
    }
    if (dirty) {
      currentBundle = build();
      recordMtimes(currentBundle);
    }
    return currentBundle;
  };

  const getVersion = () => getBundle().hash;

  return { getBundle, getVersion };
}
