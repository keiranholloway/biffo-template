import { execFileSync, spawnSync } from 'node:child_process'
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { afterEach, describe, expect, it } from 'vitest'
import { anchorToOrigin, writeSatelliteBridge } from '../test-utils/shared-sync-template.js'
import { makeTmpDir } from '../test-utils/tmp.js'

/**
 * `scripts/shared-sync.sh` must prove a candidate shared file against every
 * target repo's OWN gate before opening a PR there, and a candidate that
 * fails that proof in one repo must not stop it shipping to every other repo
 * that proved clean.
 *
 * ## Why
 *
 * Measured 2026-07-29: **84 `chore(shared): sync template-shared files` PRs
 * merged across 12 satellites in one day**, in 7 rounds where one would have
 * done — 33.5% of the estate's entire merge volume, every one of them counted as
 * toil (60.2% that day). Six of the seven rounds carried `scripts/verify.sh`
 * alone, because the gate was being iterated *downstream*: each defect that only
 * exists in a repo that is not the template (a check list tuned to the
 * template's layout, a pytest-cov flag a plugin repo rejects, a `package.json`
 * that is not at the root) cost a full estate-wide lap to find.
 *
 * The script used to be one pass — stage, push, PR, per repo in turn — so a
 * defect found in repo 7 left six PRs already open and the fix meant another
 * round. Phase 1 now rehearses every target BEFORE phase 2 opens anything, so
 * the full verdict table is known first.
 *
 * What phase 2 does with that table changed under biffo-template#1632. It
 * used to ship nothing at all if ANY one target failed rehearsal — including
 * a stray local clone that was never a real satellite. That is not "prove it
 * before it ships", it is "one broken candidate holds the whole estate
 * hostage": measured for real, a single bad local scratch clone blocked the
 * scheduled round, and with it convergence for every one of 14 genuinely
 * passing satellites, for 14 consecutive days. Now a rehearsal FAILURE is
 * contained to its own repo — the same posture the "BLOCKED staging is
 * isolated to its own repo" describe block below already established for a
 * STAGING failure (#1836) — and every repo that rehearsed clean still ships.
 *
 * ## Why this drives the real script instead of reading it
 *
 * Because the assertion that matters is *"the passing repo still gets a PR,
 * and the failing one does not"*, and no amount of grepping the source
 * establishes that. Every collaborator is faked — `gh` is a stub on `PATH`
 * that logs its argv, the template is a synthetic one carrying this repo's
 * real `shared-sync.sh`, and the satellites are real local git clones — so
 * the thing under test is the actual control flow.
 *
 * A stub that made every gate pass would leave the refusal path unproven and
 * green, which is the exact shape of the defects above. So one fixture satellite
 * is deliberately arranged to fail its gate, and the test asserts a push and a
 * `pr create` for the OTHER, passing satellite, and their absence for the
 * failing one.
 */

const scriptUnderTest = 'scripts/shared-sync.sh'

/** The repo root — the directory holding `shared-files.json`. */
function repoRoot(): string {
  let dir = dirname(fileURLToPath(import.meta.url))
  for (let i = 0; i < 10; i += 1) {
    if (existsSync(join(dir, 'shared-files.json'))) return dir
    const parent = dirname(dir)
    if (parent === dir) break
    dir = parent
  }
  // A walk that overshoots would resolve to a directory with no script in it and
  // every assertion below would pass against nothing — the defect
  // skeleton-drift-guard.test.ts's own root resolution had once (#744).
  throw new Error(`could not locate shared-files.json above ${fileURLToPath(import.meta.url)}`)
}

const root = repoRoot()

function git(cwd: string, ...args: string[]): void {
  execFileSync('git', args, { cwd, stdio: 'pipe' })
}

/**
 * A candidate gate. `--list` prints nothing (the installer greps it for nested
 * package directories); a run passes unless the repo holds `GATE-FAILS-HERE`,
 * which is how a fixture repo is made to fail the way a real one does — the
 * candidate file is fine in the template and wrong *there*.
 */
const candidateVerify = `#!/usr/bin/env bash
# set -u only. This stub is executed through \`sh\` by the script under test, and
# writing \`set -uo pipefail\` here reproduced, inside the fixture, the exact
# defect the fixture had just caught in the real script: the runner's sh rejects
# it and every rehearsal reported FAIL for the wrong reason.
set -u
[ "\${1:-}" = "--list" ] && exit 0
if [ -f GATE-FAILS-HERE ]; then
  printf 'verify failed: typecheck\\n'
  exit 1
fi
printf 'verify passed - lint typecheck test\\n'
exit 0
`

const candidateCoverage = `#!/usr/bin/env bash
printf 'gate coverage\\n\\nfixture 3/3\\n'
exit 0
`

interface SatelliteOpts {
  gateFails?: boolean
  /**
   * The flavour marker this repo carries, or `null` for a repo with none —
   * the runner repos and `tabsii-map` are selected by `applies()` for holding
   * the shared bridge alone (`tabsii-data-model-design` is in `excludes`).
   */
  marker?: 'biffo.sibling.json' | 'biffo.plugin.json' | null
  /** Extra files to commit before the run, as `path -> contents`. */
  seedFiles?: Record<string, string>
  /**
   * Write the CURRENT (candidate-matching) `scripts/verify.sh` and
   * `scripts/gate-coverage.sh` instead of the deliberately-stale default, so
   * this repo reports `current` on the `files` list. The mustBeUniform and
   * `--candidates` tests want a repo whose ONLY interesting property is the
   * unrelated path under test — leaving the default staleness in would fail
   * `--check` for a reason those tests are not about, which is exactly the
   * "names the wrong cause" defect AGENTS.md section 4 warns against.
   */
  filesUpToDate?: boolean
}

/** A bare origin plus a clone on `dev`, holding a stale copy of the shared set. */
function makeSatellite(estate: string, name: string, opts: SatelliteOpts = {}): string {
  const origin = join(estate, `${name}.git`)
  mkdirSync(origin, { recursive: true })
  execFileSync('git', ['init', '--bare', '--initial-branch=dev', origin], { stdio: 'pipe' })

  const dir = join(estate, name)
  execFileSync('git', ['clone', origin, dir], { stdio: 'pipe' })
  git(dir, 'config', 'user.email', 'fixture@example.com')
  git(dir, 'config', 'user.name', 'Fixture')
  git(dir, 'config', 'commit.gpgsign', 'false')

  // A sibling marker, so `applies()` selects it for the same reason a real
  // sibling is selected. `null` drops it, leaving the repo selected only by
  // `scripts/verify.sh` below — which is how four real estate repos qualify.
  const marker = opts.marker === undefined ? 'biffo.sibling.json' : opts.marker
  if (marker) writeFileSync(join(dir, marker), '{}\n')
  for (const [rel, contents] of Object.entries(opts.seedFiles ?? {})) {
    mkdirSync(dirname(join(dir, rel)), { recursive: true })
    writeFileSync(join(dir, rel), contents)
  }
  writeFileSync(join(dir, '.gitignore'), '.worktrees/\n')
  mkdirSync(join(dir, 'scripts'), { recursive: true })
  if (opts.filesUpToDate) {
    // Matches the template's candidate copies byte-for-byte, so this repo is
    // `current` on the `files` list and the only signal left in `--check`'s
    // output is whatever the test actually seeded.
    writeFileSync(join(dir, 'scripts/verify.sh'), candidateVerify)
    writeFileSync(join(dir, 'scripts/gate-coverage.sh'), candidateCoverage)
  } else {
    // Deliberately STALE — a previous generation of the shared file, so the
    // repo reads as drifted and becomes a target.
    writeFileSync(join(dir, 'scripts/verify.sh'), '#!/usr/bin/env bash\nexit 0\n')
    writeFileSync(join(dir, 'scripts/gate-coverage.sh'), '#!/usr/bin/env bash\nexit 0\n')
  }
  if (opts.gateFails) writeFileSync(join(dir, 'GATE-FAILS-HERE'), '')
  writeSatelliteBridge(dir)
  git(dir, 'add', '-A')
  git(dir, 'commit', '-m', 'chore: fixture')
  git(dir, 'push', 'origin', 'dev')
  return dir
}

/**
 * A synthetic template: this repo's real `shared-sync.sh`, a manifest naming
 * only the fixture's own shared files, and the candidate copies of them.
 */
