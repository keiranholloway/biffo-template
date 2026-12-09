import { execFileSync } from 'node:child_process'
import { mkdirSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { type CoreManifest, readCoreManifest } from './core-manifest.js'
import { isInstanceRepo } from './core-version.js'
import {
  type MergeFileFn,
  type OrphanBaseline,
  type UpgradePlan,
  ORPHAN_BASELINE_FILE,
  applyUpgradePlan,
  checkOrphanRatchet,
  gitMergeFile,
  planCoreUpgrade,
  readOrphanBaseline,
  writeOrphanBaseline,
} from './core-upgrade.js'
import { makeTmpDir } from '../test-utils/tmp.js'

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..')

const MANIFEST: CoreManifest = {
  version: 1,
  templateOwned: ['services/api/'],
  userOwned: ['services/'],
}

// A deterministic fake merge: clean unless both non-base contents contain a
// line 'CONFLICT'. Lets the classifier be tested without invoking git.
const fakeMerge: MergeFileFn = async (_base, ours, theirs) => {
  const conflicted = ours.includes('CONFLICT') && theirs.includes('CONFLICT')
  return {
    conflicted,
    content: conflicted ? `<<<<<<<\n${ours}\n=======\n${theirs}\n>>>>>>>` : theirs,
  }
}

describe('planCoreUpgrade (classification)', () => {
  let base: string
  let ours: string
  let theirs: string

  beforeEach(() => {
    base = makeTmpDir('base')
    ours = makeTmpDir('ours')
    theirs = makeTmpDir('theirs')
  })
  afterEach(() => {
    for (const d of [base, ours, theirs]) rmSync(d, { recursive: true, force: true })
  })

  function w(root: string, rel: string, content: string): void {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }
  function plan() {
    return planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: MANIFEST,
      mergeFile: fakeMerge,
    })
  }
  function statusOf(entries: { path: string; status: string }[], path: string): string | undefined {
    return entries.find((e) => e.path === path)?.status
  }

  it('take-theirs when the instance never diverged from base', async () => {
    w(base, 'services/api/a.py', 'v1')
    w(ours, 'services/api/a.py', 'v1')
    w(theirs, 'services/api/a.py', 'v2')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/a.py')).toBe('take-theirs')
    expect(p.conflicts).toHaveLength(0)
  })

  it('keep-ours when upstream did not change the file', async () => {
    w(base, 'services/api/a.py', 'v1')
    w(ours, 'services/api/a.py', 'local edit')
    w(theirs, 'services/api/a.py', 'v1')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/a.py')).toBe('keep-ours')
    // keep-ours is not a "change"
    expect(p.changes).toHaveLength(0)
    // This keep-ours has a template counterpart (both base and theirs ship the
    // file) — it is ordinary drift, not the #1026 orphan case below.
    expect(p.orphaned).toHaveLength(0)
  })

  it('keep-ours (no crash) when a template-owned path exists only in the instance', async () => {
    // Instance added its own file under a template-owned subtree — the template
    // never shipped it, so there is no base or upstream copy to merge against.
    w(ours, 'services/api/instance_only.py', 'local')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/instance_only.py')).toBe('keep-ours')
    expect(p.changes).toHaveLength(0)
    expect(p.conflicts).toHaveLength(0)
    // #1026: no base, no theirs — this IS the unsanctioned-orphan case the
    // upgrade report exists to surface.
    expect(p.orphaned.map((e) => e.path)).toEqual(['services/api/instance_only.py'])
  })

  it('unchanged when ours and theirs made the identical change', async () => {
    w(base, 'services/api/a.py', 'v1')
    w(ours, 'services/api/a.py', 'v2')
    w(theirs, 'services/api/a.py', 'v2')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/a.py')).toBe('unchanged')
  })

  it('merged when both changed without overlap', async () => {
    w(base, 'services/api/a.py', 'base')
    w(ours, 'services/api/a.py', 'ours-change')
    w(theirs, 'services/api/a.py', 'theirs-change')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/a.py')).toBe('merged')
    expect(p.conflicts).toHaveLength(0)
  })

  it('conflict when both changed and the merge collides', async () => {
    w(base, 'services/api/a.py', 'base')
    w(ours, 'services/api/a.py', 'CONFLICT ours')
    w(theirs, 'services/api/a.py', 'CONFLICT theirs')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/a.py')).toBe('conflict')
    expect(p.conflicts).toHaveLength(1)
  })

  it('added when upstream introduced a new file', async () => {
    w(theirs, 'services/api/new.py', 'new')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/new.py')).toBe('added')
  })

  it('removed when upstream deleted a file the instance had not modified', async () => {
    w(base, 'services/api/gone.py', 'x')
    w(ours, 'services/api/gone.py', 'x')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/gone.py')).toBe('removed')
  })

  it('remove-conflict when upstream deleted a file the instance had modified', async () => {
    w(base, 'services/api/gone.py', 'x')
    w(ours, 'services/api/gone.py', 'x-modified')
    const p = await plan()
    expect(statusOf(p.entries, 'services/api/gone.py')).toBe('remove-conflict')
    expect(p.conflicts).toHaveLength(1)
  })

  it('restored when the instance deleted a template-owned file the template still ships (#395)', async () => {
    w(base, 'services/api/guard.py', 'v1')
    w(theirs, 'services/api/guard.py', 'v1')
    // absent from ours — the instance deleted a template-owned file.
    const p = await plan()
    const e = p.entries.find((x) => x.path === 'services/api/guard.py')
    expect(e?.status).toBe('restored')
    expect(e?.content).toBe('v1')
    expect(p.summary.restored).toBe(1)
    expect(p.divergenceSkips).toEqual([])
  })

  it('restores the TARGET content even when upstream also changed the deleted file (#395)', async () => {
    w(base, 'services/api/guard.py', 'v1')
    w(theirs, 'services/api/guard.py', 'v2')
    const p = await plan()
    const e = p.entries.find((x) => x.path === 'services/api/guard.py')
    expect(e?.status).toBe('restored')
    expect(e?.content).toBe('v2')
  })

  it('does NOT restore a deleted file the instance declared divergent, and reports the skip (#395)', async () => {
    w(base, 'services/api/guard.py', 'v1')
    w(theirs, 'services/api/guard.py', 'v1')
    // absent from ours, but the instance declares the prefix an intentional
    // divergence — the governed way to keep a template-owned path deleted.
    w(
      ours,
      'biffo.divergence.json',
      JSON.stringify({
        warnOnly: [
          { prefix: 'services/api/guard.py', reason: 'deliberately dropped', upstream: '#395' },
        ],
      }),
    )
    const p = await plan()
    const e = p.entries.find((x) => x.path === 'services/api/guard.py')
    expect(e?.status).toBe('removed')
    expect(p.summary.restored).toBe(0)
    expect(p.divergenceSkips).toEqual(['services/api/guard.py'])
  })

  it('ignores user-owned files entirely', async () => {
    w(base, 'services/acme-crm/p.json', '1')
    w(ours, 'services/acme-crm/p.json', '2')
    w(theirs, 'services/acme-crm/p.json', '3')
    const p = await plan()
    expect(p.entries).toHaveLength(0)
  })

  it('never carries core.version, so an upgrade cannot regress an instance lineage', async () => {
    // Uses the *real* manifest: core.version is not template-owned, so even
    // though all three trees differ on it, the plan must not mention it. An
    // instance may keep its own release lineage in that file; the version it
    // received is recorded in biffo.core.json instead.
    w(base, 'core.version', '0.4.2\n')
    w(ours, 'core.version', '0.29.1\n')
    w(theirs, 'core.version', '0.7.0\n')
    w(base, 'services/api/a.py', 'v1')
    w(theirs, 'services/api/a.py', 'v2')
    w(ours, 'services/api/a.py', 'v1')
    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: readCoreManifest(repoRoot),
      mergeFile: fakeMerge,
    })
    expect(p.entries.map((e) => e.path)).not.toContain('core.version')
    expect(p.changes.map((e) => e.path)).toEqual(['services/api/a.py'])
  })

  it('leaves an instance-authored *.instance.yml workflow alone, and still carries ci.yml (#755)', async () => {
    // The real manifest: `.github/` is template-owned except the
    // `*.instance.yml` carve-out, so an instance's own CI lane is not even
    // enumerated, while a template-shipped workflow upgrades normally.
    w(ours, '.github/workflows/db-tests.instance.yml', 'name: db tests')
    w(base, '.github/workflows/ci.yml', 'v1')
    w(ours, '.github/workflows/ci.yml', 'v1')
    w(theirs, '.github/workflows/ci.yml', 'v2')
    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: readCoreManifest(repoRoot),
      mergeFile: fakeMerge,
    })
    expect(p.entries.map((e) => e.path)).not.toContain('.github/workflows/db-tests.instance.yml')
    expect(statusOf(p.entries, '.github/workflows/ci.yml')).toBe('take-theirs')
  })

  it('would keep-ours an instance workflow even without the carve-out (#755)', async () => {
    // The issue's own claim, verified: `classify()` returns keep-ours for a path
    // absent from both base and theirs, so an upgrade never touched an
    // instance-authored workflow in the first place. The carve-out is about the
    // ownership *guard* refusing the commit, not about upgrade safety — which is
    // why widening `.github/` here costs nothing at merge time.
    w(ours, '.github/workflows/db-tests.instance.yml', 'name: db tests')
    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      // Pre-#755 ownership: `.github/` template-owned, no carve-out.
      manifest: { version: 1, templateOwned: ['.github/'], userOwned: [], released: [] },
      mergeFile: fakeMerge,
    })
    expect(statusOf(p.entries, '.github/workflows/db-tests.instance.yml')).toBe('keep-ours')
    expect(p.changes).toHaveLength(0)
  })
})

