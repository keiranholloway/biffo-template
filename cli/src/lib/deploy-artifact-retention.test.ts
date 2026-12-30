/**
 * Deploy artifacts are only needed long enough to rerun a failed deploy job.
 * Left on the 90-day default, one `api-service-*` copy per build exhausted an
 * instance's artifact storage quota and blocked its deploys (biffo-template#2634).
 */

import { readFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'

// cli/src/lib/ -> cli/src/ -> cli/ -> repo root
const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../../..')
const workflow = readFileSync(join(repoRoot, '.github/workflows/deploy-app.yml'), 'utf8')

/** The non-comment lines of the upload step publishing `name`, trimmed. */
function uploadStep(name: string): string[] {
  const step = workflow
    .split(/^ {6}(?=- )/m)
    .find((s) => s.startsWith('- uses: actions/upload-artifact@') && s.includes(`name: ${name}\n`))
  // The last step of a job also carries the next job's header; stop at the first blank line.
  return (step ?? '')
    .split('\n\n')[0]!
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => !l.startsWith('#'))
}

describe.each(['dev', 'staging', 'prod'])('deploy-app.yml %s artifacts', (env) => {
  it.each([`portal-build-${env}`, `api-service-${env}`])('%s is kept for 3 days', (name) => {
    expect(uploadStep(name)).toContain('retention-days: 3')
  })

  it('leaves the API tests out and keeps services/api/ as the artifact root', () => {
    const lines = uploadStep(`api-service-${env}`)
    const start = lines.indexOf('path: |')
    // One include path only: a second would move the root up to their common ancestor.
    expect(lines.slice(start, start + 4)).toEqual([
      'path: |',
      'services/api/',
      '!services/api/tests/',
      'retention-days: 3',
    ])
  })
})
