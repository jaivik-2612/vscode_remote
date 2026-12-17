/**
 * Bundles the web app into a single self-contained HTML file.
 *
 * The published page cannot fetch anything from its own origin, so the CSS,
 * the UI script and every pricing module have to be inlined. Rather than
 * maintain a second copy of the app, this rewrites the real sources: each
 * module becomes an IIFE, and its imports become destructuring from the
 * module it imported. Module boundaries survive, so `price` in the tree and
 * `price` in Black-Scholes stay separate.
 */

import { readFile, writeFile, mkdir } from 'node:fs/promises';

/* Dependency order: every module must appear after everything it imports,
   because the bundle is a flat sequence of IIFEs with no resolver. */
const MODULES = [
  { file: 'src/stats.js', global: 'Stats' },
  { file: 'src/blackScholes.js', global: 'BlackScholes' },
  { file: 'src/binomial.js', global: 'Binomial' },
  { file: 'src/impliedVol.js', global: 'ImpliedVol' },
  { file: 'src/series.js', global: 'Series' },
  { file: 'src/market.js', global: 'Market' },
  { file: 'src/history.js', global: 'History' },
  { file: 'src/decision.js', global: 'Decision' },
  { file: 'src/attribution.js', global: 'Attribution' },
  { file: 'src/reverse.js', global: 'Reverse' },
  { file: 'src/hmm.js', global: 'Hmm' },
  { file: 'src/monteCarlo.js', global: 'MonteCarlo' },
  { file: 'src/valuation.js', global: 'Valuation' },
  { file: 'src/ensemble.js', global: 'Ensemble' },
  { file: 'src/index.js', global: 'Engine' },
];

const BY_PATH = {
  './stats.js': 'Stats',
  './blackScholes.js': 'BlackScholes',
  './binomial.js': 'Binomial',
  './impliedVol.js': 'ImpliedVol',
  './series.js': 'Series',
  './market.js': 'Market',
  './history.js': 'History',
  '../src/history.js': 'History',
  './decision.js': 'Decision',
  '../src/decision.js': 'Decision',
  './attribution.js': 'Attribution',
  './reverse.js': 'Reverse',
  './hmm.js': 'Hmm',
  './monteCarlo.js': 'MonteCarlo',
  './valuation.js': 'Valuation',
  './ensemble.js': 'Ensemble',
  './index.js': 'Engine',
  '../src/index.js': 'Engine',
};

/** Collects the names a module exports, so the IIFE can return them. */
function collectExports(source) {
  const names = new Set();
  for (const [, name] of source.matchAll(/^export\s+(?:async\s+)?function\s+(\w+)/gm)) {
    names.add(name);
  }
  for (const [, name] of source.matchAll(/^export\s+const\s+(\w+)/gm)) names.add(name);
  for (const [, name] of source.matchAll(/^export\s+class\s+(\w+)/gm)) names.add(name);
  // `export { a, b as c }` and `export { x } from './y.js'`
  for (const [, clause] of source.matchAll(/^export\s*\{([^}]*)\}/gm)) {
    for (const part of clause.split(',')) {
      const alias = part.trim().split(/\s+as\s+/);
      const name = (alias[1] ?? alias[0]).trim();
      if (name) names.add(name);
    }
  }
  // `export * as stats from './stats.js'`
  for (const [, name] of source.matchAll(/^export\s+\*\s+as\s+(\w+)\s+from/gm)) names.add(name);
  return [...names];
}