describe('newly templateOwned path — never synced via the upgrade mechanism (#1715)', () => {
  let base: string
  let ours: string
  let theirs: string

  beforeEach(() => {
    base = makeTmpDir('base')
    ours = makeTmpDir('ours')
    theirs = makeTmpDir('theirs')
  })
  afterEach(() => {
    for (const d of [base, ours, theirs]) rmSync(d, { recursive: true, force: true })
  })

  function w(root: string, rel: string, content: string): void {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }
  function statusOf(entries: { path: string; status: string }[], path: string): string | undefined {
    return entries.find((e) => e.path === path)?.status
  }

  // The instance's base version: the path (infra/global/main.tf in the real
  // #1584 case) already existed as a file, but the template's OWN manifest at
  // that version did not declare it templateOwned yet — the instance edited it
  // freely, outside the upgrade mechanism entirely.
  function writeBaseManifest(templateOwned: string[]): void {
    w(
      base,
      'core-manifest.json',
      JSON.stringify({ version: 1, templateOwned, userOwned: ['infra/'] }),
    )
  }

  // The CURRENT manifest passed to planCoreUpgrade: the path has since been
  // added to templateOwned (the #1584 shape).
  const CURRENT_MANIFEST: CoreManifest = {
    version: 1,
    templateOwned: ['infra/global/main.tf'],
    userOwned: ['infra/'],
  }

  it('does NOT silently resolve to keep-ours when the instance copy diverged and template content is unchanged', async () => {
    // The exact reported scenario: template-side content is IDENTICAL between
    // base and theirs (theirsChanged === false), so old classify() short-circuited
    // straight to keep-ours on oursChanged alone — without ever checking whether
    // this path was governed at base at all.
    writeBaseManifest(['services/api/']) // not templateOwned yet at the instance's base version
    w(base, 'infra/global/main.tf', 'upstream v1')
    w(theirs, 'infra/global/main.tf', 'upstream v1') // template content unchanged
    w(ours, 'infra/global/main.tf', 'instance diverged independently')

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: CURRENT_MANIFEST,
      mergeFile: fakeMerge,
    })

    const e = p.entries.find((x) => x.path === 'infra/global/main.tf')
    // Must not be the silent no-op: keep-ours entries are excluded from
    // plan.changes, so a `keep-ours` here IS the bug — nothing would appear in
    // the upgrade PR for a human to resolve.
    expect(e?.status).not.toBe('keep-ours')
    expect(e?.conflicted).toBe(true)
    expect(p.changes.map((x) => x.path)).toContain('infra/global/main.tf')
    expect(p.conflicts.map((x) => x.path)).toContain('infra/global/main.tf')
  })

  it('take-theirs for an unedited file already behind when its folder became templateOwned', async () => {
    writeBaseManifest(['services/api/'])
    w(base, 'docs/guides/plugins.md', 'guide v1')
    w(ours, 'docs/guides/plugins.md', 'guide v1') // never edited, just never synced
    w(theirs, 'docs/guides/plugins.md', 'guide v2')

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: { version: 1, templateOwned: ['docs/guides/'], userOwned: [] },
      mergeFile: fakeMerge,
    })
    applyUpgradePlan(ours, p)

    expect(statusOf(p.entries, 'docs/guides/plugins.md')).toBe('take-theirs')
    expect(p.conflicts).toHaveLength(0)
    expect(readFileSync(join(ours, 'docs/guides/plugins.md'), 'utf8')).toBe('guide v2')
  })

  it('stays add-conflict for a newly owned file with no copy in the base tree', async () => {
    writeBaseManifest(['services/api/'])
    // absent from base entirely: both sides added it independently
    w(ours, 'docs/guides/plugins.md', 'instance guide')
    w(theirs, 'docs/guides/plugins.md', 'template guide')

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: { version: 1, templateOwned: ['docs/guides/'], userOwned: [] },
      mergeFile: fakeMerge,
    })

    expect(statusOf(p.entries, 'docs/guides/plugins.md')).toBe('add-conflict')
    expect(p.conflicts.map((x) => x.path)).toEqual(['docs/guides/plugins.md'])
  })

  it('stays add-conflict for an edited copy when the template also changed the newly owned file', async () => {
    writeBaseManifest(['services/api/'])
    w(base, 'docs/guides/plugins.md', 'guide v1')
    w(ours, 'docs/guides/plugins.md', 'guide v1 with local notes')
    w(theirs, 'docs/guides/plugins.md', 'guide v2')

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: { version: 1, templateOwned: ['docs/guides/'], userOwned: [] },
      mergeFile: fakeMerge,
    })

    expect(statusOf(p.entries, 'docs/guides/plugins.md')).toBe('add-conflict')
    expect(p.conflicts.map((x) => x.path)).toEqual(['docs/guides/plugins.md'])
  })

  it('resolves to unchanged (no false conflict) when the never-synced instance copy already matches theirs', async () => {
    writeBaseManifest(['services/api/'])
    w(base, 'infra/global/main.tf', 'upstream v1')
    w(theirs, 'infra/global/main.tf', 'upstream v1')
    w(ours, 'infra/global/main.tf', 'upstream v1') // instance happens to match already

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: CURRENT_MANIFEST,
      mergeFile: fakeMerge,
    })

    expect(statusOf(p.entries, 'infra/global/main.tf')).toBe('unchanged')
    expect(p.conflicts).toHaveLength(0)
  })

  it('resolves to added when the instance never had the file at all', async () => {
    writeBaseManifest(['services/api/'])
    w(base, 'infra/global/main.tf', 'upstream v1')
    w(theirs, 'infra/global/main.tf', 'upstream v1')
    // absent from ours entirely

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: CURRENT_MANIFEST,
      mergeFile: fakeMerge,
    })

    expect(statusOf(p.entries, 'infra/global/main.tf')).toBe('added')
  })

  it('keeps ordinary keep-ours behavior for a path already templateOwned at base (steady state)', async () => {
    // Regression guard: the path was ALREADY governed at the instance's base
    // version — the normal, correct case for keep-ours must be unaffected.
    writeBaseManifest(['infra/global/main.tf'])
    w(base, 'infra/global/main.tf', 'upstream v1')
    w(theirs, 'infra/global/main.tf', 'upstream v1')
    w(ours, 'infra/global/main.tf', 'instance edit, previously reconciled')

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: CURRENT_MANIFEST,
      mergeFile: fakeMerge,
    })

    expect(statusOf(p.entries, 'infra/global/main.tf')).toBe('keep-ours')
    expect(p.changes).toHaveLength(0)
  })

  it('falls back to prior behavior when base has no core-manifest.json at all (pre-ADR-0006 base)', async () => {
    // No writeBaseManifest() call — base carries no manifest whatsoever, the
    // only case old classify() ever saw. Cannot determine "newly owned" here,
    // so this must not regress into treating every path as newly-owned noise.
    w(base, 'infra/global/main.tf', 'upstream v1')
    w(theirs, 'infra/global/main.tf', 'upstream v1')
    w(ours, 'infra/global/main.tf', 'instance edit')

    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: CURRENT_MANIFEST,
      mergeFile: fakeMerge,
    })

    expect(statusOf(p.entries, 'infra/global/main.tf')).toBe('keep-ours')
  })
})

