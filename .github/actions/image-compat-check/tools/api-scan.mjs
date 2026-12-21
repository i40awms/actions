// api-scan.mjs <rootfs> <workdir-in-image> <oldNodeMajor> <slowBufferRemoved:0|1>
// Cerca nel filesystem dell'immagine l'uso di API Node rimosse (EOL) o con deprecazione runtime
// introdotte fra la versione di Node dell'immagine vecchia e Node 24 (fonti: CHANGELOG_V21..V24
// sezioni SEMVER-MAJOR e doc/api/deprecations.md v24.x). Output: JSON lines.
import fs from 'node:fs';
import path from 'node:path';

const [root, workdirArg = '/', oldMajorArg = '20', slowBufRemoved = '0'] = process.argv.slice(2);
const oldMajor = Number(oldMajorArg) || 20;
const workdir = workdirArg === '' ? '/' : workdirArg;

// kind: removed = API assente in Node 24 (TypeError/undefined se eseguita)
//       runtime = deprecazione runtime (DeprecationWarning), appOnly = solo fuori da node_modules
// since = major in cui è diventata removed/runtime; si segnala solo se since > oldMajor (nuova) o con flag preexisting.
const UTIL_IS = ['isBoolean', 'isBuffer', 'isDate', 'isError', 'isFunction', 'isNull', 'isNullOrUndefined', 'isNumber',
  'isObject', 'isPrimitive', 'isRegExp', 'isString', 'isSymbol', 'isUndefined'];
