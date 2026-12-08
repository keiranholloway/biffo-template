import { execa } from 'execa'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it, vi } from 'vitest'
import { addGitRemote, makeGitClone } from '../test-utils/plugin-clone.js'
import { makeTmpDir } from '../test-utils/tmp.js'
import {
  PLUGIN_PROVENANCE_FILENAME,
  inTreePluginProvenance,
  readProvenance,
  reconcileProvenance,
  resolveLocalProvenance,
  resolveRegistryProvenance,
  writePluginProvenance,
} from './plugin-provenance.js'

async function initGitRepo(dir: string): Promise<void> {
  await execa('git', ['init', '-q'], { cwd: dir })
  await execa('git', ['config', 'user.email', 'test@example.com'], { cwd: dir })
  await execa('git', ['config', 'user.name', 'Test'], { cwd: dir })
}

describe('readProvenance', () => {
  it('reports absent when no provenance file exists — a plugin vendored before #1547', () => {
    const dir = makeTmpDir('plugin-dir')
    expect(readProvenance(dir)).toEqual({ status: 'absent' })
  })

  it('reports invalid, distinct from absent, for unparseable JSON', () => {
    const dir = makeTmpDir('plugin-dir')
    writeFileSync(join(dir, PLUGIN_PROVENANCE_FILENAME), '{ not json')
    const result = readProvenance(dir)
    expect(result.status).toBe('invalid')
  })

  it('reports invalid for well-formed JSON missing required fields', () => {
    const dir = makeTmpDir('plugin-dir')
    writeFileSync(join(dir, PLUGIN_PROVENANCE_FILENAME), JSON.stringify({ origin: 'x' }))
    const result = readProvenance(dir)
    expect(result.status).toBe('invalid')
  })

  it('round-trips a written record', () => {
    const dir = makeTmpDir('plugin-dir')
    const record = {
      origin: 'https://github.com/acme/widgets',
      ref: null,
      sha: 'a'.repeat(40),
      recordedAt: '2026-01-01T00:00:00.000Z',
      inTree: false,
    }
    writePluginProvenance(dir, record)
    const result = readProvenance(dir)
    expect(result).toEqual({ status: 'present', record })
  })
})

describe('inTreePluginProvenance', () => {
  it('never carries a SHA or ref — there is no external source to compare against', () => {
    const record = inTreePluginProvenance('services/widgets')
    expect(record).toMatchObject({ origin: 'services/widgets', ref: null, sha: null, inTree: true })
  })
})

describe('resolveRegistryProvenance', () => {
  it('is pure — takes the SHA as a parameter rather than resolving it, so it never touches the network', () => {
    const record = resolveRegistryProvenance('https://github.com/acme/widgets', 'a'.repeat(40))
    expect(record).toMatchObject({
      origin: 'https://github.com/acme/widgets',
      ref: null,
      sha: 'a'.repeat(40),
      inTree: false,
    })
  })

  it('honestly records an unknown SHA as null rather than fabricating one', () => {
    const record = resolveRegistryProvenance('https://github.com/acme/widgets', null)
    expect(record.sha).toBeNull()
  })
})

describe('resolveLocalProvenance', () => {
  it('handles a non-git --local source honestly: sha and ref come back null, not fabricated', async () => {
    const dir = makeTmpDir('plugin-source')
    writeFileSync(join(dir, 'biffo.plugin.json'), '{}')

    const record = await resolveLocalProvenance(dir, dir)

    expect(record.origin).toBe(dir)
    expect(record.sha).toBeNull()
    expect(record.ref).toBeNull()
    expect(record.inTree).toBe(false)
  })

  it('records a real SHA and branch for a git --local source', async () => {
    const dir = makeTmpDir('plugin-source')
    await initGitRepo(dir)
    writeFileSync(join(dir, 'biffo.plugin.json'), '{}')
    await execa('git', ['add', '-A'], { cwd: dir })
    await execa('git', ['commit', '-q', '-m', 'init'], { cwd: dir })
    const { stdout: expectedSha } = await execa('git', ['rev-parse', 'HEAD'], { cwd: dir })

    const record = await resolveLocalProvenance(dir, dir)

    expect(record.sha).toBe(expectedSha.trim())
    expect(record.ref).not.toBeNull()
    expect(record.inTree).toBe(false)
  })
})