describe('gitMergeFile (real git integration)', () => {
  it('merges non-overlapping changes cleanly', async () => {
    const base = 'l1\nl2\nl3\nl4\nl5\n'
    const ours = 'OURS\nl2\nl3\nl4\nl5\n'
    const theirs = 'l1\nl2\nl3\nl4\nTHEIRS\n'
    const { conflicted, content } = await gitMergeFile(base, ours, theirs)
    expect(conflicted).toBe(false)
    expect(content).toContain('OURS')
    expect(content).toContain('THEIRS')
  })

  it('reports a conflict with markers when changes overlap', async () => {
    const base = 'line\n'
    const ours = 'ours\n'
    const theirs = 'theirs\n'
    const { conflicted, content } = await gitMergeFile(base, ours, theirs)
    expect(conflicted).toBe(true)
    expect(content).toContain('<<<<<<<')
    expect(content).toContain('>>>>>>>')
  })

  /**
   * #392. The merged content is written verbatim into the instance, so a lost
   * trailing newline is a real defect in a real file: ruff W292 for Python,
   * prettier --check for everything else, and a spurious "\ No newline at end
   * of file" hunk in a diff someone has to review carefully.
   *
   * It survived this long because the assertions above use `toContain`, which
   * is indifferent to how the string ends. These are not.
   */
  describe('preserves the trailing newline (#392)', () => {
    it('on a clean merge', async () => {
      const { conflicted, content } = await gitMergeFile(
        'l1\nl2\nl3\n',
        'OURS\nl2\nl3\n',
        'l1\nl2\nTHEIRS\n',
      )
      expect(conflicted).toBe(false)
      expect(content.endsWith('\n')).toBe(true)
    })

    it('on a conflicted merge, whose content is written out too', async () => {
      const { conflicted, content } = await gitMergeFile('line\n', 'ours\n', 'theirs\n')
      expect(conflicted).toBe(true)
      expect(content.endsWith('\n')).toBe(true)
    })

    it('when only one side changed — the common case in an upgrade', async () => {
      // The minimal reproduction: this returned 'y' before the fix.
      const { content } = await gitMergeFile('x\n', 'x\n', 'y\n')
      expect(content).toBe('y\n')
    })

    /**
     * Preserve, not append. A file that genuinely has no trailing newline must
     * keep that shape — the fix is "stop stripping", not "always add one",
     * which would corrupt any file where the absence is deliberate.
     */
    it('and does not invent one that was never there', async () => {
      const { content } = await gitMergeFile('x', 'x', 'y')
      expect(content).toBe('y')
    })
  })
})

