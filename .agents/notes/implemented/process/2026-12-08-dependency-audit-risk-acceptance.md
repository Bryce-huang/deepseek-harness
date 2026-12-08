# Agent Note: Dependency-audit risk acceptances after the 2026-12-08 remediation

Status: implemented

## Problem

The 2026-12-08 `pnpm audit` sweep reported 114 advisories. The remediation batches (the tar 8.1.5 migration plus five dependency batches) cleared 75 of them. Four packages could not be cleared by any range-compatible bump, and one more was judged not worth clearing. Leaving them silent would let every future audit read as unreviewed debt.

## Decision

Accept the audit residuals for these packages, each recorded with its exposure:

- **extract-zip@2.0.1** (2 high: GHSA-jmr9-qjv8-65gv, GHSA-7pqw-9j4j-h8q3). No patched release exists (2.0.1 is the registry latest). The only callers are two build scripts over hash-verified first-party artifacts: `apps/desktop/scripts/prepare-runtime.ts` (Electron archive from @electron/get with integrity checks) and `scripts/primary-runtime/prepare.ts` (nodejs.org win-x64 zip with sha256 verified; Python wheels sha512-verified with an `onEntry` guard rejecting unexpected `.data` paths). Dev-only, never shipped in a release runtime.
- **vite@5.4.21 on the website chain** (8 advisories from the 6.x lines). Every fix lives in vite >=6.4.2, the 5.4.x line has no patched release, vitepress@1.6.4 hard-pins vite ^5.4.14, and the registry has no vitepress 2.x. The exposure is the website dev server only; the site itself is static documentation.
- **glob@7.2.3** (3 moderate; fixes at >=13.0.7 / >=14.0.6). The declaring parents (electron-builder toolchain, exceljs) lock the 7.x line. Build-time only.
- **minimatch@9.0.9 / 10.2.5 / 10.2.6** (2 moderate; fixes at >=11.0.1 / >=11.0.8). The flagged instances come from toolchain parents declaring ^9/^10; the consumers are build tooling (the electron asar chain among them). The unflagged 3.1.5/5.1.9 instances stay untouched.
- **uuid stays as-is** (1 moderate: GHSA-w5hq-g745-h8pq4, patched >=11.1.1). exceljs and tencentcloud require CJS `require` interop and uuid 14 dropped the `main` field; the flagged usage surface (v3/v5/v6 buffer argument) is narrow.

## Alternatives considered

- **Switching the two extract-zip call sites to the in-tree yauzl@3.4.0** (the `'extract-zip>yauzl'` override precedent exists in pnpm-workspace.yaml) and dropping the dependency: rejected for now as a behavior change needing packaging-flow regression coverage; kept as the separately scoped long-term option.
- **Forcing vite 6 under vitepress 1.6.4**: rejected — vitepress hard-pins ^5.4.14 and has no 2.x release; the override would run an untested major pairing. Revisit when vitepress ships a mainline supporting vite >=6.
- **Cross-major overrides to minimatch 11**: rejected — the flagged consumers are ^9/^10 build tooling, and a major bump of a glob utility inside the electron-builder chain is untested risk for two moderate DoS advisories.
- **Overriding uuid to 11.1.1 or 14**: 14 breaks CJS consumers outright; 11.1.1 touches the exceljs/tencentcloud require path for a narrow moderate. Revisit when the consumers ship a CJS-compatible release.

## Consequences

`pnpm audit --json` continues to report exactly these residuals after the remediation commits: tar 23 (all on the `node-gyp>tar@7.5.22` exemption path — see the `tar` overrides block in pnpm-workspace.yaml; node-gyp 12's streaming unpack needs the tar 7 writable-stream API, and upstream tracks the tar 8 migration in nodejs/node-gyp#3395), vite 8, glob 3, extract-zip 2, minimatch 2, uuid 1. A future audit delta outside this list is unreviewed and needs triage; a change to any exposure fact above updates this note in place.