/** Rewrites import and export syntax into plain statements. */
function rewrite(source) {
  return source
    // import { a, b } from './x.js'  ->  const { a, b } = Global;
    .replace(/^import\s*\{([^}]*)\}\s*from\s*['"]([^'"]+)['"];?/gms, (whole, clause, path) => {
      const global = BY_PATH[path];
      if (!global) throw new Error(`unmapped import: ${path}`);
      return `const {${clause.replace(/\s+as\s+/g, ': ')}} = ${global};`;
    })
    // import * as ns from './x.js'  ->  const ns = Global;
    .replace(/^import\s*\*\s*as\s+(\w+)\s*from\s*['"]([^'"]+)['"];?/gm, (whole, ns, path) => {
      const global = BY_PATH[path];
      if (!global) throw new Error(`unmapped import: ${path}`);
      return `const ${ns} = ${global};`;
    })
    // export * as ns from './x.js'  ->  const ns = Global;
    .replace(/^export\s*\*\s*as\s+(\w+)\s*from\s*['"]([^'"]+)['"];?/gm, (whole, ns, path) => {
      const global = BY_PATH[path];
      if (!global) throw new Error(`unmapped re-export: ${path}`);
      return `const ${ns} = ${global};`;
    })
    // export { a, b } from './x.js'  ->  const { a, b } = Global;
    .replace(/^export\s*\{([^}]*)\}\s*from\s*['"]([^'"]+)['"];?/gms, (whole, clause, path) => {
      const global = BY_PATH[path];
      if (!global) throw new Error(`unmapped re-export: ${path}`);
      return `const {${clause.replace(/\s+as\s+/g, ': ')}} = ${global};`;
    })
    // export { a as b }  ->  const b = a;
    .replace(/^export\s*\{([^}]*)\};?/gms, (whole, clause) => clause
      .split(',')
      .map((part) => {
        const [from, to] = part.trim().split(/\s+as\s+/);
        return to ? `const ${to.trim()} = ${from.trim()};` : '';
      })
      .join('\n'))
    .replace(/^export\s+(?=(?:async\s+)?function|const|class)/gm, '');
}

async function moduleIife({ file, global }) {
  const source = await readFile(file, 'utf8');
  const exports = collectExports(source);
  const body = rewrite(source);
  return `/* ${file} */\nconst ${global} = (() => {\n${body}\n` +
    `return { ${exports.join(', ')} };\n})();`;
}

const bundle = [];
for (const module of MODULES) bundle.push(await moduleIife(module));
bundle.push(`/* web/app.js */\n${rewrite(await readFile('web/app.js', 'utf8'))}`);

const html = await readFile('web/index.html', 'utf8');
const css = await readFile('web/styles.css', 'utf8');

// The artifact host supplies the document skeleton, so keep only what goes
// inside it: the title, the font link, then the body's own markup.
const body = html.match(/<body>([\s\S]*?)<\/body>/)[1]
  .replace(/\s*<script[\s\S]*?<\/script>\s*/g, '\n');

// The reference data rides along inside the page: the artifact host blocks
// every external request, so anything the page needs must already be there.
// A plain (non-module) script sets the global before the app bundle runs —
// its presence is also how the app knows it is the artifact build.
const marketData = JSON.stringify({
  tickers: JSON.parse(await readFile('data/tickers.json', 'utf8')),
  rates: JSON.parse(await readFile('data/rates.json', 'utf8')),
});

// No webfonts: the page speaks the platform's own face (SF on Apple
// hardware), which is most of what makes it read as native.
const page = `<title>FairShare</title>
<style>
${css}
</style>
${body}
<script>window.__MARKET_DATA__ = ${marketData};
window.__FAIRSHARE_BUILD__ = '__BUILD_MODE__';</script>
<script type="module">
${bundle.join('\n\n')}
</script>
`;

// Each output declares which build it is, so the app can tell "reference
// data is baked in" apart from "this page cannot reach the network" —
// true together only for the artifact, whose host blocks every request.
const forMode = (mode) => page.replace("'__BUILD_MODE__'", `'${mode}'`);

await mkdir('dist', { recursive: true });
await writeFile('dist/option-fair-value.html', forMode('artifact'));
console.log(`dist/option-fair-value.html — ${(page.length / 1024).toFixed(1)} KB`);

