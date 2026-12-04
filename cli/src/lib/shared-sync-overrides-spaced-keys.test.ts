import { execFileSync, spawnSync } from 'node:child_process'
import { chmodSync, existsSync, mkdirSync, writeFileSync } from 'node:fs'
import { delimiter, join } from 'node:path'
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
 * A `pnpm.overrides` key may contain a space (`cross-spawn@>=7.0.0 <7.1.0`).
 * `overridesFloor` used to space-join the key lists, so such a key was counted
 * twice and its two halves were matched separately -- a repo holding only the
 * fragments inside OTHER keys passed without holding the required one.
 */

const CANONICAL_PATH = '_skeletons/sibling-template/apps/frontend/package.json'
const TARGET = 'apps/frontend/package.json'
const SPACED = 'cross-spawn@>=7.0.0 <7.1.0'
const RAISED = 'parent > child@<2.0.0'
const OLD = 'parent > child@<1.0.0'

function packageJson(keys: string[]): string {
  const overrides = Object.fromEntries(keys.map((k) => [k, '>=1']))
  return `${JSON.stringify({ name: 'fixture', pnpm: { overrides } }, null, 2)}\n`
}

function makeSatellite(estate: string, name: string, keys: string[]): void {
  const dir = join(estate, name)
  mkdirSync(join(dir, 'apps', 'frontend'), { recursive: true })
  writeFileSync(join(dir, 'biffo.sibling.json'), '{}\n')
  writeFileSync(join(dir, '.gitignore'), '.worktrees/\n')
  writeFileSync(join(dir, TARGET), packageJson(keys))
  writeSatelliteBridge(dir)
  writeFileSync(join(dir, 'scripts', 'verify.sh'), '#!/bin/sh\nexit 0\n')
  const git = (...args: string[]) => execFileSync('git', ['-C', dir, ...args], { stdio: 'pipe' })
  execFileSync('git', ['init', '-q', '-b', 'dev', dir], { stdio: 'pipe' })
  git('config', 'user.email', 'fixture@example.invalid')
  git('config', 'user.name', 'Fixture')
  git('config', 'commit.gpgsign', 'false')
  git('add', '-A')
  git('commit', '-qm', 'chore: fixture satellite')
  // Outside the estate walk's `.git` test, so it is not mistaken for a satellite.
  anchorToOrigin(dir)
}

function run(mode: string, canonical: string[], satellites: Record<string, string[]>) {
  const root = makeTmpDir('overrides-spaced')
  const estate = join(root, 'estate')
  mkdirSync(estate, { recursive: true })
  const template = makeTemplateCheckout(root, {
    manifest: { overridesFloor: { [TARGET]: CANONICAL_PATH } },
    files: { [CANONICAL_PATH]: packageJson(canonical) },
  })
  for (const [name, keys] of Object.entries(satellites)) makeSatellite(estate, name, keys)

  // No GitHub from this test: any `gh` call is refused and recorded.
  const bin = join(root, 'bin')
  const ghLog = join(root, 'gh.log')
  mkdirSync(bin)
  writeFileSync(join(bin, 'gh'), `#!/bin/sh\necho "$*" >> '${ghLog}'\nexit 97\n`)
  chmodSync(join(bin, 'gh'), 0o755)

  const res = spawnSync('sh', [sharedSyncIn(template), mode, '--estate', estate], {
    encoding: 'utf8',
    cwd: template,
    env: { ...process.env, PATH: `${bin}${delimiter}${process.env.PATH ?? ''}` },
  })
  expect(existsSync(ghLog), 'gh was called').toBe(false)
  return stripVTControlCharacters(`${res.stdout ?? ''}${res.stderr ?? ''}`)
}

describe('shared-sync.sh overridesFloor with keys containing spaces', () => {
  it('passes a repo holding the key, counting keys rather than words', () => {
    const out = run('--check', [SPACED, 'nanoid@<3.3.17'], {
      'sat-holds': [SPACED, 'nanoid@<3.3.17', 'extra@>=1 <2'],
    })

    expect(out).toMatch(/ok\s+sat-holds\s+3 override\(s\), floor met/)
    expect(out).not.toContain('MISSING')
  })

  it('reports MISSING for a repo holding only the fragments inside other keys', () => {
    const out = run('--check', [SPACED, 'nanoid@<3.3.17'], {
      'sat-fragments': ['cross-spawn@>=7.0.0 <8', 'other@>=1 <7.1.0', 'nanoid@<3.3.17'],
    })

    expect(out).toMatch(/MISSING\s+sat-fragments\s+missing: cross-spawn@>=7\.0\.0 <7\.1\.0\n/)
    expect(out).not.toContain('floor met')
    expect(out).toContain(`${TARGET}(overrides:${SPACED})`)
  })

  it('keeps spaced keys intact in missing and superseded output and drift labels', () => {
    const out = run('--check', [SPACED, RAISED, 'tmp@>=1 <2'], { 'sat-old': [OLD] })

    expect(out).toContain(`missing: ${SPACED}, ${RAISED}, tmp@>=1 <2\n`)
    expect(out).toContain(`superseded (canonical key wins): ${OLD}\n`)
    expect(out).toContain(`${TARGET}(overrides-superseded:${OLD})`)
    expect(out).toContain(`${TARGET}(overrides:${SPACED},${RAISED},tmp@>=1 <2)`)
  })

  it('keeps spaced keys intact in the --deliver-overrides preview', () => {
    const out = run('--deliver-overrides', [SPACED, RAISED], { 'sat-old': [OLD] })

    expect(out).toMatch(/WOULD DELIVER\s+sat-old\s+/)
    expect(out).toContain(`${SPACED}, ${RAISED}, -${OLD}\n`)
  })
})
