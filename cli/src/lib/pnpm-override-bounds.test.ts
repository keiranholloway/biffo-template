import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'

/**
 * Every `pnpm.overrides` value must have an upper bound.
 *
 * An override *replaces* the range a dependent declared, so a bare `>=X` lets
 * pnpm pick any later major. `vite@<6.4.4 -> >=6.4.4` put apps declaring
 * `^6.0.7` on Vite 8, and because overrides also rewrite peer ranges, the
 * lockfile hid that `@vitejs/plugin-react` did not support it
 * (tabsii-com/tabsii-platform#1904).
 *
 * Covers this repo's root and every `package.json` under `_skeletons/`,
 * discovered rather than listed.
 */

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..')

const SKIPPED_DIRS = new Set(['node_modules', '.next', 'dist'])

function manifestsUnder(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name)
    if (entry.isDirectory()) return SKIPPED_DIRS.has(entry.name) ? [] : manifestsUnder(path)
    return entry.name === 'package.json' ? [path] : []
  })
}

/** Each `||` alternative needs a `<` bound, or to be a `^`, `~` or exact version. */
function isBounded(range: string): boolean {
  return range.split('||').every((part) => /<|^\s*[\^~=]?\d/.test(part))
}

function overridesOf(path: string): [string, string][] {
  const manifest = JSON.parse(readFileSync(path, 'utf8')) as {
    pnpm?: { overrides?: Record<string, string> }
  }
  return Object.entries(manifest.pnpm?.overrides ?? {})
}

const skeletons = join(REPO_ROOT, '_skeletons')
const manifests = [
  join(REPO_ROOT, 'package.json'),
  ...(existsSync(skeletons) ? manifestsUnder(skeletons) : []),
].filter((path) => overridesOf(path).length > 0)

describe('pnpm.overrides upper bounds', () => {
  it('tells a bounded range from an unbounded one', () => {
    expect(['>=6.4.4 <7', '^6.4.4', '~6.4.4', '6.4.6'].filter(isBounded)).toHaveLength(4)
    expect(['>=6.4.4', '>6', '*', 'latest', '^6.4.4 || >=8'].filter(isBounded)).toEqual([])
  })

  it('finds the manifests that declare overrides', () => {
    expect(manifests.map((path) => relative(REPO_ROOT, path))).toContain('package.json')
  })

  it.each(manifests.map((path) => [relative(REPO_ROOT, path), path]))(
    '%s bounds every override',
    (_name, path) => {
      expect(overridesOf(path).filter(([, range]) => !isBounded(range))).toEqual([])
    },
  )
})