// --app additionally emits the same bundle as a complete standalone document
// under dist/app/, which is what the Capacitor shell loads as its webDir.
if (process.argv.includes('--app')) {
  const icon = 'data:image/svg+xml,%3Csvg xmlns=%27http://www.w3.org/2000/svg%27 ' +
    'viewBox=%270 0 32 32%27%3E%3Ctext y=%2726%27 font-size=%2726%27%3E%F0%9F%93%88' +
    '%3C/text%3E%3C/svg%3E';
  // The artifact page opens with <title> and inline <style>; everything from
  // the first body element down belongs after </head>.
  const appPage = forMode('app');
  const split = appPage.indexOf('<header');
  const full = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark light">
<link rel="icon" href="${icon}">
${appPage.slice(0, split)}</head>
<body>
${appPage.slice(split)}
</body>
</html>
`;
  await mkdir('dist/app', { recursive: true });
  await writeFile('dist/app/index.html', full);
  console.log(`dist/app/index.html — ${(full.length / 1024).toFixed(1)} KB (Capacitor webDir)`);
}

/**
 * Renders one of the repo's Markdown legal documents as a standalone page
 * for dist/pwa/.
 *
 * Both app stores demand a privacy policy at a live public URL, and Pages
 * already serves this directory — so the Markdown in the repo stays the one
 * source of truth and the hosted page can never drift from it. The terms of
 * use ride the same path for the same reason. The
 * converter handles only what that document uses (setext-free ATX headings,
 * paragraphs, bold, italic, links); anything richer belongs in a real
 * Markdown library, and this deliberately fails loud rather than guessing.
 */
async function legalPage(source, title) {
  let md = await readFile(source, 'utf8');

  // Google wants "a privacy point of contact or a mechanism to submit
  // inquiries". The repository issue tracker satisfies that on its own, so
  // the policy reads correctly with no address configured; setting
  // FAIRSHARE_CONTACT_EMAIL names the address directly, which is friendlier.
  // Deliberately never emits a placeholder token onto a public page.
  const contact = process.env.FAIRSHARE_CONTACT_EMAIL?.trim();
  if (contact) {
    md = md.replace(
      "the contact\naddress shown on the app's store listing",
      contact);
  }
  const escape = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const inline = (s) => escape(s)
    .replace(/\[([^\]]+)\]\(([^)]+)\)/g, '<a href="$2">$1</a>')
    .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
    .replace(/(^|[^*_])_([^_]+)_/g, '$1<em>$2</em>');

  const body = [];
  for (const block of md.split(/\n{2,}/)) {
    const text = block.trim();
    if (!text) continue;
    const heading = text.match(/^(#{1,6})\s+(.*)$/s);
    if (heading) {
      const level = heading[1].length;
      body.push(`<h${level}>${inline(heading[2].trim())}</h${level}>`);
    } else {
      body.push(`<p>${inline(text.replace(/\s*\n\s*/g, ' '))}</p>`);
    }
  }

  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark light">
<title>FairShare — ${title}</title>
<style>
:root {
  --ground: #f6f7f8; --ink: #191f26; --muted: #5d6771;
  --line: #c7ccd2; --accent: #9a6a08;
}
@media (prefers-color-scheme: dark) {
  :root { --ground: #0a0e12; --ink: #e7ebef; --muted: #97a1ab;
          --line: #29323c; --accent: #ffb52e; }
}
* { box-sizing: border-box; }
body {
  margin: 0; padding: 40px 20px 72px;
  background: var(--ground); color: var(--ink);
  font: 400 16px/1.65 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
}
main { max-width: 680px; margin: 0 auto; }
h1 {
  font: 700 13px/1.4 ui-monospace, "SF Mono", Menlo, Consolas, monospace;
  letter-spacing: .18em; text-transform: uppercase; color: var(--accent);
  margin: 0 0 6px; padding-bottom: 14px; border-bottom: 1px solid var(--line);
}
h2 {
  font: 600 19px/1.3 inherit; margin: 34px 0 10px;
}
p { margin: 0 0 14px; }
em { color: var(--muted); font-style: normal;
     font: 400 13px/1.5 ui-monospace, Menlo, Consolas, monospace; }
a { color: var(--accent); }
footer {
  margin-top: 44px; padding-top: 16px; border-top: 1px solid var(--line);
  font-size: 14px; color: var(--muted);
}
</style>
</head>
<body>
<main>
${body.join('\n')}
<footer>
<a href="./">&larr; Back to FairShare</a> &nbsp;·&nbsp;
<a href="./privacy.html">Privacy</a> &nbsp;·&nbsp;
<a href="./terms.html">Terms</a>
</footer>
</main>
</body>
</html>
`;
}