describe('resolveLocalProvenance — remote URL as origin (#2606)', () => {
  const URL_ = 'https://git.example.com/acme/widgets.git'

  async function originFor(remoteUrl: string): Promise<{ dir: string; origin: string }> {
    const dir = makeTmpDir('plugin-source')
    await makeGitClone(dir, remoteUrl)
    return { dir, origin: (await resolveLocalProvenance(dir, dir)).origin }
  }

  it("records a clone's origin remote, with sha and ref from the local checkout", async () => {
    const dir = makeTmpDir('plugin-source')
    const sha = await makeGitClone(dir, URL_)

    const record = await resolveLocalProvenance(dir, dir)

    expect(record).toMatchObject({ origin: URL_, sha, ref: 'main', inTree: false })
  })

  it('keeps the path for a clone with no remote', async () => {
    const dir = makeTmpDir('plugin-source')
    await makeGitClone(dir)
    expect((await resolveLocalProvenance(dir, dir)).origin).toBe(dir)
  })

  it('uses the only remote when it is not named origin', async () => {
    const dir = makeTmpDir('plugin-source')
    await makeGitClone(dir)
    await addGitRemote(dir, 'upstream', URL_)
    expect((await resolveLocalProvenance(dir, dir)).origin).toBe(URL_)
  })

  it('takes no origin, sha or ref from a repository that merely encloses the source', async () => {
    const outer = makeTmpDir('instance')
    const inner = join(outer, 'vendor', 'widgets')
    mkdirSync(inner, { recursive: true })
    writeFileSync(join(inner, 'biffo.plugin.json'), '{}')
    await makeGitClone(outer, URL_)

    expect(await resolveLocalProvenance(inner, inner)).toMatchObject({
      origin: inner,
      sha: null,
      ref: null,
      inTree: false,
    })
  })

  it('ignores an inherited GIT_DIR pointing at another repository', async () => {
    const other = makeTmpDir('instance')
    await makeGitClone(other, URL_)
    const dir = makeTmpDir('plugin-source')

    vi.stubEnv('GIT_DIR', join(other, '.git'))
    try {
      const record = await resolveLocalProvenance(dir, dir)
      expect(record).toMatchObject({ origin: dir, sha: null })
    } finally {
      vi.unstubAllEnvs()
    }
  })

  it.each([
    ['https://user:s3cret-token@git.example.com/acme/widgets.git', URL_],
    ['https://s3cret-token@git.example.com/acme/widgets.git', URL_],
    ['https://git.example.com/acme/widgets.git?token=s3cret-token', URL_],
    [
      'ssh://git:s3cret-token@git.example.com/acme/widgets.git',
      'ssh://git@git.example.com/acme/widgets.git',
    ],
    ['git@git.example.com:acme/widgets.git', 'git@git.example.com:acme/widgets.git'],
  ])('records %s without credentials', async (remote, expected) => {
    expect((await originFor(remote)).origin).toBe(expected)
  })

  it.each([
    '/srv/mirrors/widgets.git',
    '../widgets.git',
    'file:///srv/mirrors/widgets.git',
    'user:s3cret-token@git.example.com:acme/widgets.git',
  ])('keeps the source path when the remote is %s', async (remote) => {
    const { dir, origin } = await originFor(remote)
    expect(origin).toBe(dir)
  })
})

describe('reconcileProvenance', () => {
  it('returns the previous record unchanged when only recordedAt would differ', () => {
    const dir = makeTmpDir('plugin-dir')
    mkdirSync(dir, { recursive: true })
    const first = resolveRegistryProvenance('https://github.com/acme/widgets', 'a'.repeat(40))
    writePluginProvenance(dir, first)
    const onDiskAfterFirst = readFileSync(join(dir, PLUGIN_PROVENANCE_FILENAME), 'utf8')

    // A second call with the same origin/sha but a necessarily later
    // recordedAt (Date.now() has moved) must be a no-op on disk — this is
    // what keeps a byte-identical `plugin upgrade --local` refresh a genuine
    // no-op rather than a commit consisting only of a new timestamp.
    const previous = readProvenance(dir)
    const second = resolveRegistryProvenance('https://github.com/acme/widgets', 'a'.repeat(40))
    writePluginProvenance(dir, reconcileProvenance(previous, second))
    const onDiskAfterSecond = readFileSync(join(dir, PLUGIN_PROVENANCE_FILENAME), 'utf8')

    expect(onDiskAfterSecond).toBe(onDiskAfterFirst)
  })

  it('returns the next record when the SHA genuinely changed', () => {
    const dir = makeTmpDir('plugin-dir')
    mkdirSync(dir, { recursive: true })
    writePluginProvenance(
      dir,
      resolveRegistryProvenance('https://github.com/acme/widgets', 'a'.repeat(40)),
    )
    const previous = readProvenance(dir)
    const next = resolveRegistryProvenance('https://github.com/acme/widgets', 'b'.repeat(40))
    writePluginProvenance(dir, reconcileProvenance(previous, next))

    const result = readProvenance(dir)
    expect(result.status).toBe('present')
    expect(result.status === 'present' && result.record.sha).toBe('b'.repeat(40))
  })

  it('passes through the next record as-is when there is no previous one', () => {
    const dir = makeTmpDir('plugin-dir')
    mkdirSync(dir, { recursive: true })
    expect(existsSync(join(dir, PLUGIN_PROVENANCE_FILENAME))).toBe(false)

    const next = inTreePluginProvenance('services/widgets')
    writePluginProvenance(dir, reconcileProvenance(readProvenance(dir), next))

    expect(existsSync(join(dir, PLUGIN_PROVENANCE_FILENAME))).toBe(true)
    const result = readProvenance(dir)
    expect(result.status === 'present' && result.record).toEqual(next)
  })
})