import { existsSync, readFileSync } from 'node:fs'
import {
  applyUpgradePlan,
  parseGitHubRepo,
  pendingSeeds,
  seedMissingFiles,
  upgradeBranchName,
} from './core-upgrade.js'
import type { UpgradePlan } from './core-upgrade.js'

/**
 * An executable delivered by an upgrade must arrive executable.
 *
 * `writeFileSync` creates 0644, so without mirroring the upstream mode a shell
 * script lands non-executable and every `./script.sh` in the instance dies with
 * "Permission denied". Latent for the whole life of the upgrade path: no
 * upgrade had ever *added* an executable until scripts/biffo.sh (#440), which
 * an instance's CI runs on every job. Caught in a real instance, not here.
 */
describe('applyUpgradePlan — file modes', () => {
  it('mirrors the executable bit from the upstream tree', () => {
    const theirs = makeTmpDir('theirs-mode')
    const instance = makeTmpDir('inst-mode')
    try {
      writeFileSync(join(theirs, 'run.sh'), '#!/bin/sh\necho hi\n', { mode: 0o755 })
      writeFileSync(join(theirs, 'plain.txt'), 'data\n', { mode: 0o644 })

      const plan: UpgradePlan = {
        entries: [
          { path: 'run.sh', status: 'added', conflicted: false, content: '#!/bin/sh\necho hi\n' },
          { path: 'plain.txt', status: 'added', conflicted: false, content: 'data\n' },
        ],
        changes: [],
        conflicts: [],
        summary: {} as UpgradePlan['summary'],
      }
      applyUpgradePlan(instance, plan, theirs)

      expect(statSync(join(instance, 'run.sh')).mode & 0o111).not.toBe(0)
      // ...and does not make everything executable.
      expect(statSync(join(instance, 'plain.txt')).mode & 0o111).toBe(0)
    } finally {
      rmSync(theirs, { recursive: true, force: true })
      rmSync(instance, { recursive: true, force: true })
    }
  })
})

describe('applyUpgradePlan', () => {
  let dir: string
  beforeEach(() => {
    dir = makeTmpDir('apply')
  })
  afterEach(() => {
    rmSync(dir, { recursive: true, force: true })
  })

  it('writes content entries, deletes removed, and leaves keep-ours alone', () => {
    writeFileSync(join(dir, 'existing.py'), 'stays')
    mkdirSync(join(dir, 'services', 'api'), { recursive: true })
    writeFileSync(join(dir, 'services', 'api', 'gone.py'), 'old')

    const plan: UpgradePlan = {
      entries: [
        { path: 'services/api/new.py', status: 'added', conflicted: false, content: 'NEW' },
        { path: 'services/api/merged.py', status: 'merged', conflicted: false, content: 'MERGED' },
        { path: 'services/api/gone.py', status: 'removed', conflicted: false },
        { path: 'existing.py', status: 'keep-ours', conflicted: false },
      ],
      changes: [],
      conflicts: [],
      summary: {} as never,
    }

    const result = applyUpgradePlan(dir, plan)

    expect(readFileSync(join(dir, 'services/api/new.py'), 'utf8')).toBe('NEW')
    expect(readFileSync(join(dir, 'services/api/merged.py'), 'utf8')).toBe('MERGED')
    expect(existsSync(join(dir, 'services/api/gone.py'))).toBe(false)
    expect(readFileSync(join(dir, 'existing.py'), 'utf8')).toBe('stays') // untouched
    expect(result.written.sort()).toEqual(['services/api/merged.py', 'services/api/new.py'])
    expect(result.deleted).toEqual(['services/api/gone.py'])
  })

  it('writes conflict entries verbatim (markers included)', () => {
    const plan: UpgradePlan = {
      entries: [
        {
          path: 'a.py',
          status: 'conflict',
          conflicted: true,
          content: '<<<<<<<\nours\n=======\ntheirs\n>>>>>>>',
        },
      ],
      changes: [],
      conflicts: [],
      summary: {} as never,
    }
    applyUpgradePlan(dir, plan)
    expect(readFileSync(join(dir, 'a.py'), 'utf8')).toContain('<<<<<<<')
  })
})

/**
 * #1506. `biffo core upgrade` reads every file as a UTF-8 *string*
 * (`readFileSync(path, 'utf8')`) and writes it back the same way. Any byte
 * that is not valid UTF-8 decodes to U+FFFD (the replacement character), and
 * re-encoding U+FFFD writes 3 bytes for the 1-3 that were lost — corrupting
 * the file. Reproduced directly against the real fixture this repo ships:
 * `modules/cloud/aws/compute/placeholder.zip` is 156 bytes and passes
 * `unzip -t`; round-tripped through the pre-fix `readFileSync(p,
 * 'utf8')` / `writeFileSync(p, decoded)` pair it comes out 166 bytes (5
 * invalid byte sequences, each replaced by a 3-byte U+FFFD: 156 + 5*(3-1) =
 * 166) and fails `unzip -t` with "zipfile corrupt".
 *
 * The enumerable form, not a placeholder.zip-specific test: for every status
 * that carries content, the bytes `applyUpgradePlan` writes must equal the
 * bytes the plan read from the source tree — byte equality, never a string
 * or length comparison, because a string comparison of two mangled strings
 * (the exact shape of the bug this guard exists to catch) passes.
 */