// --pwa emits an installable web app under dist/pwa/: the standalone
// document plus manifest, icons and a precaching service worker whose cache
// name carries this build's content hash.
if (process.argv.includes('--pwa')) {
  const { createHash } = await import('node:crypto');
  const { copyFile } = await import('node:fs/promises');

  const pwaPage = forMode('pwa');
  const workerSource = await readFile('web/pwa/sw.js', 'utf8');
  const split = pwaPage.indexOf('<header');
  const pwaHead = `<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark light">
<meta name="theme-color" content="#0a0e12">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="FairShare">
<link rel="manifest" href="./manifest.webmanifest">
<link rel="icon" href="./icon-192.png">
<link rel="apple-touch-icon" href="./apple-touch-icon.png">`;
  const registration = `<script>
if ('serviceWorker' in navigator && location.protocol.startsWith('http')) {
  // The whole app is one cached document, so a deploy only reaches an
  // installed home-screen app when a new worker takes over the page. The
  // worker already calls skipWaiting() and claim(), so it takes over as soon
  // as it installs — but nothing told the page, which went on showing the
  // copy it had rendered from the old cache. That is why a home-screen
  // shortcut could sit on an old build across several launches.
  var hadController = !!navigator.serviceWorker.controller;
  var reloading = false;
  var edited = false;

  // Reloading would throw away anything half-typed, so track whether this
  // visit has touched the form at all.
  addEventListener('input', function () { edited = true; }, true);
  addEventListener('change', function () { edited = true; }, true);

  navigator.serviceWorker.addEventListener('controllerchange', function () {
    // A new worker is in charge, so the cache now holds the new build.
    // hadController rules out the very first visit, where control is taken
    // for the first time and there is nothing stale to replace.
    if (reloading || !hadController) return;
    if (edited) return; // next launch picks it up instead of losing the entry
    reloading = true;
    location.reload();
  });

  addEventListener('load', function () {
    navigator.serviceWorker.register('./sw.js').then(function (reg) {
      // Opening from the home screen often resumes the page rather than
      // loading it afresh, and a resume runs no update check of its own, so
      // ask for one whenever the app comes back to the foreground.
      function check() {
        if (document.visibilityState === 'visible') reg.update().catch(function () {});
      }
      // visibilitychange fires at the document, so listen there: a listener on
      // window only catches it while it bubbles, which a synthesised event or
      // a stopped propagation can miss. pageshow covers the back/forward cache
      // restore that an iOS home-screen app resumes through, where no load
      // event runs at all.
      document.addEventListener('visibilitychange', check);
      addEventListener('pageshow', check);
      addEventListener('focus', check);
      check();
    }).catch(function () {
      // Offline, or storage blocked: the app still runs, just without caching.
    });
  });
}
</script>`;
  const pwaDoc = `<!doctype html>
<html lang="en">
<head>
${pwaHead}
${pwaPage.slice(0, split)}</head>
<body>
${pwaPage.slice(split)}
${registration}
</body>
</html>
`;

  // Hash the finished document, not just the page body, and the worker with
  // it. An earlier version hashed only the bundled page and the worker
  // source, which left the registration script out — so a change to the
  // update logic itself produced a byte-identical sw.js, the browser saw no
  // new worker, and the fix could never install itself. The document carries
  // no version string of its own, so hashing it here is not circular.
  const version = createHash('sha256')
    .update(pwaDoc).update(workerSource).digest('hex').slice(0, 12);

  await mkdir('dist/pwa', { recursive: true });
  await writeFile('dist/pwa/index.html', pwaDoc);
  await writeFile('dist/pwa/sw.js', workerSource.replace('__CACHE_VERSION__', version));
  for (const asset of ['manifest.webmanifest', 'icon-192.png', 'icon-512.png', 'apple-touch-icon.png']) {
    await copyFile(`web/pwa/${asset}`, `dist/pwa/${asset}`);
  }
  await writeFile('dist/pwa/privacy.html',
    await legalPage('docs/store/PRIVACY.md', 'Privacy Policy'));
  await writeFile('dist/pwa/terms.html',
    await legalPage('docs/store/TERMS.md', 'Terms of Use'));
  console.log(`dist/pwa/ — installable build, cache fairshare-${version}`);
}
