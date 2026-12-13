#!/data/data/com.termux/files/usr/bin/env node
// free-pi-cli patch: hard-link fallback for Termux/Android
//
// Upstream saves credentials (and a few other only-if-missing files) with an
// atomic hard link: write a temp file, then link(tmp, dest) so an existing
// dest is never clobbered. On Termux/Android hard-link creation is denied
// with EACCES even in a writable, owner-only directory (verified on device:
// regular writes and rename() work, link() always fails), so first sign-in
// dies with:
//   EACCES: permission denied, link '.../.credentials.json.save-<uuid>'
//     -> '.../.free-pi/agent/credentials.json'
//
// This patch injects __coreTermuxLinkOrCopy() (exclusive-create "wx" +
// copy, preserving the source mode and the no-clobber semantics) and, at
// each link() call site, falls back to it when link() fails with a
// link-denied code (EACCES/EPERM/EXDEV/ENOSYS/EOPNOTSUPP/ENOTSUP). EEXIST
// handling is unchanged: the exclusive create also fails EEXIST, which the
// existing catch logic maps to its upstream outcome.
//
// Sites (free-pi-cli 0.6.35, dist/main-*.js):
//   1. saveJwt onlyIfMissing        — REQUIRED (sign-in credential save)
//   2. clearLocked logout restore   — optional (only on token change)
//   3. writeDriveState onlyIfMissing— optional (agent-drive state)
//   4. agent-drive download no-overwrite — optional
// Bundled identifier aliases (link/open2/errorCode/...) differ per build, so
// they are captured from the bundle text instead of hard-coded. Optional
// sites are patched only when their anchor is present; the required
// sign-in site fails loudly if its anchor disappears, so the installer
// aborts instead of shipping a sign-in that cannot save credentials.
//
// Idempotent: a marker comment + helper are injected on first run; a
// subsequent run exits early. Re-run after every install/update (upstream
// in-place self-update also wipes it — the core wrapper disables that by
// default via FREEPI_NO_AUTO_UPDATE=1).
//
// Usage: node patch-hard-links.js <path-to-free-pi-cli-dist-dir>

const fs = require('fs')
const path = require('path')

const distDir = process.argv[2]
if (!distDir) {
  console.error('free-pi-cli-patch: missing dist dir argument')
  process.exit(1)
}

const MARKER = '/* core-termux free-pi-cli hardlink patch */'
const DENIED = '["EACCES", "EPERM", "EXDEV", "ENOSYS", "EOPNOTSUPP", "ENOTSUP"]'

const HELPER = `${MARKER}
async function __coreTermuxLinkOrCopy(__src, __dest) {
  const __fsp = await import("node:fs/promises");
  const __st = await __fsp.stat(__src);
  const __mode = __st.mode & 511;
  const __fh = await __fsp.open(__dest, "wx", __mode);
  try {
    await __fh.chmod(__mode);
    await __fh.writeFile(await __fsp.readFile(__src));
    await __fh.close();
  } catch (__e) {
    try { await __fh.close(); } catch {}
    try { await __fsp.unlink(__dest); } catch {}
    throw __e;
  }
}
`

// Each site: regex captures (linkAlias, indent, errorCodeAlias, ...) and a
// builder returning the replacement. The captured head (up to and including
// the EEXIST handling) is preserved verbatim; only the final rethrow gains
// the link-denied fallback.
const fallback = (codeFn, errVar, src, dest) =>
  `if (${DENIED}.includes(${codeFn}(${errVar}))) { await __coreTermuxLinkOrCopy(${src}, ${dest}); } else`