function makeTemplate(
  dir: string,
  opts: {
    withSkeletons?: boolean
    mustBeUniform?: Record<string, number>
    keyMustBeUniform?: Record<string, Record<string, number>>
    /**
     * Wires `overridesFloor`. The canonical copy lives at
     * `_skeletons/sibling-template/apps/frontend/package.json`, matching the
     * real manifest's shape, so `skeletonForMarker`/`skeletonDefault` do not
     * need to exist for this alone -- `overridesFloor`'s canonical path is a
     * plain repo-relative path, read directly, independent of `filesFromSkeleton`.
     */
    overridesCanonical?: string
    /**
     * Overrides the candidate `scripts/verify.sh` this template distributes
     * — `scripts/verify.sh` is itself one of the two `files` every satellite
     * syncs, so a satellite's OWN copy is overwritten with this one during
     * staging, before the nested-package installer loop ever runs. A test
     * that needs `verify --list` to emit something (the shared
     * `candidateVerify`'s own `--list` branch is deliberately silent) has to
     * override it HERE, not on the satellite.
     */
    candidateVerifyScript?: string
  } = {},
): void {
  mkdirSync(join(dir, 'scripts'), { recursive: true })
  const manifest: Record<string, unknown> = {
    version: 1,
    files: ['scripts/verify.sh', 'scripts/gate-coverage.sh'],
    appliesTo: ['biffo.sibling.json', 'biffo.plugin.json'],
  }
  if (opts.mustBeUniform) manifest.mustBeUniform = opts.mustBeUniform
  if (opts.keyMustBeUniform) manifest.keyMustBeUniform = opts.keyMustBeUniform
  if (opts.overridesCanonical) {
    const canonicalPath = '_skeletons/sibling-template/apps/frontend/package.json'
    mkdirSync(join(dir, dirname(canonicalPath)), { recursive: true })
    writeFileSync(join(dir, canonicalPath), opts.overridesCanonical)
    manifest.overridesFloor = { 'apps/frontend/package.json': canonicalPath }
  }
  if (opts.withSkeletons) {
    // The two skeleton rulesets differ ON PURPOSE — that is the whole reason
    // `filesFromSkeleton` resolves its source per repo instead of `files`
    // learning a single `target -> source` remap.
    for (const [skeleton, flavour] of [
      ['sibling-template', 'SIBLING'],
      ['plugin-template', 'PLUGIN'],
    ]) {
      mkdirSync(join(dir, '_skeletons', skeleton), { recursive: true })
      writeFileSync(join(dir, '_skeletons', skeleton, 'AGENTS.md'), `${flavour} RULES v2\n`)
      writeFileSync(
        join(dir, '_skeletons', skeleton, 'CLAUDE.md'),
        `# ${flavour} context\n\n@AGENTS.md\n`,
      )
    }
    manifest.filesFromSkeleton = { 'AGENTS.md': 'sync', 'CLAUDE.md': 'seed' }
    manifest.skeletonForMarker = {
      'biffo.sibling.json': 'sibling-template',
      'biffo.plugin.json': 'plugin-template',
    }
    manifest.skeletonDefault = 'sibling-template'
  }
  writeFileSync(join(dir, 'shared-files.json'), JSON.stringify(manifest, null, 2))
  writeFileSync(join(dir, 'scripts/shared-sync.sh'), readFileSync(join(root, scriptUnderTest)))
  chmodSync(join(dir, 'scripts/shared-sync.sh'), 0o755)
  writeFileSync(join(dir, 'scripts/verify.sh'), opts.candidateVerifyScript ?? candidateVerify)
  chmodSync(join(dir, 'scripts/verify.sh'), 0o755)
  writeFileSync(join(dir, 'scripts/gate-coverage.sh'), candidateCoverage)
  chmodSync(join(dir, 'scripts/gate-coverage.sh'), 0o755)

  execFileSync('git', ['init', '--initial-branch=dev', dir], { stdio: 'pipe' })
  git(dir, 'config', 'user.email', 'fixture@example.com')
  git(dir, 'config', 'user.name', 'Fixture')
  git(dir, 'config', 'commit.gpgsign', 'false')
  writeSatelliteBridge(dir)
  git(dir, 'add', '-A')
  git(dir, 'commit', '-m', 'chore: fixture template')
  // On `dev`, so shared-sync's staleness preflight applies to this fixture as
  // it does to a real template checkout. Anchoring it to its own origin gives
  // that check a defined answer the test controls, rather than one that depends
  // on how the preflight currently treats an unreachable remote (#1252).
  anchorToOrigin(dir)
}

/** A `gh` that answers `repo view` and logs every call, so PR creation is observable. */
function makeFakeGh(binDir: string, logFile: string): void {
  mkdirSync(binDir, { recursive: true })
  const gh = join(binDir, 'gh')
  writeFileSync(
    gh,
    `#!/usr/bin/env bash
printf '%s\\n' "$*" >> ${JSON.stringify(logFile)}
if [ "\${1:-}" = "repo" ] && [ "\${2:-}" = "view" ]; then echo dev; exit 0; fi
if [ "\${1:-}" = "pr" ] && [ "\${2:-}" = "create" ]; then echo https://example.invalid/pr/1; exit 0; fi
exit 0
`,
  )
  chmodSync(gh, 0o755)
}

/**
 * A `pnpm` stub reproducing the exact real-world side effect measured live,
 * 2026-09-07, against `tabsii-app`/`biffo-platform-app`'s actual staged
 * `services/api/` (no `package.json` there — both are Python-only): `pnpm
 * install --frozen-lockfile` in a directory with no `package.json` does not
 * fail cleanly, it writes an npm-init-style stub `package.json` (and this
 * lockfile) as a side effect before erroring.
 *
 * NOT the real `pnpm` binary, deliberately — its exact error path for a
 * missing manifest turned out to depend on ambient state this suite cannot
 * control for (confirmed by hand: identical invocations under `/tmp` gave
 * `ERR_PNPM_NO_LOCKFILE` — the stub-writing path — on a first run and
 * `ERR_PNPM_NO_PKG_MANIFEST` — no stub — on every rerun after). The REAL
 * `services/api/package.json` this bug produced is proof the stub-writing
 * path is real; this stub encodes that specific, measured behaviour
 * directly, the same way `makeFakeGh` above stands in for a real external
 * tool rather than depending on its live, unpredictable state.
 */
function makeFakePnpm(binDir: string): void {
  mkdirSync(binDir, { recursive: true })
  const pnpm = join(binDir, 'pnpm')
  writeFileSync(
    pnpm,
    `#!/usr/bin/env bash
if [ ! -f package.json ]; then
  cat > package.json <<'JSON'
{
  "name": "api",
  "version": "1.0.0",
  "description": "",
  "main": "index.js",
  "scripts": {
    "test": "echo \\"Error: no test specified\\" && exit 1"
  },
  "keywords": [],
  "author": "",
  "license": "ISC"
}
JSON
  cat > pnpm-lock.yaml <<'YAML'
lockfileVersion: '9.0'
YAML
  echo "ERR_PNPM_NO_LOCKFILE" >&2
  exit 1
fi
exit 0
`,
  )
  chmodSync(pnpm, 0o755)
}

interface Run {
  status: number | null
  out: string
  ghCalls: string[]
}

const made: string[] = []
afterEach(() => {
  // Worktrees the script staged inside fixture clones hold no state worth
  // keeping, but they DO hold git locks; remove the trees wholesale.
  for (const dir of made.splice(0)) spawnSync('rm', ['-rf', dir], { stdio: 'ignore' })
})

