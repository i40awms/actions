// engines.mjs <rootfs> <nodeVersion> <workdir-in-image>
// Elenca engines.node di tutti i package.json in node_modules (e del package.json dell'app)
// e verifica con semver se includono la versione di Node. Output: JSON lines su stdout.
import fs from 'node:fs';
import path from 'node:path';
import semver from 'semver';

const [root, target, workdir = '/'] = process.argv.slice(2);
const out = (o) => process.stdout.write(JSON.stringify(o) + '\n');
const SKIP_TOP = new Set(['proc', 'sys', 'dev']);

function readPkg(file, scope) {
  let j;
  try { j = JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return; }
  const range = j && j.engines && typeof j.engines === 'object' ? j.engines.node : undefined;
  if (range === undefined) return;
  const rel = '/' + path.relative(root, file);
  let ok, invalid = false;
  if (typeof range !== 'string' || semver.validRange(range) === null) { invalid = true; ok = null; }
  else ok = semver.satisfies(target, range, { includePrerelease: true });
  out({ file: rel, name: j.name ?? null, version: j.version ?? null, range, ok, invalid, scope });
}

function scopeOf(rel) {
  if (rel.startsWith('/usr/local/lib/node_modules/') || rel.startsWith('/opt/yarn')) return 'base';
  return 'app-deps';
}

// Visita tutte le directory node_modules (anche annidate), senza seguire symlink.
function walk(dir, depth) {
  let ents;
  try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of ents) {
    if (!e.isDirectory()) continue;
    if (depth === 0 && SKIP_TOP.has(e.name)) continue;
    const p = path.join(dir, e.name);
    if (e.name === 'node_modules') scanNodeModules(p);
    else walk(p, depth + 1);
  }
}
function scanNodeModules(nm) {
  let ents;
  try { ents = fs.readdirSync(nm, { withFileTypes: true }); } catch { return; }
  for (const e of ents) {
    if (!e.isDirectory() || e.name.startsWith('.')) continue;
    const p = path.join(nm, e.name);
    if (e.name.startsWith('@')) {
      let sub = [];
      try { sub = fs.readdirSync(p, { withFileTypes: true }); } catch {}
      for (const s of sub) if (s.isDirectory()) pkgDir(path.join(p, s.name));
    } else pkgDir(p);
  }
}
function pkgDir(p) {
  const pj = path.join(p, 'package.json');
  if (fs.existsSync(pj)) readPkg(pj, scopeOf('/' + path.relative(root, pj)));
  walk(p, 1); // node_modules annidati
}

// package.json dell'applicazione (WORKDIR) fuori da node_modules
const appPj = path.join(root, workdir, 'package.json');
if (workdir !== '/' && fs.existsSync(appPj)) readPkg(appPj, 'app');
walk(root, 0);