describe('binary content survives the upgrade byte-for-byte (#1506)', () => {
  let base: string
  let ours: string
  let theirs: string
  let apply: string

  // Deliberately not a `text/plain`-flavoured byte range: every one of these
  // is an invalid UTF-8 *starting* byte (0x80-0xBF are continuation bytes
  // with nothing preceding them; 0xC0/0xC1 can only start an overlong
  // encoding, which is invalid), so `isUtf8`/`Buffer.isUtf8` is guaranteed to
  // reject the buffer built from them — this cannot accidentally decode as
  // valid text and take the wrong branch.
  const INVALID_UTF8_BYTES = Buffer.from([
    0x80, 0x81, 0xff, 0xfe, 0xc0, 0x00, 0x01, 0x02, 0xed, 0xa0, 0x80, 0x00,
  ])

  function realPlaceholderZip(): Buffer {
    return readFileSync(join(repoRoot, 'modules/cloud/aws/compute/placeholder.zip'))
  }

  beforeEach(() => {
    base = makeTmpDir('bin-base')
    ours = makeTmpDir('bin-ours')
    theirs = makeTmpDir('bin-theirs')
    apply = makeTmpDir('bin-apply')
  })
  afterEach(() => {
    for (const d of [base, ours, theirs, apply]) rmSync(d, { recursive: true, force: true })
  })

  function wb(root: string, rel: string, content: Buffer): void {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }

  async function planAndApply(): Promise<UpgradePlan> {
    const plan = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: MANIFEST,
      mergeFile: fakeMerge,
    })
    applyUpgradePlan(apply, plan, theirs)
    return plan
  }

  it('carries a freshly-added binary file byte-for-byte (status: added)', async () => {
    const zip = realPlaceholderZip()
    wb(theirs, 'services/api/asset.zip', zip)

    const plan = await planAndApply()
    const entry = plan.entries.find((e) => e.path === 'services/api/asset.zip')
    expect(entry?.status).toBe('added')
    expect(Buffer.isBuffer(entry?.content)).toBe(true)

    const written = readFileSync(join(apply, 'services/api/asset.zip'))
    expect(written.equals(zip)).toBe(true)
    expect(written.length).toBe(zip.length) // 156 bytes — not 166
  })

  it('carries an upgraded binary file byte-for-byte (status: take-theirs)', async () => {
    const oldZip = Buffer.from(INVALID_UTF8_BYTES) // instance never touched it
    const newZip = realPlaceholderZip() // upstream shipped a new version
    // Under services/api/ so the test MANIFEST (templateOwned) actually
    // governs it — the real placeholder.zip's OWN path is exercised by the
    // 'added' test above; this one is about the take-theirs mechanics.
    wb(base, 'services/api/placeholder.zip', oldZip)
    wb(ours, 'services/api/placeholder.zip', oldZip)
    wb(theirs, 'services/api/placeholder.zip', newZip)

    const plan = await planAndApply()
    const entry = plan.entries.find((e) => e.path === 'services/api/placeholder.zip')
    expect(entry?.status).toBe('take-theirs')

    const written = readFileSync(join(apply, 'services/api/placeholder.zip'))
    expect(written.equals(newZip)).toBe(true)
  })

  it('restores a deleted binary file byte-for-byte (status: restored, #395)', async () => {
    const zip = realPlaceholderZip()
    wb(base, 'services/api/placeholder.zip', zip)
    wb(theirs, 'services/api/placeholder.zip', zip)
    // absent from `ours` — the instance deleted a template-owned binary.

    const plan = await planAndApply()
    const entry = plan.entries.find((e) => e.path === 'services/api/placeholder.zip')
    expect(entry?.status).toBe('restored')

    const written = readFileSync(join(apply, 'services/api/placeholder.zip'))
    expect(written.equals(zip)).toBe(true)
  })

  it('carries the template side verbatim when both sides add the same binary path differently (add-conflict)', async () => {
    const theirsZip = realPlaceholderZip()
    const oursZip = INVALID_UTF8_BYTES
    wb(ours, 'services/api/asset.bin', oursZip)
    wb(theirs, 'services/api/asset.bin', theirsZip)

    const plan = await planAndApply()
    const entry = plan.entries.find((e) => e.path === 'services/api/asset.bin')
    expect(entry?.status).toBe('add-conflict')
    expect(entry?.conflicted).toBe(true)

    const written = readFileSync(join(apply, 'services/api/asset.bin'))
    expect(written.equals(theirsZip)).toBe(true)
  })

  it('never routes a binary file through the text merge engine, even when all three sides diverge', async () => {
    // The trap the issue names explicitly: `result.stdout` at the merge-driver
    // path (`gitMergeFile`) is a string, so a binary reaching it is mangled a
    // SECOND time even if the read that feeds it hadn't been. `fakeMerge`
    // below stands in for `gitMergeFile` and would corrupt/misbehave on binary
    // input; asserting it is never called (via the spy) proves the bypass,
    // not just its output.
    let mergeFileCalls = 0
    const spyMerge: MergeFileFn = async (b, o, t) => {
      mergeFileCalls++
      return fakeMerge(b, o, t)
    }

    const baseZip = Buffer.from([...INVALID_UTF8_BYTES]) // three genuinely
    const oursZip = realPlaceholderZip() // different byte
    const theirsZip = Buffer.from([...INVALID_UTF8_BYTES, 0x99]) // sequences

    wb(base, 'services/api/asset.bin', baseZip)
    wb(ours, 'services/api/asset.bin', oursZip)
    wb(theirs, 'services/api/asset.bin', theirsZip)

    const plan = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: MANIFEST,
      mergeFile: spyMerge,
    })

    expect(mergeFileCalls).toBe(0) // never handed to the text merge engine
    const entry = plan.entries.find((e) => e.path === 'services/api/asset.bin')
    // No meaningful three-way merge exists for a binary — surfaced as a
    // conflict for a human, resolved to the upstream bytes verbatim (the same
    // choice `restored` makes), never a synthesized diff3 of opaque bytes.
    expect(entry?.status).toBe('conflict')
    expect(entry?.conflicted).toBe(true)
    expect(Buffer.isBuffer(entry?.content)).toBe(true)
    expect((entry?.content as Buffer).equals(theirsZip)).toBe(true)

    applyUpgradePlan(apply, plan, theirs)
    const written = readFileSync(join(apply, 'services/api/asset.bin'))
    expect(written.equals(theirsZip)).toBe(true)
  })

  it('does not disturb a byte-identical binary file (status: unchanged, no write)', async () => {
    const zip = realPlaceholderZip()
    wb(base, 'services/api/asset.zip', zip)
    wb(ours, 'services/api/asset.zip', zip)
    wb(theirs, 'services/api/asset.zip', zip)

    const plan = await planAndApply()
    const entry = plan.entries.find((e) => e.path === 'services/api/asset.zip')
    expect(entry?.status).toBe('unchanged')
    expect(entry?.content).toBeUndefined()
    expect(existsSync(join(apply, 'services/api/asset.zip'))).toBe(false) // nothing written
  })

  it('still three-way merges genuine UTF-8 text containing multi-byte characters', async () => {
    // Confirms the binary detection is not overbroad: real multi-byte UTF-8
    // (accents, emoji) must still take the ordinary text path, not the binary
    // bypass. Enough surrounding context lines that the two edits are a
    // genuine non-overlapping diff3 merge, not a same-line collision.
    const l = (greeting: string, extra = ''): string =>
      `l1\nl2\ngreeting = "${greeting}"\nl3\nl4\n${extra}`
    w(base, 'services/api/i18n.py', l('héllo'))
    w(ours, 'services/api/i18n.py', l('héllo 👋'))
    w(theirs, 'services/api/i18n.py', l('héllo', 'farewell = "au revoir"\n'))

    const plan = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: MANIFEST,
      mergeFile: gitMergeFile, // the REAL merge driver, not the fake
    })
    const entry = plan.entries.find((e) => e.path === 'services/api/i18n.py')
    expect(entry?.status).toBe('merged')
    expect(typeof entry?.content).toBe('string')
    expect(entry?.content).toContain('👋')
    expect(entry?.content).toContain('au revoir')
  })

  function w(root: string, rel: string, content: string): void {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }
})