function runSync(
  args: string[],
  opts: {
    failingSatellite?: boolean
    fromWorktree?: boolean
    withSkeletons?: boolean
    mustBeUniform?: Record<string, number>
    keyMustBeUniform?: Record<string, Record<string, number>>
    overridesCanonical?: string
    candidateVerifyScript?: string
    /** Puts `makeFakePnpm`'s stub ahead of the real `pnpm` on `PATH`. */
    fakePnpm?: boolean
    /** Body of a stub `pnpm` on `PATH`. */
    pnpmStub?: string
    /** Body of a stub `npm` on `PATH`; with `tag`, the template is tagged `core-v<tag>`. */
    fakeNpm?: string
    tag?: string
    satellites?: Array<[string, SatelliteOpts]>
    /**
     * Runs after every satellite is cloned and seeded, but before the script
     * under test is invoked -- the hook point for tests that need to plant
     * state the script itself never creates (biffo-template#1836: a foreign
     * worktree already sitting on `chore/sync-shared` before the round even
     * starts, the real shape of both #1785's incident and #1829's fix).
     */
    beforeRun?: (satellites: string[]) => void
  } = {},
): {
  run: Run
  estate: string
  template: string
  satellites: string[]
} {
  const base = makeTmpDir('shared-sync')
  made.push(base)
  const estate = join(base, 'estate')
  mkdirSync(estate, { recursive: true })

  // The template lives INSIDE the estate directory, exactly as biffo-template
  // does in ~/code. That is what makes the "do not target yourself" exclusion
  // load-bearing rather than incidental.
  const template = join(estate, 'biffo-template')
  makeTemplate(template, {
    withSkeletons: opts.withSkeletons,
    mustBeUniform: opts.mustBeUniform,
    keyMustBeUniform: opts.keyMustBeUniform,
    overridesCanonical: opts.overridesCanonical,
    candidateVerifyScript: opts.candidateVerifyScript,
  })

  const satellites = (
    opts.satellites ?? [
      ['sat-alpha', {}],
      ['sat-beta', { gateFails: opts.failingSatellite }],
    ]
  ).map(([name, satOpts]) => makeSatellite(estate, name, satOpts))

  opts.beforeRun?.(satellites)

  const logFile = join(base, 'gh-calls.log')
  writeFileSync(logFile, '')
  const binDir = join(base, 'bin')
  makeFakeGh(binDir, logFile)
  if (opts.fakePnpm) makeFakePnpm(binDir)
  if (opts.pnpmStub !== undefined) {
    writeFileSync(join(binDir, 'pnpm'), `#!/usr/bin/env bash\n${opts.pnpmStub}\n`)
    chmodSync(join(binDir, 'pnpm'), 0o755)
  }
  if (opts.fakeNpm !== undefined) {
    writeFileSync(join(binDir, 'npm'), `#!/usr/bin/env bash\n${opts.fakeNpm}\n`)
    chmodSync(join(binDir, 'npm'), 0o755)
  }
  if (opts.tag) git(template, 'tag', `core-v${opts.tag}`)

  let scriptDir = template
  if (opts.fromWorktree) {
    // AGENTS.md section 1 mandates that all work happens in a linked worktree,
    // so this is the ONLY way the script is ever legitimately invoked while a
    // shared file is being iterated on.
    const wt = join(template, '.worktrees', 'candidate')
    git(template, 'worktree', 'add', '-q', wt, '-b', 'feat/candidate')
    scriptDir = wt
  }

  // `overridesFloor`'s canonical path is read relative to the process's own
  // working location (see the comment above the OVERRIDES_FLOOR block in the
  // script under test), matching every documented invocation. Omitting the
  // `cwd` below would resolve that path against the test runner's location
  // instead and misreport every canonical read as unparsable --
  // `shared-sync-deliver-overrides.test.ts`'s `runDeliver` hit exactly this
  // and documents it the same way.
  const res = spawnSync('sh', [join(scriptDir, scriptUnderTest), '--estate', estate, ...args], {
    encoding: 'utf8',
    cwd: scriptDir,
    env: {
      ...process.env,
      PATH: `${binDir}:${process.env.PATH ?? ''}`,
      SHARED_SYNC_NPM_VIEW_TRIES: '2',
      SHARED_SYNC_NPM_VIEW_WAIT: '0',
    },
    timeout: 120_000,
  })

  const ghCalls = readFileSync(logFile, 'utf8').split('\n').filter(Boolean)
  return {
    run: { status: res.status, out: `${res.stdout ?? ''}${res.stderr ?? ''}`, ghCalls },
    estate,
    template,
    satellites,
  }
}

/** Does the satellite's origin carry the sync branch? i.e. did anything get pushed? */
function originHasSyncBranch(satellite: string): boolean {
  const res = spawnSync(
    'git',
    ['-C', satellite, 'ls-remote', '--heads', 'origin', 'chore/sync-shared'],
    {
      encoding: 'utf8',
    },
  )
  return (res.stdout ?? '').trim().length > 0
}

/** The content of a path on the satellite's PUSHED `chore/sync-shared` branch --
 * i.e. what actually reached the remote, not what a local worktree staged. The
 * satellite clone's own refs do not know about it until fetched: `ship_repo`
 * pushes from a SEPARATE staged worktree, not from this clone. */
function pushedFile(satellite: string, path: string): string | null {
  const fetch = spawnSync('git', ['-C', satellite, 'fetch', '-q', 'origin', 'chore/sync-shared'], {
    encoding: 'utf8',
  })
  if (fetch.status !== 0) return null
  const res = spawnSync('git', ['-C', satellite, 'show', `FETCH_HEAD:${path}`], {
    encoding: 'utf8',
  })
  return res.status === 0 ? res.stdout : null
}

/**
 * Strip ANSI colour codes so a multi-field report line can be matched with a
 * single `\s+`-joined regex. The mustBeUniform/--candidates report colours
 * only the verdict WORD (`WORSENED`, `at baseline`, ...), so an escape
 * sequence sits directly between it and the padding that follows -- `\s+`
 * does not span it, and a naive regex fails against real, correct output for
 * a reason that has nothing to do with what the test is asserting.
 */