const sites = [
  {
    name: 'saveJwt onlyIfMissing (sign-in)',
    required: true,
    // await link(temporaryPath, credentialsPath);
    // } catch (err) {
    //   if (errorCode(err) === "EEXIST")
    //     throw new CredentialsChangedError;
    //   throw err;
    re: /await (\w+)\(temporaryPath, credentialsPath\);\n(\s*)\} catch \(err\) \{\n(\s*if \(\w+\(err\) === "EEXIST"\)\n\s*throw new \w+;\n)\s*throw err;/,
    build: (m) =>
      `await ${m[1]}(temporaryPath, credentialsPath);\n${m[2]}} catch (err) {\n${m[3]}        ${fallback(m[0].match(/\((\w+)\(err\) === "EEXIST"\)/)[1], 'err', 'temporaryPath', 'credentialsPath')} throw err;`
  },
  {
    name: 'clearLocked logout restore',
    required: false,
    // await link(quarantinePath, credentialsPath);
    // } catch (err) {
    //   if (errorCode(err) === "EEXIST") {
    //     throw new Error(`credentials changed again during logout; ...`);
    //   }
    //   throw new Error(`could not safely restore credentials; ...`);
    re: /await (\w+)\(quarantinePath, credentialsPath\);\n(\s*)\} catch \(err\) \{\n(\s*if \(\w+\(err\) === "EEXIST"\) \{\n\s*throw new Error\(`credentials changed again during logout;[^`]*`\);\n\s*\}\n)\s*(throw new Error\(`could not safely restore credentials;[^`]*`\);)/,
    build: (m) =>
      `await ${m[1]}(quarantinePath, credentialsPath);\n${m[2]}} catch (err) {\n${m[3]}    ${fallback(m[0].match(/\((\w+)\(err\) === "EEXIST"\)/)[1], 'err', 'quarantinePath', 'credentialsPath')} ${m[4]}`
  },
  {
    name: 'writeDriveState onlyIfMissing',
    required: false,
    // await link2(tmp, path);
    // } catch (e) {
    //   if (errorCode3(e) === "EEXIST")
    //     return "exists";
    //   throw e;
    re: /await (\w+)\(tmp, path\);\n(\s*)\} catch \(e\) \{\n(\s*if \(\w+\(e\) === "EEXIST"\)\n\s*return "exists";\n)\s*throw e;/,
    build: (m) =>
      `await ${m[1]}(tmp, path);\n${m[2]}} catch (e) {\n${m[3]}        ${fallback(m[0].match(/\((\w+)\(e\) === "EEXIST"\)/)[1], 'e', 'tmp', 'path')} throw e;`
  },
  {
    name: 'agent-drive download no-overwrite',
    required: false,
    // await link2(tmp, final);
    // } catch (e) {
    //   if (errorCode3(e) === "EEXIST")
    //     return { ok: false, text: `... already exists. ...` };
    //   throw e;
    re: /await (\w+)\(tmp, final\);\n(\s*)\} catch \(e\) \{\n(\s*if \(\w+\(e\) === "EEXIST"\)\n\s*return \{ ok: false, text: `[^`]*` \};\n)\s*throw e;/,
    build: (m) =>
      `await ${m[1]}(tmp, final);\n${m[2]}} catch (e) {\n${m[3]}          ${fallback(m[0].match(/\((\w+)\(e\) === "EEXIST"\)/)[1], 'e', 'tmp', 'final')} throw e;`
  }
]

let files
try {
  files = fs.readdirSync(distDir).filter((f) => f.endsWith('.js')).map((f) => path.join(distDir, f))
} catch (e) {
  console.error('free-pi-cli-patch: cannot read dist dir ' + distDir + ': ' + e.message)
  process.exit(1)
}

// The credentials chunk is the file containing the sign-in saveJwt site.
const target = files.find((f) => {
  try { return /onlyIfMissing/.test(fs.readFileSync(f, 'utf8')) && /\(temporaryPath, credentialsPath\)/.test(fs.readFileSync(f, 'utf8')) } catch { return false }
})
if (!target) {
  console.error('free-pi-cli-patch: FAILED to locate saveJwt credentials chunk in ' + distDir)
  process.exit(1)
}

let src = fs.readFileSync(target, 'utf8')

if (src.includes(MARKER)) {
  console.log('free-pi-cli-patch: already applied, skipping')
  process.exit(0)
}

for (const site of sites) {
  const matches = src.match(new RegExp(site.re.source, 'g'))
  const count = matches ? matches.length : 0
  if (count === 0) {
    if (site.required) {
      console.error('free-pi-cli-patch: FAILED to apply "' + site.name + '" — anchor not found in ' + target)
      process.exit(1)
    }
    console.log('free-pi-cli-patch: skipping "' + site.name + '" (anchor not present)')
    continue
  }
  if (count > 1) {
    console.error('free-pi-cli-patch: FAILED to apply "' + site.name + '" — anchor matched ' + count + ' times in ' + target)
    process.exit(1)
  }
  src = src.replace(site.re, (whole, ...rest) => {
    const m = [whole, ...rest.slice(0, rest.length - 2)]
    // build() re-derives the errorCode alias from the full match text
    m[0] = whole
    return site.build(m)
  })
  console.log('free-pi-cli-patch: applied "' + site.name + '"')
}

// Inject after a leading hashbang line if present: a "#!" anywhere else is
// a SyntaxError, and the entry chunk of this bundle starts with one.
if (src.startsWith('#!')) {
  const nl = src.indexOf('\n')
  src = src.slice(0, nl + 1) + HELPER + src.slice(nl + 1)
} else {
  src = HELPER + src
}
fs.writeFileSync(target, src)
console.log('free-pi-cli-patch: hard-link fallback applied to ' + target)