describe('parseGitHubRepo', () => {
  it.each([
    ['git@github.com:acme/my-app.git', 'acme', 'my-app'],
    ['git@github.com:acme/my-app', 'acme', 'my-app'],
    ['https://github.com/acme/my-app.git', 'acme', 'my-app'],
    ['https://github.com/acme/my-app', 'acme', 'my-app'],
    ['https://x-access-token:TOKEN@github.com/acme/my-app.git', 'acme', 'my-app'],
  ])('parses %s', (url, owner, repo) => {
    expect(parseGitHubRepo(url)).toEqual({ owner, repo })
  })

  it('throws on an unrecognisable URL', () => {
    expect(() => parseGitHubRepo('ftp://nope')).toThrow()
  })
})

describe('upgradeBranchName', () => {
  it('builds a sanitised branch name', () => {
    expect(upgradeBranchName('0.1.0', '0.2.0')).toBe('biffo/core-upgrade-0.1.0-to-0.2.0')
  })
})

import {
  CARRIED_PRS_MARKER,
  buildCommitMessage,
  carriedPrNumbers,
  carriedPrsSection,
} from '../commands/core-upgrade.js'

describe('carried template PRs (#767)', () => {
  it('extracts PR numbers from squash subjects', () => {
    expect(
      carriedPrNumbers([
        'feat(cli): add --json output to `biffo core diff` (#746)',
        'fix(cli): pin the ownership guard (#750)',
        'chore: something with no PR number',
      ]),
    ).toEqual([746, 750])
  })

  it('ignores a number that is not the trailing squash marker', () => {
    // "(#123)" mid-subject is a reference, not this merge's own PR.
    expect(carriedPrNumbers(['fix(api): follow up on (#123) properly (#900)'])).toEqual([900])
    expect(carriedPrNumbers(['docs: mention #123 in the guide'])).toEqual([])
  })

  it('dedupes and sorts', () => {
    expect(carriedPrNumbers(['a (#5)', 'b (#3)', 'c (#5)'])).toEqual([3, 5])
  })

  it('emits a machine-readable marker, hidden from the reader', () => {
    const out = carriedPrsSection([750, 746, 746])
    expect(out.join('\n')).toContain(`<!-- ${CARRIED_PRS_MARKER}746,750 -->`)
  })

  it('emits nothing at all when there is nothing to record', () => {
    // An upgrade that cannot read the template history must add no noise, and
    // must not emit an empty marker that a parser would read as "carried none".
    expect(carriedPrsSection([])).toEqual([])
  })
})

describe('buildCommitMessage carries the same marker as the PR body (#1011)', () => {
  it('embeds the marker in the commit message when PRs were carried', () => {
    const message = buildCommitMessage('0.152.0', '0.155.0', [750, 746])
    expect(message).toContain(`<!-- ${CARRIED_PRS_MARKER}746,750 -->`)
  })

  it('keeps the subject as the first line, blank line, then the marker', () => {
    // `--apply` can commit and then fail at the push step, aborting before the
    // PR is ever opened (#1011). This commit is made first, so a hand-created
    // PR from it still carries the marker only if it survives being embedded
    // in the message itself — not appended after it in some form a hand-made
    // PR wouldn't reproduce.
    const message = buildCommitMessage('0.1.0', '0.2.0', [5])
    expect(message.split('\n')).toEqual([
      'chore(core): upgrade template core 0.1.0 -> 0.2.0',
      '',
      `<!-- ${CARRIED_PRS_MARKER}5 -->`,
    ])
  })

  it('adds no marker at all when nothing was carried', () => {
    const message = buildCommitMessage('0.1.0', '0.2.0', [])
    expect(message).toBe('chore(core): upgrade template core 0.1.0 -> 0.2.0')
    expect(message).not.toContain(CARRIED_PRS_MARKER)
  })
})

describe('planCoreUpgrade reads the template as a git tree, not a directory (#1006)', () => {
  let base: string
  let ours: string
  let theirs: string

  function git(repo: string, args: string[]): void {
    execFileSync('git', ['-C', repo, ...args], { stdio: 'ignore' })
  }
  function w(root: string, rel: string, content: string): void {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }

  beforeEach(() => {
    base = makeTmpDir('base')
    ours = makeTmpDir('ours')
    // The target tree is a live template checkout, which is what the fast path
    // ("the target IS this checkout's latest tag") and --to-template both hand
    // the planner.
    theirs = makeTmpDir('theirs')
    git(theirs, ['init', '--quiet'])
  })
  afterEach(() => {
    for (const d of [base, ours, theirs]) rmSync(d, { recursive: true, force: true })
  })

  function plan() {
    return planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: MANIFEST,
      mergeFile: fakeMerge,
    })
  }

  it('does not propose a gitignored build artifact under a template-owned prefix', async () => {
    // Exactly the report: `core upgrade` against biffo-platform proposed
    // `added apps/portal/tsconfig.tsbuildinfo` and two `.terraform.lock.hcl`
    // files. All three are gitignored and absent from origin/dev — they exist
    // only because the operator had run a build and a `terraform init`.
    w(theirs, '.gitignore', '*.tsbuildinfo\n.terraform.lock.hcl\n')
    w(theirs, 'services/api/real.py', 'shipped upstream')
    git(theirs, ['add', '-A'])
    w(theirs, 'services/api/tsconfig.tsbuildinfo', 'LOCAL BUILD OUTPUT')
    w(theirs, 'services/api/.terraform.lock.hcl', 'LOCAL TERRAFORM INIT')

    const p = await plan()
    expect(p.changes.map((c) => c.path)).toEqual(['services/api/real.py'])
  })

  it('does not propose an untracked file even when nothing ignores it', async () => {
    w(theirs, 'services/api/real.py', 'shipped upstream')
    git(theirs, ['add', '-A'])
    w(theirs, 'services/api/scratch.py', 'never committed')

    const p = await plan()
    expect(p.changes.map((c) => c.path)).toEqual(['services/api/real.py'])
  })

  it('still carries every tracked template-owned file', async () => {
    // The filter must narrow to the git tree, not to the diff — a genuinely
    // new upstream file has to keep arriving.
    w(theirs, 'services/api/a.py', 'v2')
    w(theirs, 'services/api/new.py', 'brand new')
    git(theirs, ['add', '-A'])
    w(base, 'services/api/a.py', 'v1')
    w(ours, 'services/api/a.py', 'v1')

    const p = await plan()
    expect(p.changes.map((c) => c.path).sort()).toEqual([
      'services/api/a.py',
      'services/api/new.py',
    ])
  })

  it('ignores untracked files in the merge base tree too', async () => {
    // A stale artifact in the BASE checkout is just as fabricated: it makes a
    // file look like something upstream deleted, so the upgrade proposes a
    // deletion the instance never asked for.
    git(base, ['init', '--quiet'])
    w(base, 'services/api/a.py', 'v1')
    git(base, ['add', '-A'])
    w(base, 'services/api/tsconfig.tsbuildinfo', 'LOCAL BUILD OUTPUT')
    w(ours, 'services/api/a.py', 'v1')
    w(ours, 'services/api/tsconfig.tsbuildinfo', 'instance build output')
    w(theirs, 'services/api/a.py', 'v1')
    git(theirs, ['add', '-A'])

    const p = await plan()
    expect(p.changes).toEqual([])
  })

  it('leaves the instance tree unfiltered — the merge sees it as it is', async () => {
    // The instance is a git repo too, but its working tree is the one thing the
    // three-way merge must read literally, so an instance-side edit still wins
    // as keep-ours rather than being invisible.
    git(ours, ['init', '--quiet'])
    w(base, 'services/api/a.py', 'v1')
    w(theirs, 'services/api/a.py', 'v1')
    git(theirs, ['add', '-A'])
    w(ours, 'services/api/a.py', 'local edit, never committed')

    const p = await plan()
    expect(p.entries.find((e) => e.path === 'services/api/a.py')?.status).toBe('keep-ours')
  })
})