function stripAnsi(s: string): string {
  // eslint-disable-next-line no-control-regex -- \x1b IS the control character being stripped.
  return s.replace(/\x1b\[[0-9;]*m/g, '')
}

describe('shared-sync rehearsal and the npm publish race', () => {
  it('reports "not yet published" once, not a FAIL per satellite', () => {
    const { run } = runSync(['--rehearse'], {
      tag: '9.9.9',
      fakeNpm:
        'echo "npm error code E404" >&2; echo "npm error A complete log of this run can be found in: x" >&2; exit 1',
    })
    const out = stripAnsi(run.out)
    expect(out.match(/CLI 9\.9\.9 not yet published/g)).toHaveLength(1)
    expect(out).not.toMatch(/\bFAIL\b/)
    expect(out).not.toMatch(/PASS/)
    expect(run.status).toBe(1)
  }, 120_000)

  it('proceeds to rehearse when the pinned version is published', () => {
    const { run } = runSync(['--rehearse'], { tag: '9.9.9', fakeNpm: 'echo 9.9.9' })
    expect(run.out).not.toMatch(/not yet published/)
    expect(run.out).toMatch(/sat-alpha\s+.*PASS/)
  }, 120_000)

  it('surfaces the `npm error code` line when a rehearsal fails on an npm error', () => {
    const { run } = runSync(['--rehearse'], {
      candidateVerifyScript: `#!/usr/bin/env bash
[ "\${1:-}" = "--list" ] && exit 0
echo "npm error code ETARGET" >&2
echo "npm error notarget No matching version found" >&2
echo "npm error A complete log of this run can be found in: /x/y.log" >&2
exit 1
`,
    })
    const out = stripAnsi(run.out)
    expect(out).toMatch(/sat-alpha\s+FAIL\s+npm error code ETARGET/)
    expect(out).not.toMatch(/FAIL\s+npm error A complete log/)
  }, 120_000)
})

describe('shared-sync rehearsal', () => {
  it('rehearses every target and reports the gate it ran, without opening a PR', () => {
    const { run } = runSync(['--rehearse'])

    expect(run.out).toMatch(/rehearsing 2 repos/)
    expect(run.out).toMatch(/sat-alpha\s+.*PASS/)
    expect(run.out).toMatch(/sat-beta\s+.*PASS/)
    // The coverage number comes from the candidate gate-coverage.sh, proving the
    // rehearsal ran the CANDIDATE files rather than the repo's stale copies.
    expect(run.out).toMatch(/covers 3\/3/)
    expect(run.status).toBe(0)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toEqual([])
  }, 120_000)

  it('runs under a /bin/sh without pipefail, which is how it is invoked', () => {
    // CI caught this the first time anything executed the script off the
    // workstation. It opened `set -uo pipefail` under a `#!/usr/bin/env bash`
    // shebang while every documented invocation — AGENTS.md section 9,
    // docs/practices/standards/local-gates.md, scripts/practices-daily.sh — is
    // `sh scripts/shared-sync.sh`. The workstation's dash is 0.5.12, which
    // accepts `-o pipefail`; the runner's sh is older and exits at that line
    // with `set: Illegal option -o pipefail` before parsing an argument.
    //
    // The behavioural half of this guard is every other test in this file: they
    // invoke the real script through `sh`, so on a machine with a strict sh they
    // all fail. That is exactly what happened, and it is also why they cannot be
    // relied on alone — on a machine whose dash tolerates pipefail they stay
    // green. Hence the textual assertion, which fails everywhere.
    const src = readFileSync(join(root, scriptUnderTest), 'utf8')
    const setLines = src.split('\n').filter((l) => /^\s*set\s+-/.test(l))
    expect(setLines.length).toBeGreaterThan(0)
    for (const line of setLines) {
      expect(
        line,
        `${scriptUnderTest} is run as \`sh <script>\`; pipefail must be probed, not assumed`,
      ).not.toMatch(/pipefail/)
    }
    expect(src, 'enable pipefail only where the shell has it').toMatch(
      /\(set -o pipefail\) 2>\/dev\/null && set -o pipefail/,
    )
  })

  it('ships the passing repo even though the candidate fails its gate in ANOTHER (biffo-template#1632)', () => {
    const { run, satellites } = runSync([], { failingSatellite: true })

    expect(run.out).toMatch(/rehearsal failed in 1 repo\(s\)/)
    expect(run.out).toMatch(/sat-beta\s+.*FAIL/)
    expect(run.out).toMatch(/verify failed: typecheck/)
    // A rehearsal failure is still a failure -- the round's exit code says so
    // -- but it is no longer an ABORT: the round still does everything it can.
    expect(run.status).toBe(1)

    // The assertion this test exists for, and the exact inverse of what it
    // asserted before #1632: sat-alpha rehearsed clean and still ships even
    // though sat-beta, later in the same target list, failed its own gate.
    // Pre-fix, sat-beta's FAIL fed a counter that aborted the whole round
    // before phase 2 ever ran -- one bad candidate (in the real incident, a
    // stray local scratch clone that was never a satellite at all) blocked
    // convergence for every genuinely passing satellite, for 14 consecutive
    // days.
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)
    expect(originHasSyncBranch(satellites[0])).toBe(true)
    expect(originHasSyncBranch(satellites[1])).toBe(false)
  }, 120_000)

  it('reports every repo failed, with no PR anywhere, when EVERY repo fails rehearsal', () => {
    // The degenerate case, mirroring "blocks every repo individually... when
    // EVERY repo has debris" below: nothing to compare against, so nothing
    // should crash or silently report success. This is what the round looked
    // like every night for 14 days under the pre-#1632 behaviour too -- the
    // difference is that it no longer generalises to "and therefore neither
    // does any OTHER, unrelated repo" once a real passing satellite exists.
    const { run, satellites } = runSync([], {
      satellites: [
        ['sat-gamma', { gateFails: true }],
        ['sat-delta', { gateFails: true }],
      ],
    })

    expect(run.status).toBe(1)
    expect(run.out).toMatch(/rehearsal failed in 2 repo\(s\)/)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toEqual([])
    for (const s of satellites) expect(originHasSyncBranch(s)).toBe(false)
  }, 120_000)

  it('ships every repo once the rehearsal is clean', () => {
    const { run, satellites } = runSync([])

    expect(run.out).toMatch(/rehearsal clean in every repo/)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(2)
    expect(run.status).toBe(0)
    for (const s of satellites) expect(originHasSyncBranch(s)).toBe(true)
  }, 120_000)

  // #1160's second suggested fix: phase 2 stages a worktree per repo and used
  // to leave it behind once its PR was open, so `.worktrees/shared-sync`
  // persisted between rounds -- an AGENTS.md section 1 hygiene gap, and
  // unnecessary extra surface for the (still unexplained) disappearance the
  // guard in the previous describe block is named for. It does not explain
  // that disappearance; it only stops a worktree that survived BOTH phases
  // from lingering once shipped.
  it('reaps the staged worktree after a successful ship, so it does not persist between rounds', () => {
    const { run, satellites } = runSync([])

    expect(run.status).toBe(0)
    for (const s of satellites) {
      expect(existsSync(join(s, '.worktrees', 'shared-sync'))).toBe(false)
    }
    // The PR still went out -- reaping the worktree must not be mistaken for
    // reaping the work.
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(2)
  }, 120_000)

  it('leaves the failing repo staged to look at, and reaps the ones that passed', () => {
    const { run, estate } = runSync([], { failingSatellite: true })

    expect(run.status).toBe(1)
    expect(existsSync(join(estate, 'sat-beta', '.worktrees', 'shared-sync'))).toBe(true)
    expect(existsSync(join(estate, 'sat-alpha', '.worktrees', 'shared-sync'))).toBe(false)
  }, 120_000)

  it('never targets the template itself, even when run from one of its worktrees', () => {
    // The exclusion used to be `[ "$d" = "$TEMPLATE_ROOT" ]`, an identity on the
    // working-tree PATH. From a worktree, TEMPLATE_ROOT is
    // `.worktrees/<name>` and the primary checkout beside it looks like any
    // other repo carrying scripts/verify.sh — it has no biffo.core.json and no
    // sibling marker, so nothing else excluded it. It stayed invisible only
    // because a primary checkout is normally byte-identical to origin/dev and so
    // reported `current`; the moment a candidate differs — the only reason to
    // run this at all — the template became a target of its own distribution.
    const { run } = runSync(['--rehearse'], { fromWorktree: true })

    expect(run.out).not.toMatch(/biffo-template/)
    expect(run.out).toMatch(/rehearsing 2 repos/)
    expect(run.status).toBe(0)
  }, 120_000)

  it('backfills a missing file, from the skeleton matching the repo, without clobbering a seeded one', () => {
    // #1150: eleven of seventeen estate repos held NEITHER `AGENTS.md` NOR
    // `CLAUDE.md` — not a stale copy, nothing — so an agent opening `tabsii-crm`
    // got no worktree discipline, no honest-push rule and no never-merge-red.
    // `files` creates but cannot remap a path; `filesIfPresent` remaps but never
    // creates. This asserts the third list does all four things at once, because
    // the whole point is that no single existing list could.
    const { estate } = runSync(['--rehearse'], {
      withSkeletons: true,
      satellites: [
        // A sibling with neither file — the six wave-1 repos.
        ['sat-sibling', {}],
        // A plugin repo, which must NOT receive the sibling ruleset.
        ['sat-plugin', { marker: 'biffo.plugin.json' }],
        // A repo with no marker at all, holding a stale ruleset and a CLAUDE.md
        // it has made its own. Selected only by `scripts/verify.sh`.
        [
          'sat-bare',
          {
            marker: null,
            seedFiles: {
              'AGENTS.md': 'ANCIENT RULES v1\n',
              'CLAUDE.md': '# This repo is a Terraform runner fleet\n\n@AGENTS.md\n',
            },
          },
        ],
      ],
    })
    const staged = (name: string, file: string) =>
      readFileSync(join(estate, name, '.worktrees', 'shared-sync', file), 'utf8')

    // Created where absent, from the flavour's own skeleton.
    expect(staged('sat-sibling', 'AGENTS.md')).toBe('SIBLING RULES v2\n')
    expect(staged('sat-sibling', 'CLAUDE.md')).toContain('@AGENTS.md')
    expect(staged('sat-plugin', 'AGENTS.md')).toBe('PLUGIN RULES v2\n')
    expect(staged('sat-plugin', 'CLAUDE.md')).toContain('# PLUGIN context')

    // `sync` overwrites a stale copy — AGENTS.md drifting 68 lines behind in
    // tabsii (#559) is the injury this mechanism exists for. A marker-less repo
    // resolves through `skeletonDefault`.
    expect(staged('sat-bare', 'AGENTS.md')).toBe('SIBLING RULES v2\n')

    // `seed` does not. Four of the repos being backfilled are not sibling apps,
    // so overwriting CLAUDE.md would assert in each of them that they are one.
    expect(staged('sat-bare', 'CLAUDE.md')).toBe(
      '# This repo is a Terraform runner fleet\n\n@AGENTS.md\n',
    )
  }, 120_000)

  it('reports a missing seeded file as drift, and a divergent one as the repo’s business', () => {
    const { run } = runSync(['--check'], {
      withSkeletons: true,
      satellites: [
        ['sat-missing', {}],
        [
          'sat-owned',
          {
            seedFiles: {
              'AGENTS.md': 'SIBLING RULES v2\n',
              'CLAUDE.md': '# Locally written context\n\n@AGENTS.md\n',
            },
          },
        ],
      ],
    })

    // Both fixtures hold a stale `scripts/verify.sh`, so both are DRIFTED; the
    // assertion is about WHICH paths each is reported behind on.
    const line = (name: string) =>
      // eslint-disable-next-line no-control-regex
      (run.out.split('\n').find((l) => l.startsWith(name)) ?? '').replace(/\[[0-9;]*m/g, '')

    expect(line('sat-missing')).toContain('AGENTS.md(missing)')
    expect(line('sat-missing')).toContain('CLAUDE.md(missing)')

    // The point of `seed`: a repo that wrote its own copy is not behind on
    // anything. Reporting it as drift would make --check permanently red in
    // exactly the repos that did the right thing.
    expect(line('sat-owned')).toContain('scripts/verify.sh')
    expect(line('sat-owned')).not.toContain('CLAUDE.md')
    expect(line('sat-owned')).not.toContain('AGENTS.md')
    expect(run.status).toBe(1)
  }, 120_000)

  it('--no-rehearse says so on the way past, rather than skipping quietly', () => {
    // AGENTS.md section 7: a gate may be loosened in the open, never silently.
    const { run } = runSync(['--no-rehearse'], { failingSatellite: true })

    expect(run.out).toMatch(/--no-rehearse: shipping 2 repos unproven/)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(2)
  }, 120_000)

  // #1295's own symptom: `applies()` used to read the working tree instead of
  // the ref, so a fixture estate could survey every repo, exclude every one of
  // them, and still exit 0 with `run-start(rehearse)` immediately followed by
  // `run-end` and no staging events in between -- a well-formed empty pass
  // earned by reading nothing. That root cause is fixed (#1292), but the
  // failure MODE -- zero repos surveyed reported as a clean run -- is worth a
  // guard of its own, independent of what caused it: #1291 named exactly this
  // shape for the dependency audits ("this audit checked nothing. That is a
  // configuration error, not a pass.").
  it('fails loudly when the estate resolves to zero repos, in every mode', () => {
    // No satellites at all: the estate holds only the template, which is
    // always excluded, so the survey loop's `applies()`/`.git` filters never
    // let a single repo through -- this is what a fixture that failed to seed
    // any clones looks like, and it must not be silently indistinguishable
    // from "0 drifted".
    const zero = { satellites: [] as Array<[string, SatelliteOpts]> }

    const checkRun = runSync(['--check'], zero)
    expect(checkRun.run.status).not.toBe(0)
    expect(checkRun.run.out).toMatch(/surveyed zero repos/)

    const rehearseRun = runSync(['--rehearse'], zero)
    expect(rehearseRun.run.status).not.toBe(0)
    expect(rehearseRun.run.out).toMatch(/surveyed zero repos/)
    // Never reached Phase 1 -- nothing to rehearse and no PR to open.
    expect(rehearseRun.run.out).not.toMatch(/rehearsing/)

    const shipRun = runSync([], zero)
    expect(shipRun.run.status).not.toBe(0)
    expect(shipRun.run.out).toMatch(/surveyed zero repos/)
    expect(shipRun.run.ghCalls.filter((c) => c.startsWith('pr create'))).toEqual([])
  }, 120_000)
})

/**
 * biffo-template#1836: a second, independent prosecution of #1827's #1829
 * fix found it REOPENS the original #1785 bug for #1785's own real-world
 * case. #1829 made `reclaim_sync_branch` refuse -- correctly -- to
 * force-remove a foreign worktree it cannot prove is safe: "clean working
 * tree, unmerged commit" is the exact shape of both real debris from a
 * rejected PR attempt AND a real abandoned investigation, and git plumbing
 * alone cannot tell them apart (see the comment on `reclaim_sync_branch`
 * itself). That refusal has to stay.
 *
 * What had to change is what the CALLER did with it. Before this fix, that
 * refusal fed the exact same `rehearsal_failures` counter a genuinely broken
 * candidate file does -- and that counter's whole purpose (per the comment
 * above the phase-1 loop) is to stop the round shipping an UNSAFE CHANGE
 * anywhere once it is proven unsafe in one repo. A repo's own local git
 * housekeeping being unable to stage is not that: it says nothing about
 * whether the candidate files are safe for every OTHER repo. Folding the two
 * together is exactly how #1785 happened (one stray `tabsii-crm` worktree
 * blocked shared-file distribution to the entire estate for 5 consecutive
 * days), and leaving #1829's refusal wired into the same counter reproduces
 * it for debris instead of for a network blip.
 *
 * These tests drive the REAL script exactly as `shared-sync rehearsal` above
 * does, with one repo's foreign worktree planted before the round starts --
 * the only way to prove the round-wide blast radius rather than
 * `reclaim_sync_branch`'s own return value in isolation (already covered by
 * shared-sync-foreign-worktree-reclaim.test.ts).
 */
/**
 * `verify --list`'s per-package installer must not run `pnpm` in a directory
 * that has no `package.json` (#shared-sync-pnpm-stub).
 *
 * `pnpm install --frozen-lockfile` against an empty directory does not fail
 * cleanly — it treats the directory as an implicit new package and WRITES a
 * stub `package.json` (an npm-init placeholder) plus a lockfile as a side
 * effect before erroring, and the installer's own `||` fallback chain then
 * reaches `uv sync`, which succeeds — so the loop reports no error and the
 * stub sails through `git add -A` into the sync commit unnoticed. Measured
 * live, 2026-09-07: `tabsii-app` and `biffo-platform-app`, both Python-only
 * in `services/api`, each picked up a bogus `services/api/package.json` +
 * `pnpm-lock.yaml` this way, and their own gate then correctly failed on the
 * stub's own placeholder "test" script in an otherwise Python-only service.
 *
 * Drives the real script exactly as the rehearsal tests above do — the
 * assertion that matters is what actually reaches the satellite's pushed
 * branch, not a theory about the installer's control flow.
 */
describe('the nested-package installer never runs pnpm where there is no package.json (#shared-sync-pnpm-stub)', () => {
  const verifyListsServicesApi = `#!/usr/bin/env bash
set -u
[ "\${1:-}" = "--list" ] && { printf -- '--directory ./services/api\\n'; exit 0; }
if [ -f GATE-FAILS-HERE ]; then
  printf 'verify failed: typecheck\\n'
  exit 1
fi
printf 'verify passed - lint typecheck test\\n'
exit 0
`

  it('leaves no stray package.json/lockfile in a Python-only nested package', () => {
    const { satellites } = runSync([], {
      candidateVerifyScript: verifyListsServicesApi,
      fakePnpm: true,
      satellites: [
        [
          'sat-python-nested',
          {
            seedFiles: {
              'services/api/pyproject.toml': '[project]\nname = "fixture-api"\nversion = "0.1.0"\n',
            },
          },
        ],
      ],
    })
    const [satellite] = satellites
    if (!satellite) throw new Error('expected exactly one satellite')

    // The seed itself reached the pushed branch — proves the fixture actually
    // exercised the installer loop rather than skipping it for an unrelated
    // reason (a `--list` parse miss, a staging failure, ...).
    expect(pushedFile(satellite, 'services/api/pyproject.toml')).toContain('fixture-api')

    // The bug's own signature: pnpm's accidental stub, and the lockfile it
    // writes alongside it.
    expect(pushedFile(satellite, 'services/api/package.json')).toBeNull()
    expect(pushedFile(satellite, 'services/api/pnpm-lock.yaml')).toBeNull()
  })
})

describe('BLOCKED staging is isolated to its own repo (biffo-template#1836)', () => {
  /**
   * Plants a foreign worktree on `chore/sync-shared` holding a clean working
   * tree but an UNMERGED commit -- #1785's actual reported debris
   * (`.worktrees/pr379-gh-fix`, "debris from one of PR#379's rejected
   * remediation attempts") and #1829's refusal case are the same shape.
   * `reclaim_sync_branch` must refuse to touch this; that refusal is not
   * what this suite is testing (shared-sync-foreign-worktree-reclaim.test.ts
   * already proves it in isolation) -- this suite proves the ROUND survives
   * it.
   */
  function plantForeignDebris(satellite: string): void {
    const foreign = join(satellite, '.worktrees', 'pr379-gh-fix')
    execFileSync('git', [
      '-C',
      satellite,
      'worktree',
      'add',
      '-q',
      foreign,
      '-b',
      'chore/sync-shared',
      'origin/dev',
    ])
    writeFileSync(join(foreign, 'debris.txt'), 'rejected remediation attempt\n')
    git(foreign, 'add', 'debris.txt')
    git(foreign, 'commit', '-m', 'debris from a rejected PR attempt')
  }

  it('ships the healthy repo even though ANOTHER repo has undestroyable foreign debris', () => {
    const { run, satellites } = runSync([], {
      satellites: [
        ['sat-alpha', {}],
        ['sat-blocked', {}],
      ],
      beforeRun: (sats) => plantForeignDebris(sats[1]),
    })

    // sat-blocked is correctly refused -- reported, not destroyed -- and the
    // run as a whole still reports failure so this never reads as quietly
    // clean.
    expect(run.out).toMatch(/sat-blocked\s+.*CANNOT STAGE/)
    expect(run.out).toContain('blocked from staging')
    expect(run.status).toBe(1)

    // The assertion this suite exists for, and the exact inverse of "opens no
    // PR in ANY repo when the candidate fails its gate in ONE" above: THIS
    // failure is local to sat-blocked's own git state, not evidence the
    // candidate files are unsafe, so sat-alpha -- which staged perfectly
    // cleanly -- still ships. Pre-fix, sat-blocked's CANNOT STAGE fed the
    // same counter a broken candidate file does, the round printed "NOTHING
    // was pushed and no PR was opened", and sat-alpha got nothing either.
    expect(run.out).toMatch(/rehearsal clean in every other repo/)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)
    expect(originHasSyncBranch(satellites[0])).toBe(true)
    expect(originHasSyncBranch(satellites[1])).toBe(false)

    // And #1829's guarantee still holds: the debris itself is exactly where
    // it was, never force-removed.
    const list = execFileSync('git', ['-C', satellites[1], 'worktree', 'list'], {
      encoding: 'utf8',
    })
    expect(list).toContain('pr379-gh-fix')
  }, 120_000)

  it('blocks every repo individually, with no PR anywhere, when EVERY repo has debris', () => {
    // The degenerate case: nothing to compare against, so nothing should
    // crash or silently report success either.
    const { run, satellites } = runSync([], {
      satellites: [
        ['sat-blocked-a', {}],
        ['sat-blocked-b', {}],
      ],
      beforeRun: (sats) => {
        plantForeignDebris(sats[0])
        plantForeignDebris(sats[1])
      },
    })

    expect(run.status).toBe(1)
    expect(run.out).toContain('2 repo(s) blocked from staging')
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toEqual([])
    for (const s of satellites) expect(originHasSyncBranch(s)).toBe(false)
  }, 120_000)
})

