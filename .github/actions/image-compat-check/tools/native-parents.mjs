// native-parents.mjs <rootfs> <workdir> <pkg-con-.node>...
// Stampa (una per riga) i pacchetti da provare con require(): quelli che contengono .node e non sono
// varianti di piattaforma, più quelli che dichiarano come dipendenza (anche optional) un pacchetto con .node.
// Solo pacchetti di primo livello in <workdir>/node_modules (risolvibili dall'app).
import fs from 'node:fs';
import path from 'node:path';

const [root, workdir, ...withNative] = process.argv.slice(2);
const native = new Set(withNative);
const PLATFORM = /-(?:linux|darwin|win32|freebsd|android|openbsd|sunos|aix)(?:-|$)|-(?:x64|arm64|ia32|arm)(?:-|$)/;
const nm = path.join(root, workdir, 'node_modules');
const out = new Set();
function pkgs() {
  const res = [];
  let ents = []; try { ents = fs.readdirSync(nm, { withFileTypes: true }); } catch { return res; }
  for (const e of ents) {
    if (!e.isDirectory() || e.name.startsWith('.')) continue;
    if (e.name.startsWith('@')) {
      let sub = []; try { sub = fs.readdirSync(path.join(nm, e.name), { withFileTypes: true }); } catch {}
      for (const s of sub) if (s.isDirectory()) res.push(`${e.name}/${s.name}`);
    } else res.push(e.name);
  }
  return res;
}
for (const name of pkgs()) {
  let j; try { j = JSON.parse(fs.readFileSync(path.join(nm, name, 'package.json'), 'utf8')); } catch { continue; }
  if (native.has(name) && !PLATFORM.test(name)) { out.add(name); continue; }
  const deps = { ...(j.dependencies || {}), ...(j.optionalDependencies || {}) };
  if (Object.keys(deps).some((d) => native.has(d))) out.add(name);
}
for (const n of out) process.stdout.write(n + '\n');