describe('planCoreUpgrade orphan report (#1026)', () => {
  let base: string
  let ours: string
  let theirs: string

  function git(repo: string, args: string[]): void {
    execFileSync('git', ['-C', repo, ...args], { stdio: 'ignore' })
  }
  function w(root: string, rel: string, content: string): void {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }

  beforeEach(() => {
    base = makeTmpDir('base')
    ours = makeTmpDir('ours')
    theirs = makeTmpDir('theirs')
  })
  afterEach(() => {
    for (const d of [base, ours, theirs]) rmSync(d, { recursive: true, force: true })
  })

  function plan() {
    return planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest: MANIFEST,
      mergeFile: fakeMerge,
    })
  }

  it('excludes a gitignored file from the orphan report', async () => {
    // A build artifact left inside a template-owned prefix (#1006's exact
    // shape, applied to the orphan report) — it must not inflate the count an
    // instance is ratcheted against.
    git(ours, ['init', '--quiet'])
    w(ours, '.gitignore', '*.tsbuildinfo\n')
    w(ours, 'services/api/real_instance_file.py', 'a genuinely orphaned file')
    git(ours, ['add', '-A'])
    w(ours, 'services/api/build.tsbuildinfo', 'BUILD ARTIFACT')

    const p = await plan()
    expect(p.orphaned.map((e) => e.path)).toEqual(['services/api/real_instance_file.py'])
  })

  it('excludes an untracked-but-not-ignored file too', async () => {
    git(ours, ['init', '--quiet'])
    w(ours, 'services/api/real_instance_file.py', 'a genuinely orphaned file')
    git(ours, ['add', '-A'])
    w(ours, 'services/api/scratch.py', 'never committed')

    const p = await plan()
    expect(p.orphaned.map((e) => e.path)).toEqual(['services/api/real_instance_file.py'])
  })

  it('does not filter anything when oursDir is not a git repo', async () => {
    // The fail-open contract `gitTrackedFiles` already has: unable to answer
    // the question means nothing is excluded, matching the merge's own
    // unfiltered read of `oursDir` (#1006's comment on `planCoreUpgrade`).
    w(ours, 'services/api/whatever.py', 'not even a repo here')
    const p = await plan()
    expect(p.orphaned.map((e) => e.path)).toEqual(['services/api/whatever.py'])
  })

  it('carves an instance-sanctioned path out of the report entirely, via the real manifest', async () => {
    // End-to-end proof of the #1026 manifest change: a test the instance
    // writes under the sanctioned carve-out never even reaches classify() as
    // template-owned, so it cannot appear as an orphan.
    const manifest = readCoreManifest(repoRoot)
    w(ours, 'services/api/tests/instance/test_tabsii_router.py', 'def test(): pass')
    const p = await planCoreUpgrade({
      baseDir: base,
      oursDir: ours,
      theirsDir: theirs,
      manifest,
      mergeFile: fakeMerge,
    })
    expect(p.orphaned).toEqual([])
    expect(p.entries.map((e) => e.path)).not.toContain(
      'services/api/tests/instance/test_tabsii_router.py',
    )
  })
})