/**
 * `mustBeUniform` (#1108): the fourth list, and the only one that never
 * writes. It asserts that a path should read identically across every repo
 * that holds it, and `--check` fails a path only when its LIVE variant count
 * EXCEEDS the baseline recorded for it — the same posture
 * `biffo.orphan-baseline.json` established for the core-upgrade orphan
 * ratchet (`cli/src/lib/core-upgrade.ts`): pre-existing residue never
 * hard-blocks, only a NEW regression does.
 *
 * These fixtures use `filesUpToDate: true` so `scripts/verify.sh` /
 * `scripts/gate-coverage.sh` are current in every satellite — the ONLY signal
 * left in `--check`'s output is whatever each test seeds under
 * `mustBeUniform`, so a passing assertion here means the ratchet passed, not
 * that an unrelated `files` entry happened to as well.
 */
describe('mustBeUniform ratchet (#1108)', () => {
  it('reports a path at its recorded baseline, and does not fail --check', () => {
    const { run } = runSync(['--check'], {
      mustBeUniform: { 'shared/thing.txt': 2 },
      satellites: [
        ['sat-alpha', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'content-A\n' } }],
        ['sat-beta', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'content-B\n' } }],
      ],
    })

    expect(run.out).toMatch(
      /at baseline\s+shared\/thing\.txt\s+2 variants across 2 repos \(baseline 2\)/,
    )
    expect(run.status).toBe(0)
  }, 120_000)

  it('fails --check when a path is one variant worse than its baseline', () => {
    // This is the test that must fail against the UNMODIFIED script, and for
    // the right reason: not because of a crash or a missing flag, but because
    // nothing recognises `mustBeUniform` at all, so no WORSENED verdict is
    // ever printed and `--check` exits 0. Proven by hand before implementing
    // (see the PR body); this is the regression guard for that proof.
    const { run } = runSync(['--check'], {
      mustBeUniform: { 'shared/thing.txt': 2 },
      satellites: [
        ['sat-alpha', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'content-A\n' } }],
        ['sat-beta', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'content-B\n' } }],
        ['sat-gamma', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'content-C\n' } }],
      ],
    })

    // stripAnsi: the verdict word alone is colour-wrapped, and the escape
    // sequence sits directly between it and the padding, which `\s+` cannot
    // span.
    expect(stripAnsi(run.out)).toMatch(
      /WORSENED\s+shared\/thing\.txt\s+3 variants across 3 repos \(baseline 2\)/,
    )
    expect(run.out).toMatch(/mustBeUniform path exceeded its baseline/)
    expect(run.status).toBe(1)
  }, 120_000)

  it('reports a path that converged, and says the baseline can be lowered', () => {
    // Baseline recorded at 3; the estate has since converged to a single
    // variant. A ratchet that only ever tightens on failure and never notices
    // improvement is a number nobody trusts enough to lower by hand.
    const { run } = runSync(['--check'], {
      mustBeUniform: { 'shared/thing.txt': 3 },
      satellites: [
        ['sat-alpha', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'same-content\n' } }],
        ['sat-beta', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'same-content\n' } }],
      ],
    })

    expect(run.out).toMatch(
      /uniform\s+shared\/thing\.txt\s+uniform across 2 repos \(baseline 3 -- lower it to 1\)/,
    )
    // Converging is not a failure — only EXCEEDING the baseline is.
    expect(run.status).toBe(0)
  }, 120_000)

  it('does not count a repo missing the path as a holder or a variant', () => {
    const { run } = runSync(['--check'], {
      mustBeUniform: { 'shared/thing.txt': 1 },
      satellites: [
        ['sat-alpha', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'same-content\n' } }],
        ['sat-beta', { filesUpToDate: true, seedFiles: { 'shared/thing.txt': 'same-content\n' } }],
        // Holds neither the marker path's content nor is excluded from
        // `applies()` — it is a real applicable repo that simply never
        // received this particular file, exactly like a repo `files` has not
        // reached yet. It must not inflate the holder count to 3.
        ['sat-gamma', { filesUpToDate: true }],
      ],
    })

    expect(run.out).toMatch(/uniform\s+shared\/thing\.txt\s+uniform across 2 repos/)
    expect(run.out).not.toMatch(/across 3 repos/)
    expect(run.status).toBe(0)
  }, 120_000)
})

