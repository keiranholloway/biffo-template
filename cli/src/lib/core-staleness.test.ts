import { execFileSync } from 'node:child_process'
import { chmodSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { delimiter, join } from 'node:path'
import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  checkCoreStaleness,
  coreStalenessBody,
  coreStalenessTitle,
  fileCoreStalenessIssue,
} from './core-staleness.js'
import { makeTmpDir } from '../test-utils/tmp.js'

// Data captured 2026-10-07: tabsii-platform `dev` (583c9bad) pinned 0.371.0.
const minors = (to: number): string[] => {
  const tags = ['core-v0.365.0', 'core-v0.365.1', 'not-a-tag']
  for (let m = 366; m <= to; m++) tags.push(`core-v0.${m}.0`)
  return tags
}
const TAGS_1021 = minors(384)
const TAGS_BEFORE_2426 = minors(383)

const subjects = (from: string, to: string): string[] => {
  expect(from).toBe('core-v0.371.0')
  return to === 'core-v0.384.0'
    ? ['feat: pre-push lane (#2426)', 'fix: x (#2400)']
    : ['fix: x (#2400)']
}

const dirs: string[] = []
function instance(content?: string): string {
  const d = makeTmpDir('stale')
  dirs.push(d)
  mkdirSync(d, { recursive: true })
  if (content !== undefined) writeFileSync(join(d, 'biffo.core.json'), content)
  return d
}
afterEach(() => {
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true })
})

describe('checkCoreStaleness', () => {
  it('tabsii-platform at 10:21 UTC: behind by 13, carries 2426', () => {
    const [f, ...rest] = checkCoreStaleness(instance('{"version":"0.371.0"}'), {
      tags: TAGS_1021,
      subjectsBetween: subjects,
    })
    expect(rest).toEqual([])
    expect(f).toMatchObject({ status: 'behind', behindBy: 13, newestTag: 'core-v0.384.0' })
    expect(f?.carriedPrs).toContain(2426)
  })

  it('with the tag list cut at 0.383.0 names that tag and omits 2426', () => {
    const [f] = checkCoreStaleness(instance('{"version":"0.371.0"}'), {
      tags: TAGS_BEFORE_2426,
      subjectsBetween: subjects,
    })
    expect(f?.newestTag).toBe('core-v0.383.0')
    expect(f?.carriedPrs).not.toContain(2426)
  })

  it('biffo-platform at 0.365.0 returns one finding', () => {
    const r = checkCoreStaleness(instance('{"version":"0.365.0"}'), { tags: TAGS_1021 })
    expect(r).toHaveLength(1)
    expect(r[0]?.status).toBe('behind')
  })

  it('current pin: no finding', () => {
    expect(checkCoreStaleness(instance('{"version":"0.384.0"}'), { tags: TAGS_1021 })).toEqual([])
  })

  it('no biffo.core.json: not an instance, no finding', () => {
    expect(checkCoreStaleness(instance(), { tags: TAGS_1021 })).toEqual([])
  })

  it('unparseable version is cannot-tell, never current', () => {
    const r = checkCoreStaleness(instance('{"version":"x"}'), { tags: TAGS_1021 })
    expect(r).toHaveLength(1)
    expect(r[0]?.status).toBe('cannot-tell')
    expect(checkCoreStaleness(instance('not json'), { tags: TAGS_1021 })[0]?.status).toBe(
      'cannot-tell',
    )
  })

  it('no core tags at all is cannot-tell', () => {
    expect(checkCoreStaleness(instance('{"version":"0.1.0"}'), { tags: [] })[0]?.status).toBe(
      'cannot-tell',
    )
  })
})