// Instance-invalid, gated per #384: scripts/verify-deployed.checks is now
// user-owned (the whole point of this issue), so an instance's real copy is
// EXPECTED to diverge from the template's stub — reading it against a
// hardcoded STUB constant would red an instance's CI on a file it correctly
// customised. This suite asserts on the TEMPLATE's own repo-root layout only.
describe.skipIf(isInstanceRepo(repoRoot))(
  'scripts/verify-deployed.checks survives an upgrade that ships the stub (#1706)',
  () => {
    // The exact shape the issue describes: a template version before this file
    // existed (no base copy), an instance that populated it with real checks
    // independently of any core upgrade (the "seeded" file the header promises),
    // and a newer template that now ships the comment-only stub. That is
    // `!inBase && inTheirs && inOurs` in classify() — the "add-conflict" branch —
    // and add-conflict resolves to THEIRS verbatim with no skip in
    // applyUpgradePlan. Before the #1706 manifest fix, this path is
    // template-owned by the bare `scripts/` prefix and reaches classify() at
    // all; the fix carves it into userOwned so it never does.
    const STUB = readFileSync(join(repoRoot, 'scripts/verify-deployed.checks'), 'utf8')
    const POPULATED = `${STUB}\nenrollments-nonempty  unit-staff  GET  /api/v1/lms/my/enrollments  non-empty\n`

    let base: string
    let ours: string
    let theirs: string
    let apply: string

    function w(root: string, rel: string, content: string): void {
      const p = join(root, rel)
      mkdirSync(dirname(p), { recursive: true })
      writeFileSync(p, content)
    }

    beforeEach(() => {
      base = makeTmpDir('vdc-base')
      ours = makeTmpDir('vdc-ours')
      theirs = makeTmpDir('vdc-theirs')
      apply = makeTmpDir('vdc-apply')
    })
    afterEach(() => {
      for (const d of [base, ours, theirs, apply]) rmSync(d, { recursive: true, force: true })
    })

    it("preserves the instance's real checks (userOwned, via the real manifest)", async () => {
      const manifest = readCoreManifest(repoRoot)
      // No base copy: the template is only introducing the stub now.
      w(ours, 'scripts/verify-deployed.checks', POPULATED)
      w(theirs, 'scripts/verify-deployed.checks', STUB)
      // `apply` stands in for the instance's real working tree — already
      // holding the populated file, exactly as `ours` does.
      w(apply, 'scripts/verify-deployed.checks', POPULATED)

      const plan = await planCoreUpgrade({
        baseDir: base,
        oursDir: ours,
        theirsDir: theirs,
        manifest,
        mergeFile: fakeMerge,
      })
      // User-owned means it never even reaches classify() as a template-owned
      // path — no entry for it at all, so applyUpgradePlan has nothing to write.
      expect(plan.entries.map((e) => e.path)).not.toContain('scripts/verify-deployed.checks')

      applyUpgradePlan(apply, plan, theirs)
      const written = readFileSync(join(apply, 'scripts/verify-deployed.checks'), 'utf8')
      expect(written).toBe(POPULATED)
    })

    it('demonstrates the pre-#1706 defect against a manifest without the carve-out', async () => {
      // Fail-first control: reconstruct the manifest as it stood before this
      // issue's fix by dropping the one entry that carves the path out, the
      // same technique #755's "was template-owned before the carve-out" test
      // uses. Against that manifest, the real add-conflict/applyUpgradePlan
      // path DOES overwrite the instance's populated checks with the stub —
      // proving the defect is live in the mechanism, not merely in the
      // manifest's current text.
      const manifest = readCoreManifest(repoRoot)
      const before: CoreManifest = {
        ...manifest,
        userOwned: manifest.userOwned.filter((p) => p !== 'scripts/verify-deployed.checks'),
      }
      expect(before.userOwned.length).toBe(manifest.userOwned.length - 1)

      w(ours, 'scripts/verify-deployed.checks', POPULATED)
      w(theirs, 'scripts/verify-deployed.checks', STUB)
      w(apply, 'scripts/verify-deployed.checks', POPULATED)

      const plan = await planCoreUpgrade({
        baseDir: base,
        oursDir: ours,
        theirsDir: theirs,
        manifest: before,
        mergeFile: fakeMerge,
      })
      const entry = plan.entries.find((e) => e.path === 'scripts/verify-deployed.checks')
      expect(entry?.status).toBe('add-conflict')

      applyUpgradePlan(apply, plan, theirs)
      const written = readFileSync(join(apply, 'scripts/verify-deployed.checks'), 'utf8')
      // The instance's real checks are gone, replaced by the template's stub.
      expect(written).toBe(STUB)
      expect(written).not.toBe(POPULATED)
    })
  },
)

describe('orphan baseline (#1026)', () => {
  let instance: string

  beforeEach(() => {
    instance = makeTmpDir('orphan-baseline')
  })
  afterEach(() => {
    rmSync(instance, { recursive: true, force: true })
  })

  it('reads null when no baseline file exists yet', () => {
    expect(readOrphanBaseline(instance)).toBeNull()
  })

  it('round-trips a written baseline', () => {
    writeOrphanBaseline(instance, 18)
    const baseline: OrphanBaseline | null = readOrphanBaseline(instance)
    expect(baseline).toEqual({ count: 18 })
  })

  it('throws on a malformed baseline file rather than silently treating it as absent', () => {
    writeFileSync(join(instance, ORPHAN_BASELINE_FILE), 'not json at all')
    expect(() => readOrphanBaseline(instance)).toThrow(/not valid JSON/)
  })

  it('throws when the shape is wrong (negative count)', () => {
    writeFileSync(join(instance, ORPHAN_BASELINE_FILE), JSON.stringify({ count: -1 }))
    expect(() => readOrphanBaseline(instance)).toThrow(/invalid/)
  })
})

describe('checkOrphanRatchet (#1026)', () => {
  it('never fails when no baseline has been established yet', () => {
    const r = checkOrphanRatchet(45, null)
    expect(r).toEqual({ count: 45, baseline: null, increased: false })
  })

  it('does not fail when the count matches the baseline', () => {
    const r = checkOrphanRatchet(18, { count: 18 })
    expect(r.increased).toBe(false)
  })

  it('does not fail when the count dropped below the baseline', () => {
    // Cleanup is credited automatically here — the ratchet just never fails,
    // it does not require re-recording a lower baseline to stay green.
    const r = checkOrphanRatchet(10, { count: 18 })
    expect(r.increased).toBe(false)
  })

  it('fails when the count exceeds the baseline', () => {
    const r = checkOrphanRatchet(19, { count: 18 })
    expect(r).toEqual({ count: 19, baseline: 18, increased: true })
  })
})

describe('seed mode (core-api.instance.tf)', () => {
  const F = 'infra/environments/dev/core-api.instance.tf'
  const setup = (instanceContent: string | null) => {
    const theirs = makeTmpDir('seed-theirs')
    const inst = makeTmpDir('seed-inst')
    mkdirSync(join(theirs, 'infra/environments/dev'), { recursive: true })
    writeFileSync(join(theirs, F), 'locals { core_api_instance_environment = {} }\n')
    if (instanceContent !== null) {
      mkdirSync(join(inst, 'infra/environments/dev'), { recursive: true })
      writeFileSync(join(inst, F), instanceContent)
    }
    return { theirs, inst }
  }

  it('seeds an instance that has no core-api.instance.tf', () => {
    const { theirs, inst } = setup(null)
    expect(pendingSeeds(inst, theirs, [F])).toEqual([F])
    expect(seedMissingFiles(inst, theirs, [F])).toEqual([F])
    expect(readFileSync(join(inst, F), 'utf8')).toContain('core_api_instance_environment')
    expect(pendingSeeds(inst, theirs, [F])).toEqual([])
  })

  it('never overwrites an existing file', () => {
    const { theirs, inst } = setup('# mine\n')
    expect(seedMissingFiles(inst, theirs, [F])).toEqual([])
    expect(readFileSync(join(inst, F), 'utf8')).toBe('# mine\n')
  })
})