/**
 * `keyMustBeUniform` (#1352, #1367): the fifth list, and like `mustBeUniform`
 * the only other one that never writes. Unlike `mustBeUniform`, the unit
 * compared is not a whole file's blob SHA but the canonicalised JSON VALUE at
 * a dotted key path inside it — `apps/frontend/package.json` legitimately
 * differs per repo (`name`, `version`, `dependencies`) while its
 * `pnpm.overrides` (the estate's mechanism for pinning a transitive
 * dependency above a security advisory) must not.
 *
 * Two real occurrences drove this, and each fixture below targets the
 * specific symptom that motivated it:
 *
 *   - #1352: `nanoid` — the template held the fix while six siblings stayed
 *     vulnerable and red, because nothing distributed or even MEASURED the
 *     override.
 *   - #1367: `undici` — measured at several different upper bounds across the
 *     estate, one of which is outright ABSENCE. A plain `files`-style
 *     absence-detector reports every repo that HAS the key as "present",
 *     which is indistinguishable from correct — it cannot see two present
 *     values disagreeing. This mechanism has to catch both shapes: a key
 *     silently missing, and a key present but diverged.
 */
describe('keyMustBeUniform ratchet (#1352, #1367)', () => {
  it('reports a key path at its recorded baseline, and does not fail --check', () => {
    // Deliberately different `name`/`version`/override VALUE — the whole
    // point of a key-scoped ratchet is that the rest of the file (and even
    // this key, up to the declared baseline) is allowed to differ. If this
    // test needed identical files it would just be `mustBeUniform` again.
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 2 } },
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/alpha',
                version: '1.4.0',
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.17 <4' } },
              }),
            },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/beta',
                version: '0.9.2',
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.16 <4' } },
              }),
            },
          },
        ],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /at baseline\s+apps\/frontend\/package\.json#pnpm\.overrides\s+2 variants across 2 repos \(baseline 2\)/,
    )
    expect(run.status).toBe(0)
  }, 120_000)

  it('treats object key ORDER as immaterial -- canonicalisation, not byte equality', () => {
    // Same logical override set, written in a different field order. A blob-SHA
    // comparison (mustBeUniform's mechanism) would call this 2 variants; a
    // subtree comparison that canonicalises before comparing must not.
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 1 } },
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/alpha',
                pnpm: {
                  overrides: {
                    'nanoid@<3.3.17': '>=3.3.17 <4',
                    'undici@<7.29.0': '>=7.29.0 <8',
                  },
                },
              }),
            },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/beta',
                pnpm: {
                  // Same two entries, reverse order.
                  overrides: {
                    'undici@<7.29.0': '>=7.29.0 <8',
                    'nanoid@<3.3.17': '>=3.3.17 <4',
                  },
                },
              }),
            },
          },
        ],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /uniform\s+apps\/frontend\/package\.json#pnpm\.overrides\s+uniform across 2 repos/,
    )
    expect(run.status).toBe(0)
  }, 120_000)

  it('fails --check when a key path is one variant worse than its baseline', () => {
    // This is the test that must fail against the UNMODIFIED script, and for
    // the right reason: not a crash, but because nothing recognises
    // `keyMustBeUniform` at all, so no WORSENED verdict is ever printed and
    // `--check` exits 0. Proven by hand before implementing, the same
    // discipline the mustBeUniform regression guard above documents.
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 1 } },
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/alpha',
                pnpm: { overrides: { 'undici@<7.29.0': '>=7.29.0 <8' } },
              }),
            },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/beta',
                // A DIFFERENT bound on the same override -- exactly the
                // #1367 shape, present in both repos but disagreeing.
                pnpm: { overrides: { 'undici@<7.29.0': '>=7.29.0 <9' } },
              }),
            },
          },
        ],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /WORSENED\s+apps\/frontend\/package\.json#pnpm\.overrides\s+2 variants across 2 repos \(baseline 1\)/,
    )
    expect(run.out).toMatch(/keyMustBeUniform key exceeded its baseline/)
    expect(run.status).toBe(1)
  }, 120_000)

  it('counts a key SILENTLY MISSING as its own variant, not a non-holder (#1352)', () => {
    // The #1352 shape exactly: a sibling that holds the FILE but not the
    // override inside it. A holder test keyed to the override itself would
    // skip this repo as "does not have it", which is indistinguishable from
    // "does not need it" -- the whole reason #1352 went undetected for 38
    // minutes. It must count as holding the FILE (so it is in scope) and as a
    // DISTINCT VALUE (absence), not be silently dropped.
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 1 } },
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                name: '@tabsii/alpha',
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.17 <4' } },
              }),
            },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: {
              // Holds package.json, but the advisory pin never landed here --
              // no `pnpm` key at all, exactly like a sibling nobody patched.
              'apps/frontend/package.json': JSON.stringify({ name: '@tabsii/beta' }),
            },
          },
        ],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /WORSENED\s+apps\/frontend\/package\.json#pnpm\.overrides\s+2 variants across 2 repos \(baseline 1\)/,
    )
    expect(run.status).toBe(1)
  }, 120_000)

  it('reports FOUR divergent bounds on the same override, the exact #1367 shape', () => {
    // #1367 measured `undici`'s override at four different states across the
    // estate: unbounded, `<9`, `<8`, and absent entirely. A test that only
    // proves the two-way case leaves the actual reported defect unproven --
    // this reproduces all four in one run and asserts the report says 4.
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 1 } },
      satellites: [
        [
          'sat-unbounded',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'undici@<7.29.0': '>=7.29.0' } },
              }),
            },
          },
        ],
        [
          'sat-lt9',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'undici@<7.29.0': '>=7.29.0 <9' } },
              }),
            },
          },
        ],
        [
          'sat-lt8',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'undici@<7.29.0': '>=7.29.0 <8' } },
              }),
            },
          },
        ],
        [
          'sat-absent',
          {
            filesUpToDate: true,
            seedFiles: {
              // Holds the file and the `pnpm.overrides` object, just not this
              // particular entry -- tabsii-intake's actual shape in #1367.
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'postcss@<8.5.18': '>=8.5.18' } },
              }),
            },
          },
        ],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /WORSENED\s+apps\/frontend\/package\.json#pnpm\.overrides\s+4 variants across 4 repos \(baseline 1\)/,
    )
    expect(run.status).toBe(1)
  }, 120_000)

  it('reports a key path that converged, and says the baseline can be lowered', () => {
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 3 } },
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.17 <4' } },
              }),
            },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.17 <4' } },
              }),
            },
          },
        ],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /uniform\s+apps\/frontend\/package\.json#pnpm\.overrides\s+uniform across 2 repos \(baseline 3 -- lower it to 1\)/,
    )
    // Converging is not a failure — only EXCEEDING the baseline is.
    expect(run.status).toBe(0)
  }, 120_000)

  it('does not count a repo missing the whole FILE as a holder or a variant', () => {
    const { run } = runSync(['--check'], {
      keyMustBeUniform: { 'apps/frontend/package.json': { 'pnpm.overrides': 1 } },
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.17 <4' } },
              }),
            },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify({
                pnpm: { overrides: { 'nanoid@<3.3.17': '>=3.3.17 <4' } },
              }),
            },
          },
        ],
        // A plugin repo with no frontend at all -- never seeds
        // apps/frontend/package.json. Must not inflate the holder count.
        ['sat-gamma', { filesUpToDate: true }],
      ],
    })

    expect(stripAnsi(run.out)).toMatch(
      /uniform\s+apps\/frontend\/package\.json#pnpm\.overrides\s+uniform across 2 repos/,
    )
    expect(run.out).not.toMatch(/across 3 repos/)
    expect(run.status).toBe(0)
  }, 120_000)
})

