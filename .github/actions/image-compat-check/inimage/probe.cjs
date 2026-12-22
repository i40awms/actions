// probe.cjs: eseguito DENTRO l'immagine analizzata con il suo node, come utente dell'immagine.
//   node probe.cjs info                    -> versione e presenza delle API rimosse (verifica empirica dell'elenco)
//   node probe.cjs native <file.node>...   -> carica ogni modulo nativo in un processo figlio separato
//   node probe.cjs require <dir> <pkg>...  -> require() di ogni pacchetto risolto da <dir>, in processo figlio
'use strict';
const { spawnSync } = require('child_process');
const [mode, ...args] = process.argv.slice(2);
const out = (o) => process.stdout.write(JSON.stringify(o) + '\n');

function child(code, arg, cwd) {
  const r = spawnSync(process.execPath, ['-e', code, arg], { cwd, encoding: 'utf8', timeout: 30000, env: { ...process.env, NODE_OPTIONS: '' } });
  const err = (r.stderr || '').split('\n').filter((l) => /Error|error:|Cannot|undefined symbol|not found|ELF|musl|ld-linux/i.test(l)).slice(0, 3).join(' | ');
  return { ok: r.status === 0 && !r.signal, status: r.status, signal: r.signal, error: r.status === 0 ? null : (err || (r.stderr || '').trim().slice(0, 400) || (r.error && r.error.message)) };
}

if (mode === 'info') {
  const util = require('util'), tls = require('tls'), buffer = require('buffer'), crypto = require('crypto'), timers = require('timers');
  out({ node: process.version, versions: { openssl: process.versions.openssl, modules: process.versions.modules, napi: process.versions.napi },
    glibc: process.report && process.report.getReport().header.glibcVersionRuntime || null,
    present: { 'util.isBoolean': typeof util.isBoolean, 'util.log': typeof util.log, 'util.isArray': typeof util.isArray, 'util._extend': typeof util._extend,
      'tls.createSecurePair': typeof tls.createSecurePair, 'buffer.SlowBuffer': typeof buffer.SlowBuffer, 'crypto.Cipher': typeof crypto.Cipher,
      'crypto.createCipher': typeof crypto.createCipher, 'timers.enroll': typeof timers.enroll, 'process.assert': typeof process.assert } });
} else if (mode === 'native') {
  for (const f of args) out({ file: f, ...child('require(process.argv[1])', f, '/') });
} else if (mode === 'require') {
  const [dir, ...pkgs] = args;
  for (const p of pkgs) out({ pkg: p, ...child('require(require.resolve(process.argv[1], { paths: [process.cwd()] }))', p, dir) });
}
