// eslint-run.mjs <srcdir> <nodeVersion>
// Esegue solo n/no-deprecated-api (eslint-plugin-n) sul sorgente, ignorando config e commenti inline del repo.
// Output: JSON lines {file,line,col,message} e una riga finale {summary:...}.
import { ESLint } from 'eslint';
import nPlugin from 'eslint-plugin-n';
import tsParser from '@typescript-eslint/parser';

const [src, nodeVersion] = process.argv.slice(2);
const IGNORES = ['**/node_modules/**', '**/dist/**', '**/build/**', '**/coverage/**', '**/.git/**',
  '**/*.min.js', '**/vendor/**', '**/public/**', '**/www/**', '**/.angular/**', '**/.next/**', '**/out/**'];

const eslint = new ESLint({
  cwd: src,
  overrideConfigFile: true,
  errorOnUnmatchedPattern: false,
  warnIgnored: false,
  overrideConfig: [
    { ignores: IGNORES },
    {
      files: ['**/*.{js,cjs,mjs,jsx}'],
      languageOptions: { ecmaVersion: 'latest', sourceType: 'module', parserOptions: { ecmaFeatures: { jsx: true } } },
    },
    {
      files: ['**/*.{ts,cts,mts,tsx}'],
      languageOptions: { parser: tsParser, parserOptions: { ecmaFeatures: { jsx: true } } },
    },
    {
      files: ['**/*.{js,cjs,mjs,jsx,ts,cts,mts,tsx}'],
      // global Node/CommonJS dichiarati: senza, con sourceType module il ReferenceTracker non segue require()
      languageOptions: { globals: { require: 'readonly', module: 'writable', exports: 'writable', process: 'readonly', Buffer: 'readonly',
        __dirname: 'readonly', __filename: 'readonly', global: 'readonly', globalThis: 'readonly', setImmediate: 'readonly', URL: 'readonly' } },
      plugins: { n: nPlugin },
      settings: { n: { version: `>=${nodeVersion}` } },
      linterOptions: { noInlineConfig: true, reportUnusedDisableDirectives: 'off', reportUnusedInlineConfigs: 'off' },
      rules: { 'n/no-deprecated-api': 'error' },
    },
  ],
});

const results = await eslint.lintFiles(['.']);
let files = 0, parseErrors = 0, hits = 0;
const parseErrorFiles = [];
for (const r of results) {
  files++;
  const rel = r.filePath.startsWith(src) ? r.filePath.slice(src.length).replace(/^\/+/, '') : r.filePath;
  for (const m of r.messages) {
    if (m.fatal) { parseErrors++; if (parseErrorFiles.length < 20) parseErrorFiles.push(`${rel}: ${m.message}`); continue; }
    if (m.ruleId !== 'n/no-deprecated-api') continue;
    hits++;
    process.stdout.write(JSON.stringify({ file: rel, line: m.line, col: m.column, message: m.message }) + '\n');
  }
}
process.stdout.write(JSON.stringify({ summary: { files, hits, parseErrors, parseErrorFiles } }) + '\n');