describe('core staleness issue filing', () => {
  const finding = (pin: string) =>
    checkCoreStaleness(instance(`{"version":"${pin}"}`), {
      tags: TAGS_1021,
      subjectsBetween: () => ['a (#1)'],
    })[0]!

  it('title is stable across pins', () => {
    const t = (pin: string) => {
      const create = vi.fn().mockReturnValue('url')
      fileCoreStalenessIssue('tabsii-platform', 'tabsii-com/tabsii-platform', finding(pin), 'run', {
        listOpenIssues: () => [],
        create,
      })
      return create.mock.calls[0]?.[1]
    }
    expect(t('0.371.0')).toBe('core staleness: tabsii-platform is behind biffo-template')
    expect(t('0.371.0')).toBe(t('0.383.0'))
    expect(coreStalenessTitle('tabsii-platform')).toBe(t('0.383.0'))
  })

  const titled = (login?: string) => [
    {
      title: 'core staleness: tabsii-platform is behind biffo-template',
      author: login === undefined ? null : { login },
    },
  ]

  it.each(['app/biffo-fleet', 'keiranholloway'])(
    'an open issue with that title from %s: no create, no comment',
    (login) => {
      const create = vi.fn()
      const comment = vi.fn()
      const gh = { listOpenIssues: () => titled(login), create, comment }
      const r = fileCoreStalenessIssue('tabsii-platform', 'o/r', finding('0.371.0'), 'run', gh)
      expect(r.action).toBe('exists')
      expect(create).not.toHaveBeenCalled()
      expect(comment).not.toHaveBeenCalled()
    },
  )

  it.each(['stranger', 'biffo-fleet', 'app/github-actions', undefined])(
    'a forged issue with that title (author %s) does not suppress the filing',
    (login) => {
      const create = vi.fn().mockReturnValue('url')
      const r = fileCoreStalenessIssue('tabsii-platform', 'o/r', finding('0.371.0'), 'run', {
        listOpenIssues: () => titled(login),
        create,
      })
      expect(r).toEqual({ action: 'opened', url: 'url' })
      expect(create).toHaveBeenCalledOnce()
    },
  )

  it('body carries pin, tag, PR count and the remedy', () => {
    const body = coreStalenessBody(finding('0.371.0'), 'RUN')
    expect(body).toContain('0.371.0')
    expect(body).toContain('core-v0.384.0')
    expect(body).toContain('carried by this upgrade: 1')
    expect(body).toContain('--apply --no-push')
    expect(body).toContain('Do not hand-merge template files')
  })

  it('remedy pins the CLI to the --to target, even for a release newer than the filing', () => {
    const body = coreStalenessBody(finding('0.371.0'), 'RUN')
    const script = /```\n([\s\S]*?)\n```/.exec(body)![1]!
    // No `@biffo/cli` without a version: that runs a stale global install.
    expect(script).toContain('@biffo/cli')
    expect(script).not.toMatch(/@biffo\/cli(?!@)/)

    // Run the remedy for real against a template that has released since filing.
    const root = instance()
    const template = join(root, 'template')
    const bin = join(root, 'bin')
    mkdirSync(template)
    mkdirSync(bin)
    const git = (...args: string[]) =>
      execFileSync(
        'git',
        ['-C', template, '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...args],
        { stdio: 'ignore' },
      )
    git('init')
    git('commit', '--allow-empty', '--no-gpg-sign', '-m', 'x')
    // 0.99.0 sorts above 0.385.0 as text, not as a version.
    for (const v of ['0.99.0', '0.384.0', '0.385.0']) git('tag', '--no-sign', `core-v${v}`)
    const argsFile = join(root, 'npx-args')
    writeFileSync(join(bin, 'npx'), '#!/bin/sh\nprintf "%s\\n" "$@" > "$NPX_ARGS"\n')
    chmodSync(join(bin, 'npx'), 0o755)

    const local = script.replace('https://github.com/keiranholloway/biffo-template', template)
    expect(local).not.toBe(script)
    execFileSync('sh', ['-e', '-c', local], {
      cwd: root,
      stdio: 'ignore',
      env: {
        ...process.env,
        TMPDIR: root,
        NPX_ARGS: argsFile,
        PATH: `${bin}${delimiter}${process.env.PATH}`,
      },
    })

    const argv = readFileSync(argsFile, 'utf8').trim().split('\n')
    expect(argv).toContain('@biffo/cli@0.385.0')
    expect(argv[argv.indexOf('--to') + 1]).toBe('0.385.0')
  })
})
