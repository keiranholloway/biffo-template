import { execFileSync, spawnSync } from 'node:child_process'
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { delimiter, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { stripVTControlCharacters } from 'node:util'
import { describe, expect, it } from 'vitest'
import {
  anchorToOrigin,
  makeTemplateCheckout,
  sharedSyncIn,
  writeSatelliteBridge,
} from '../test-utils/shared-sync-template.js'
import { makeTmpDir } from '../test-utils/tmp.js'

/**
 * `overridesFloor` compares values as well as keys (#2640): a satellite whose
 * plain `>=A` / `>=A <B` override admits a version the canonical range excludes
 * is reported `LOOSER`. A strictly wider one is also drift, because a round
 * rewrites it (#2642); a higher floor or lower ceiling is only reported.
 */

const CANONICAL_PATH = '_skeletons/plugin-template/web-admin/package.json'
const TARGET = 'web-admin/package.json'
const VITE = 'vite@<6.4.4'
const SPACED = 'cross-spawn@>=7.0.0 <7.1.0'

const canonicalText = readFileSync(
  fileURLToPath(new URL(`../../../${CANONICAL_PATH}`, import.meta.url)),
  'utf8',
)

/** A copy of the real skeleton manifest with some override values replaced. */
function copyWith(base: string, values: Record<string, string>): string {
  const manifest = JSON.parse(base) as { pnpm: { overrides: Record<string, string> } }
  Object.assign(manifest.pnpm.overrides, values)
  return `${JSON.stringify(manifest, null, 2)}\n`
}

function check(canonical: string, satellite: string): { code: number | null; out: string } {
  const root = makeTmpDir('overrides-looser')
  const estate = join(root, 'estate')
  const template = makeTemplateCheckout(root, {
    manifest: { overridesFloor: { [TARGET]: CANONICAL_PATH } },
    files: { [CANONICAL_PATH]: canonical },
  })

  const dir = join(estate, 'sat-vite')
  mkdirSync(join(dir, 'web-admin'), { recursive: true })
  writeFileSync(join(dir, 'biffo.plugin.json'), '{}\n')
  writeFileSync(join(dir, 'biffo.sibling.json'), '{}\n')
  writeFileSync(join(dir, '.gitignore'), '.worktrees/\n')
  writeFileSync(join(dir, TARGET), satellite)
  writeSatelliteBridge(dir)
  writeFileSync(join(dir, 'scripts', 'verify.sh'), '#!/bin/sh\nexit 0\n')
  const git = (...args: string[]) => execFileSync('git', ['-C', dir, ...args], { stdio: 'pipe' })
  execFileSync('git', ['init', '-q', '-b', 'dev', dir], { stdio: 'pipe' })
  git('config', 'user.email', 'fixture@example.invalid')
  git('config', 'user.name', 'Fixture')
  git('config', 'commit.gpgsign', 'false')
  git('add', '-A')
  git('commit', '-qm', 'chore: fixture satellite')
  anchorToOrigin(dir)

  // No GitHub from this test: any `gh` call is refused and recorded.
  const bin = join(root, 'bin')
  const ghLog = join(root, 'gh.log')
  mkdirSync(bin)
  writeFileSync(join(bin, 'gh'), `#!/bin/sh\necho "$*" >> '${ghLog}'\nexit 97\n`)
  chmodSync(join(bin, 'gh'), 0o755)

  const res = spawnSync('sh', [sharedSyncIn(template), '--check', '--estate', estate], {
    encoding: 'utf8',
    cwd: template,
    env: { ...process.env, PATH: `${bin}${delimiter}${process.env.PATH ?? ''}` },
  })
  expect(existsSync(ghLog), 'gh was called').toBe(false)
  return { code: res.status, out: stripVTControlCharacters(`${res.stdout}${res.stderr}`) }
}

describe('shared-sync.sh --check reports override values looser than canonical', () => {
  it('prints LOOSER with the key and both values, and exits 1', () => {
    const { code, out } = check(canonicalText, copyWith(canonicalText, { [VITE]: '>=6.4.4' }))

    expect(out).toMatch(
      /LOOSER\s+sat-vite\s+vite@<6\.4\.4: ">=6\.4\.4" is looser than canonical ">=6\.4\.4 <7" \(replaceable: a round rewrites it\)\n/,
    )
    expect(out).not.toContain('floor met')
    // Strictly wider, so a round ships it: the repo is drifted.
    expect(out).toContain(`${TARGET}(overrides-wider:${VITE})`)
    expect(out).toContain('0 current, 1 drifted')
    expect(code).toBe(1)
  })

  it.each([
    ['a higher upper bound', '>=6.4.4 <8'],
    ['a lower floor', '>=6.0.0 <7'],
  ])('reports %s', (_name, value) => {
    const { code, out } = check(canonicalText, copyWith(canonicalText, { [VITE]: value }))

    expect(out).toContain(`${VITE}: "${value}" is looser than canonical ">=6.4.4 <7"`)
    expect(code).toBe(1)
  })

  it('only reports a looser value with a higher floor: not replaceable, not drift', () => {
    const { code, out } = check(canonicalText, copyWith(canonicalText, { [VITE]: '>=6.5.0' }))

    expect(out).toContain(
      'is looser than canonical ">=6.4.4 <7" (not rewritten: needs a manual edit)',
    )
    expect(out).toContain('1 current, 0 drifted')
    expect(out).not.toContain('replaceable')
    expect(code).toBe(1)
  })

  it.each([
    ['an identical value', '>=6.4.4 <7'],
    ['the same bound spelled in full', '>=6.4.4 <7.0.0'],
    ['a narrower range', '>=6.5.0 <6.6.0'],
    ['a caret value', '^0.35.0'],
  ])('does not report %s', (_name, value) => {
    const { code, out } = check(canonicalText, copyWith(canonicalText, { [VITE]: value }))

    expect(out).not.toContain('LOOSER')
    expect(out).toContain('floor met')
    expect(code).toBe(0)
  })

  it('reports keys containing spaces whole, one line per key', () => {
    const canonical = copyWith(canonicalText, { [SPACED]: '>=7.0.5 <8' })
    const { out } = check(canonical, copyWith(canonical, { [SPACED]: '>=7.0.5', [VITE]: '>=6' }))

    expect(out).toContain(`sat-vite                 ${SPACED}: ">=7.0.5" is looser than`)
    expect(out).toContain(`sat-vite                 ${VITE}: ">=6" is looser than`)
    expect(out.match(/LOOSER /g)).toHaveLength(2)
  })
})