const RULES = [
  { id: 'util.is*', dep: 'DEP0045-DEP0058', kind: 'removed', since: 23, mod: 'util', members: UTIL_IS, conf: 'high' },
  { id: 'util.log', dep: 'DEP0059', kind: 'removed', since: 23, mod: 'util', members: ['log'], conf: 'high' },
  { id: 'process.assert', dep: 'DEP0100', kind: 'removed', since: 23, raw: /(?<![\w$.])process\.assert\s*\(/, conf: 'high' },
  { id: 'zlib.bytesRead', dep: 'DEP0108', kind: 'removed', since: 23, fileNeedsMod: 'zlib', raw: /\.bytesRead\b/, conf: 'low' },
  { id: 'tls.createSecurePair/SecurePair', dep: 'DEP0064/DEP0043', kind: 'removed', since: 24, mod: 'tls', members: ['createSecurePair', 'SecurePair'], conf: 'high' },
  { id: 'OutgoingMessage._headers/_headerNames', dep: 'DEP0066', kind: 'removed', since: 24, raw: /\.(?:_headers|_headerNames)\b/, alt: /getHeaders|getHeaderNames|setHeader/, conf: 'medium' },
  { id: 'fs.truncate(fd)', dep: 'DEP0081', kind: 'removed', since: 24, mod: 'fs', members: ['truncate', 'truncateSync'], after: /^\s*\(\s*(?:fd|\w*Fd|fileDescriptor)\b/, conf: 'medium' },
  { id: 'timers.enroll/unenroll/active/_unrefActive', dep: 'DEP0095/0096/0126/0127', kind: 'removed', since: 24, mod: 'timers', members: ['enroll', 'unenroll', 'active', '_unrefActive'], conf: 'high' },
  { id: 'net._setSimultaneousAccepts', dep: 'DEP0121', kind: 'removed', since: 24, raw: /\._setSimultaneousAccepts\s*\(/, conf: 'high' },
  { id: 'tls Server.setOptions', dep: 'DEP0122', kind: 'removed', since: 24, fileNeedsMod: 'tls', raw: /\.setOptions\s*\(/, conf: 'low' },
  { id: 'dirent.path', dep: 'DEP0178', kind: 'removed', since: 24, fileNeedsText: /withFileTypes|opendir/, raw: /\b(?:dirent|dirEnt|entry|ent|de)\.path\b/, conf: 'low' },
  { id: 'crypto.Cipher/Decipher (export)', dep: 'lib #57266', kind: 'removed', since: 24, mod: 'crypto', members: ['Cipher', 'Decipher'], conf: 'high' },
  { id: 'crypto.createCipher/createDecipher', dep: 'DEP0106', kind: 'removed', since: 22, mod: 'crypto', members: ['createCipher', 'createDecipher'], after: /^\s*\(/, conf: 'high' },
  { id: 'SlowBuffer', dep: 'DEP0030', kind: slowBufRemoved === '1' ? 'removed' : 'runtime', since: 24, mod: 'buffer', members: ['SlowBuffer'], conf: 'high' },
  { id: 'util.isArray', dep: 'DEP0044', kind: 'runtime', since: 22, mod: 'util', members: ['isArray'], conf: 'high' },
  { id: 'util._extend', dep: 'DEP0060', kind: 'runtime', since: 22, mod: 'util', members: ['_extend'], conf: 'high' },
  { id: 'fs.F_OK/R_OK/W_OK/X_OK', dep: 'DEP0176', kind: 'runtime', since: 24, mod: 'fs', members: ['F_OK', 'R_OK', 'W_OK', 'X_OK'], conf: 'high' },
  { id: 'crypto.fips', dep: 'DEP0093', kind: 'runtime', since: 23, mod: 'crypto', members: ['fips'], conf: 'high' },
  { id: 'new crypto.Hash/Hmac', dep: 'DEP0179/DEP0181', kind: 'runtime', since: 22, mod: 'crypto', members: ['Hash', 'Hmac'], needNew: true, conf: 'high' },
  { id: 'new fs.Stats', dep: 'DEP0180', kind: 'runtime', since: 22, mod: 'fs', members: ['Stats'], needNew: true, conf: 'high' },
  { id: 'zlib class senza new', dep: 'DEP0184', kind: 'runtime', since: 24, mod: 'zlib', members: ['Gzip', 'Gunzip', 'Deflate', 'Inflate', 'DeflateRaw', 'InflateRaw', 'Unzip', 'BrotliCompress', 'BrotliDecompress'], noNew: true, after: /^\s*\(/, conf: 'medium' },
  { id: 'url.parse (solo app)', dep: 'DEP0169', kind: 'runtime', since: 24, appOnly: true, mod: 'url', members: ['parse'], after: /^\s*\(/, conf: 'high' },
  { id: 'punycode (solo app)', dep: 'DEP0040', kind: 'runtime', since: 21, appOnly: true, raw: /require\(\s*['"](?:node:)?punycode['"]\s*\)|from\s+['"](?:node:)?punycode['"]/, conf: 'high' },
  { id: 'spawn/execFile con args e shell', dep: 'DEP0190', kind: 'runtime', since: 24, fileNeedsMod: 'child_process', fileNeedsText: /shell\s*:\s*true/, raw: /\.(?:spawn|execFile|spawnSync|execFileSync)\s*\([^)]*,\s*\[/, conf: 'low' },
];
const RM_FLAGS = /--(?:trace-atomics-wait|no-experimental-fetch|no-experimental-global-webcrypto|no-experimental-global-customevent)\b/;

const JS_EXT = /\.(?:js|cjs|mjs|ts|cts|mts|jsx|tsx)$/;
const SKIP_DIRS = new Set(['proc', 'sys', 'dev', 'tmp', 'run', 'boot', 'etc', 'var', 'srv', 'mnt', 'media']);
const SKIP_PATHS = [/^\/usr\/(?:share|include|lib\/(?:x86_64|aarch64)-linux-gnu|lib\/python|lib\/gcc|libexec)\b/, /\/\.npm\//, /\/\.cache\//, /\/\.yarn\/cache\//, /^\/root\/\.npm/];
const TESTISH = /\/(?:test|tests|__tests__|spec|specs|example|examples|bench|benchmark|benchmarks|docs?|fixtures?|demo|samples?)\//i;
const TESTFILE = /(?:\.(?:test|spec)\.[cm]?[jt]sx?|\/tests?\.[cm]?js)$/;
const out = (o) => process.stdout.write(JSON.stringify(o) + '\n');

const wdNorm = path.posix.normalize('/' + workdir).replace(/\/+$/, '') || '/';
function scopeOf(rel) {
  if (rel.startsWith('/usr/local/lib/node_modules/') || rel.startsWith('/opt/yarn') || rel.startsWith('/usr/lib/node_modules/')) return 'base';
  if (rel.includes('/node_modules/')) return 'dep';
  if (wdNorm !== '/' && (rel === wdNorm || rel.startsWith(wdNorm + '/'))) return 'app';
  return 'other';
}
function pkgOf(rel) {
  const m = rel.match(/.*\/node_modules\/((?:@[^/]+\/)?[^/]+)/);
  return m ? m[1] : null;
}
const esc = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function bindings(text, mod) {
  const names = new Set();
  const direct = new Set(); // membri importati per nome
  const M = `['"](?:node:)?${esc(mod)}['"]`;
  const reqLike = `(?:require|__webpack_require__|__require)\\(\\s*(?:\\/\\*[^*]*\\*\\/\\s*)?${M}\\s*\\)`;
  let r;
  const varRe = new RegExp(`(?:const|let|var|,)\\s*([A-Za-z_$][\\w$]*)\\s*=\\s*[^;\\n]{0,80}?${reqLike}`, 'g');
  while ((r = varRe.exec(text))) names.add(r[1]);
  const impRe = new RegExp(`import\\s+(?:\\*\\s+as\\s+)?([A-Za-z_$][\\w$]*)\\s*(?:,\\s*\\{[^}]*\\}\\s*)?from\\s*${M}`, 'g');
  while ((r = impRe.exec(text))) names.add(r[1]);
  const destr = [new RegExp(`(?:const|let|var)\\s*\\{([^}]*)\\}\\s*=\\s*${reqLike}`, 'g'),
    new RegExp(`import\\s*(?:[A-Za-z_$][\\w$]*\\s*,\\s*)?\\{([^}]*)\\}\\s*from\\s*${M}`, 'g')];
  for (const re of destr) while ((r = re.exec(text))) for (const part of r[1].split(',')) {
    const k = part.trim().split(/\s*(?::|\bas\b)\s*/)[0].trim();
    if (k) direct.add(k);
  }
  if (mod === 'process') names.add('process');
  return { names, direct, reqLike: new RegExp(`${reqLike}\\s*\\.\\s*([A-Za-z_$][\\w$]*)`, 'g') };
}

function lineOf(text, idx) {
  let n = 1;
  for (let i = text.indexOf('\n'); i !== -1 && i < idx; i = text.indexOf('\n', i + 1)) n++;
  return n;
}
function lineText(text, idx) {
  const s = text.lastIndexOf('\n', idx) + 1;
  let e = text.indexOf('\n', idx); if (e === -1) e = text.length;
  let t = text.slice(s, e);
  if (t.length > 200) { const c = idx - s; t = (c > 80 ? '…' : '') + t.slice(Math.max(0, c - 80), c + 120) + '…'; }
  return t.trim();
}
function guarded(text, idx, member) {
  const ctx = text.slice(Math.max(0, idx - 60), idx + member.length + 40);
  return new RegExp(`typeof\\s+[\\w$.]*${esc(member)}\\b|${esc(member)}\\s*(?:\\?(?!\\.)|&&|\\|\\||[!=]==?\\s*(?:undefined|null|'undefined'))|['"]${esc(member)}['"]\\s+in\\b`).test(ctx);
}

function emit(rule, rel, text, idx, member, weak) {
  const scope = scopeOf(rel);
  const ls = text.lastIndexOf('\n', idx) + 1; let le = text.indexOf('\n', idx); if (le === -1) le = text.length;
  const minified = le - ls > 1000;
  const altGuard = rule.alt ? rule.alt.test(text.slice(Math.max(0, idx - 400), idx + 200)) : false;
  const conf = (minified || weak) && rule.conf === 'high' ? 'low' : rule.conf;
  if (rule.appOnly && scope !== 'app' && scope !== 'other') return;
  out({ rule: rule.id, dep: rule.dep, kind: rule.kind, since: rule.since, newSinceOld: rule.since > oldMajor, conf, minified,
    scope, pkg: pkgOf(rel), file: rel, line: lineOf(text, idx), text: lineText(text, idx),
    guarded: altGuard || (member ? guarded(text, idx, member) : false), testish: TESTISH.test(rel) || TESTFILE.test(rel) });
}

function scanFile(abs, rel) {
  let st; try { st = fs.statSync(abs); } catch { return; }
  if (!st.isFile() || st.size > 8 * 1024 * 1024) return;
  let text; try { text = fs.readFileSync(abs, 'utf8'); } catch { return; }
  const hasMod = {};
  const getB = (m) => (hasMod[m] ??= bindings(text, m));
  for (const rule of RULES) {
    if (rule.fileNeedsText && !rule.fileNeedsText.test(text)) continue;
    if (rule.fileNeedsMod) { const b = getB(rule.fileNeedsMod); if (!b.names.size && !b.direct.size && !new RegExp(`['"](?:node:)?${rule.fileNeedsMod}['"]`).test(text)) continue; }
    if (rule.raw) {
      const re = new RegExp(rule.raw.source, 'g'); let r;
      while ((r = re.exec(text))) emit(rule, rel, text, r.index, null);
      continue;
    }
    const b = getB(rule.mod);
    const mem = rule.members.map(esc).join('|');
    const seen = new Set();
    const check = (idx, memberName, endIdx, weak) => {
      if (seen.has(idx)) return;
      if (rule.after && !rule.after.test(text.slice(endIdx, endIdx + 40))) return;
      const before = text.slice(Math.max(0, idx - 12), idx);
      if (rule.needNew && !/new\s+(?:\(?\s*)?$/.test(before)) return;
      if (rule.noNew && /new\s+(?:\(?\s*)?$/.test(before)) return;
      seen.add(idx); emit(rule, rel, text, idx, memberName, weak);
    };
    for (const n of b.names) {
      const re = new RegExp(`(?<![\\w$.])${esc(n)}(?:\\.default)?\\??\\.(${mem})\\b`, 'g'); let r;
      while ((r = re.exec(text))) check(r.index, r[1], r.index + r[0].length, n.length <= 2);
    }
    let r; const rq = new RegExp(b.reqLike.source, 'g');
    while ((r = rq.exec(text))) if (rule.members.includes(r[1])) check(r.index, r[1], r.index + r[0].length);
    for (const d of b.direct) if (rule.members.includes(d)) {
      const re = new RegExp(`(?<![\\w$.])${esc(d)}\\b`, 'g'); let m; m = re.exec(text);
      if (m) check(m.index, d, m.index + m[0].length);
    }
  }
}

function walk(absDir, rel, depth) {
  let ents; try { ents = fs.readdirSync(absDir, { withFileTypes: true }); } catch { return; }
  for (const e of ents) {
    const r = rel === '/' ? `/${e.name}` : `${rel}/${e.name}`;
    if (depth === 0 && SKIP_DIRS.has(e.name)) continue;
    if (SKIP_PATHS.some((p) => p.test(r + '/'))) continue;
    const a = path.join(absDir, e.name);
    if (e.isDirectory()) walk(a, r, depth + 1);
    else if (e.isFile()) {
      if (JS_EXT.test(e.name) && !e.name.endsWith('.d.ts') && !e.name.endsWith('.map')) scanFile(a, r);
      else if (e.name === 'package.json' && !r.includes('/node_modules/')) {
        try { const t = fs.readFileSync(a, 'utf8'); const m = t.match(RM_FLAGS); if (m) out({ rule: 'flag CLI rimosso', dep: 'cli', kind: 'removed', since: 23, newSinceOld: true, conf: 'high', scope: scopeOf(r), pkg: null, file: r, line: lineOf(t, m.index), text: lineText(t, m.index), guarded: false, testish: false }); } catch {}
      }
    }
  }
}
walk(root, '/', 0);