/**
 * `--candidates` (#1108): advisory discovery, never the guard. It walks every
 * applicable repo's full tree — not just paths already in shared-files.json —
 * and reports unlisted paths held in >=5 repos, bucketed by variant count.
 * Unlike `--check`, it exits 0 unconditionally: it is a question for a human
 * to triage, not a build failure.
 */
describe('--candidates (#1108)', () => {
  it('reports an unlisted path present in >=5 repos, and exits 0 regardless', () => {
    const satellites: Array<[string, SatelliteOpts]> = Array.from({ length: 5 }, (_, i) => [
      `sat-${i}`,
      {
        filesUpToDate: true,
        seedFiles: { 'apps/frontend/src/lib/mystery.ts': 'export const mystery = 1\n' },
      },
    ])
    const { run } = runSync(['--candidates'], { satellites })

    expect(run.out).toMatch(/shared-set candidates/)
    expect(run.out).toMatch(/uniform but unlisted/)
    expect(run.out).toMatch(/apps\/frontend\/src\/lib\/mystery\.ts\s+1 variant\(s\) across 5 repos/)
    expect(run.out).toMatch(/advisory only/)
    // The mode's entire point: a candidate list outstanding must not fail
    // the build, or every estate would redden on the first run.
    expect(run.status).toBe(0)
  }, 120_000)

  it('does not report a path held in fewer than 5 repos', () => {
    const { run } = runSync(['--candidates'], {
      satellites: [
        [
          'sat-alpha',
          {
            filesUpToDate: true,
            seedFiles: { 'apps/frontend/src/lib/too-rare.ts': 'export const x = 1\n' },
          },
        ],
        [
          'sat-beta',
          {
            filesUpToDate: true,
            seedFiles: { 'apps/frontend/src/lib/too-rare.ts': 'export const x = 1\n' },
          },
        ],
      ],
    })

    expect(run.out).not.toMatch(/too-rare\.ts/)
    expect(run.status).toBe(0)
  }, 120_000)
})

/**
 * `overridesFloor` delivery, wired into the ordinary ship path (#1352's
 * remaining scope).
 *
 * `shared-sync-deliver-overrides.test.ts` and
 * `shared-sync-overrides-delivery.test.ts` already prove `--deliver-overrides`
 * and `apply_overrides_floor()` in isolation. What neither can prove is the
 * thing #1352 was actually left open for: that a MISSING override key rides
 * the SAME commit, push and PR as any other drifted shared file, through the
 * real `stage_repo`/`ship_repo` path this file already drives for `files` and
 * `filesFromSkeleton` -- rather than needing a second, racing round.
 */
describe('overridesFloor delivery, wired into the ship path (#1352)', () => {
  // `apply_overrides_floor` anchors its splice on a LINE matching
  // `"overrides": {`, so the fixture content -- like every real
  // `package.json` -- must be pretty-printed, not `JSON.stringify`'s default
  // single line. A minified fixture put the "line after the anchor" past the
  // end of the whole object, corrupting the JSON; caught by this suite before
  // being written down as a limitation here.
  const CANONICAL = JSON.stringify(
    {
      name: 'sibling-template-frontend',
      pnpm: {
        overrides: {
          'postcss@<8.5.18': '>=8.5.18',
          'nanoid@<3.3.17': '>=3.3.17 <4',
        },
      },
    },
    null,
    2,
  )

  it('delivers a missing override key in the SAME PR as an unrelated drifted file', () => {
    const { run, satellites } = runSync([], {
      overridesCanonical: CANONICAL,
      satellites: [
        [
          // Stale scripts/verify.sh (the default) makes this repo drifted on
          // `files` regardless of overridesFloor -- the case where a second,
          // unrelated change is already shipping and the override should ride
          // along rather than opening its own PR.
          'sat-alpha',
          {
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify(
                {
                  name: 'sat-alpha',
                  pnpm: { overrides: { 'postcss@<8.5.18': '>=8.5.18' } },
                },
                null,
                2,
              ),
            },
          },
        ],
      ],
    })

    expect(run.status).toBe(0)
    // ONE PR for this repo, not two -- the assertion #1352 was left open for.
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)

    const written = JSON.parse(pushedFile(satellites[0], 'apps/frontend/package.json') ?? '{}')
    expect(written.pnpm.overrides['nanoid@<3.3.17']).toBe('>=3.3.17 <4')
    // The other drifted file rode the same branch/commit.
    expect(pushedFile(satellites[0], 'scripts/verify.sh')).toContain('verify passed')
  }, 120_000)

  it('ships a repo whose ONLY drift is a missing overridesFloor key', () => {
    // filesUpToDate: true means `files` reports this repo current -- the only
    // reason `diff_files` calls it drifted at all is the missing override key.
    // Without that counting as drift, this repo would never reach stage_repo
    // in the first place, and the splice would never run.
    const { run, satellites } = runSync([], {
      overridesCanonical: CANONICAL,
      satellites: [
        [
          'sat-only-overrides',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify(
                {
                  name: 'sat-only-overrides',
                  pnpm: { overrides: { 'postcss@<8.5.18': '>=8.5.18' } },
                },
                null,
                2,
              ),
            },
          },
        ],
      ],
    })

    expect(run.out).toMatch(/sat-only-overrides.*drifted/)
    expect(run.status).toBe(0)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)
    const written = JSON.parse(pushedFile(satellites[0], 'apps/frontend/package.json') ?? '{}')
    expect(written.pnpm.overrides['nanoid@<3.3.17']).toBe('>=3.3.17 <4')
  }, 120_000)

  it('ships a repo whose ONLY drift is a strictly wider value, with its lockfile', () => {
    const manifest = (vite: string) =>
      JSON.stringify({ name: 'sat-wider', pnpm: { overrides: { 'vite@<6.4.4': vite } } }, null, 2)
    const { run, satellites } = runSync([], {
      overridesCanonical: manifest('>=6.4.4 <7'),
      // Stands in for `pnpm install --lockfile-only`: the lockfile records the override.
      pnpmStub:
        'case "$*" in *--lockfile-only*) grep -o \'"vite@<6.4.4": "[^"]*"\' package.json > pnpm-lock.yaml ;; esac',
      satellites: [
        [
          'sat-wider',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': manifest('>=6.4.4'),
              'apps/frontend/pnpm-lock.yaml': '"vite@<6.4.4": ">=6.4.4"\n',
            },
          },
        ],
      ],
    })

    expect(run.out).toMatch(/sat-wider.*drifted/)
    expect(run.status).toBe(0)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)
    expect(pushedFile(satellites[0], 'apps/frontend/package.json')).toContain('">=6.4.4 <7"')
    expect(pushedFile(satellites[0], 'apps/frontend/pnpm-lock.yaml')).toContain('">=6.4.4 <7"')
    expect(run.ghCalls.join('\n')).toContain('strictly wider than canonical')
  }, 120_000)

  it('never rewrites a key the repo already has, even if the value disagrees', () => {
    // Deliberately NOT `filesUpToDate` -- this repo already holds BOTH
    // canonical override keys (one disputed), so overridesFloor alone gives
    // it nothing to stage. Leaving the stale scripts/verify.sh in place means
    // it is still staged and shipped for an UNRELATED reason, which is the
    // real risk: does going through the real stage/ship path for something
    // else ever touch a present, disputed override key along the way?
    const { run, satellites } = runSync([], {
      overridesCanonical: CANONICAL,
      satellites: [
        [
          'sat-diverged',
          {
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify(
                {
                  name: 'sat-diverged',
                  pnpm: {
                    overrides: {
                      'postcss@<8.5.18': '>=8.5.18',
                      // Present, disputed value (a higher floor, not wider). Must
                      // survive untouched; only a truly ABSENT key may be
                      // added, and this repo has none (both canonical keys
                      // are present already).
                      'nanoid@<3.3.17': '>=3.3.18',
                    },
                  },
                },
                null,
                2,
              ),
            },
          },
        ],
      ],
    })

    expect(run.status).toBe(0)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)
    const written = JSON.parse(pushedFile(satellites[0], 'apps/frontend/package.json') ?? '{}')
    expect(written.pnpm.overrides['nanoid@<3.3.17']).toBe('>=3.3.18')
    // And the PR body must not falsely claim an overrides delivery that
    // never happened -- `ship_repo` only lists a path it actually diffed.
    expect(run.ghCalls.join('\n')).not.toContain('pnpm.overrides floor')
  }, 120_000)

  it('does not fail a repo with no apps/frontend/package.json to splice into', () => {
    // A plugin repo has no frontend at all. overridesFloor must be a no-op
    // for it, not a crash that takes down an otherwise-clean round.
    const { run, satellites } = runSync([], {
      overridesCanonical: CANONICAL,
      satellites: [['sat-no-frontend', { marker: 'biffo.plugin.json' }]],
    })

    expect(run.status).toBe(0)
    expect(run.ghCalls.filter((c) => c.startsWith('pr create'))).toHaveLength(1)
    expect(originHasSyncBranch(satellites[0])).toBe(true)
    expect(pushedFile(satellites[0], 'apps/frontend/package.json')).toBeNull()
  }, 120_000)

  it('reports the delivered key in the PR body', () => {
    const { run } = runSync([], {
      overridesCanonical: CANONICAL,
      satellites: [
        [
          'sat-alpha',
          {
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify(
                {
                  name: 'sat-alpha',
                  pnpm: { overrides: { 'postcss@<8.5.18': '>=8.5.18' } },
                },
                null,
                2,
              ),
            },
          },
        ],
      ],
    })

    // `ghCalls` is the gh-invocation log split on EVERY newline, and the real
    // `--body` argument is itself multi-line -- so the PR body's file list
    // lands in later array entries, not on the `pr create ...` line itself.
    // Search the whole log rather than one entry.
    const log = run.ghCalls.join('\n')
    expect(log).toContain('apps/frontend/package.json')
    expect(log).toContain('pnpm.overrides floor')
  }, 120_000)

  it('leaves the floor untouched, and reports no PR, when every holder already meets it', () => {
    const { run } = runSync(['--check'], {
      overridesCanonical: CANONICAL,
      satellites: [
        [
          'sat-current',
          {
            filesUpToDate: true,
            seedFiles: {
              'apps/frontend/package.json': JSON.stringify(
                {
                  name: 'sat-current',
                  pnpm: {
                    overrides: {
                      'postcss@<8.5.18': '>=8.5.18',
                      'nanoid@<3.3.17': '>=3.3.17 <4',
                    },
                  },
                },
                null,
                2,
              ),
            },
          },
        ],
      ],
    })

    expect(run.out).toMatch(/floor met|ok\s+sat-current/)
    expect(run.status).toBe(0)
  }, 120_000)
})
