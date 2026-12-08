/**
 * Host-port handling in `scripts/pg-test-db.sh`: the first-choice port avoids the
 * kernel's ephemeral range, a failed bind removes the half-created container and
 * tries another port, `docker port` says where a container is, and a readiness
 * timeout prints why `psql` failed.
 *
 * Drives the real script with stub `docker`, `psql` and `cat` (the last only to
 * stand in for `/proc/sys/net/ipv4/ip_local_port_range`).
 */

import { spawnSync } from 'node:child_process'
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, it } from 'vitest'
import { makeTmpDir } from '../test-utils/tmp.js'

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../../..')
const SCRIPT = join(repoRoot, 'scripts/pg-test-db.sh')

const BIND_ERROR =
  'docker: Error response from daemon: failed to set up container networking: ' +
  'failed to bind host port 0.0.0.0:1/tcp: address already in use'
const ALLOCATED_ERROR = 'docker: Error response from daemon: Bind failed: port is already allocated'
/** Deliberately not any port the script could derive: only `docker port` says it. */
const PUBLISHED = '12345'

interface Options {
  /** How many `docker run` / `docker start` calls fail before one succeeds. */
  runFailures?: number
  startFailures?: number
  error?: string
  /** A container that already exists, stopped. */
  existing?: boolean
  /** The stub psql never connects. */
  psqlError?: string
  /** Contents of the ephemeral-range file; `null` means it cannot be read. */
  range?: string | null
  /** The repo to build; its path is the checkout key. */
  checkout?: string
  env?: Record<string, string>
}

function addSchema(dir: string) {
  mkdirSync(join(dir, 'db/imports/app'), { recursive: true })
  writeFileSync(join(dir, 'db/imports/app/schema.sql'), 'CREATE TABLE t (id int);\n')
}

function makeCheckout() {
  const dir = makeTmpDir('biffo-pg-checkout')
  addSchema(dir)
  return dir
}

function run(options: Options = {}) {
  const dir = makeTmpDir('biffo-pg-port')
  const bin = join(dir, 'bin')
  mkdirSync(bin, { recursive: true })
  addSchema(dir)
  const calls = join(dir, 'calls.log')
  writeFileSync(calls, '')
  if (options.existing) writeFileSync(join(dir, 'exists'), '')
  writeFileSync(join(dir, 'error'), `${options.error ?? BIND_ERROR}\n`)

  const stubs: Record<string, string> = {
    // `run` creates the container even when it then fails, as the real one does.
    docker: `#!/bin/sh
echo "$*" >> "$D/calls.log"
fails() { # $1 = verb, $2 = how many of its calls fail
  [ "$(grep -c "^$1 " "$D/calls.log")" -le "$2" ]
}
case "$1" in
  ps) [ -f "$D/exists" ] && case "$*" in *"{{.Names}}") echo biffo-pg-test-port ;; esac ;;
  run)
    touch "$D/exists"
    if fails run ${options.runFailures ?? 0}; then cat "$D/error" >&2; exit 125; fi
    touch "$D/up" ;;
  start)
    if fails start ${options.startFailures ?? 0}; then cat "$D/error" >&2; exit 1; fi
    touch "$D/up" ;;
  rm) rm -f "$D/exists" "$D/up" ;;
  port) [ -f "$D/up" ] || exit 1; printf '0.0.0.0:${PUBLISHED}\\n[::]:${PUBLISHED}\\n' ;;
  inspect) echo created ;;
esac
exit 0
`,
    psql: options.psqlError
      ? `#!/bin/sh\necho ${JSON.stringify(options.psqlError)} >&2\nexit 2\n`
      : '#!/bin/sh\n[ -f "$D/up" ]\n',
    cat: `#!/bin/sh
if [ "$1" = /proc/sys/net/ipv4/ip_local_port_range ]; then
  ${options.range === null ? 'exit 1' : `printf '%s\\n' '${options.range ?? '32768\t60999'}'; exit 0`}
fi
exec /bin/cat "$@"
`,
  }
  for (const [name, body] of Object.entries(stubs)) {
    writeFileSync(join(bin, name), body)
    chmodSync(join(bin, name), 0o755)
  }

  const result = spawnSync('sh', [SCRIPT, '--export'], {
    cwd: dir,
    encoding: 'utf8',
    timeout: 30_000,
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH ?? ''}`,
      D: dir,
      BIFFO_REPO_ROOT: options.checkout ?? dir,
      BIFFO_PG_CONTAINER: 'biffo-pg-test-port',
      BIFFO_PG_PORT: '',
      BIFFO_PG_HOST: '',
      BIFFO_PG_DB: 'port_test',
      BIFFO_PG_IMAGE: 'postgres:16',
      BIFFO_PG_READY_SECS: '0',
      BIFFO_PG_REAP_HOURS: '0',
      ...options.env,
    },
  })
  const log = readFileSync(calls, 'utf8').split('\n')
  return {
    status: result.status,
    out: String(result.stdout ?? ''),
    said: String(result.stderr ?? ''),
    log,
    ports: log.filter((l) => l.startsWith('run ')).map((l) => Number(/-p (\d+):5432/.exec(l)?.[1])),
    containerLeft: existsSync(join(dir, 'exists')),
  }
}

describe('pg-test-db.sh first-choice port', () => {
  // Several checkouts, because one derived port can miss a range by luck.
  const checkouts = Array.from({ length: 12 }, makeCheckout)

  it.each([
    ['a stubbed range', '20000\t64999', 20000, 64999],
    ['another stubbed range', '40000\t65535', 40000, 65535],
    ['the default range when the file cannot be read', null, 32768, 60999],
  ])('lies outside %s', (_name, range, lo, hi) => {
    for (const checkout of checkouts) {
      const [port] = run({ range, checkout }).ports
      expect(port).toBeGreaterThanOrEqual(1024)
      expect(port).toBeLessThanOrEqual(65535)
      expect(port! < lo || port! > hi, `port ${port} is inside ${lo}-${hi}`).toBe(true)
    }
  })

  it('is the same on every run of one checkout', () => {
    const checkout = makeCheckout()
    const first = run({ checkout }).ports
    expect(first).toHaveLength(1)
    expect(run({ checkout }).ports).toEqual(first)
  })
})

describe('pg-test-db.sh when the port cannot be bound', () => {
  it.each([BIND_ERROR, ALLOCATED_ERROR])(
    'removes the half-created container and tries another port (%s)',
    (error) => {
      const r = run({ runFailures: 1, error })
      expect(r.status, r.said).toBe(0)
      expect(r.said).toContain(error)
      expect(r.ports).toHaveLength(2)
      expect(r.ports[1]).not.toBe(r.ports[0])
      const verbs = r.log.map((l) => l.split(' ')[0]).filter((v) => v === 'run' || v === 'rm')
      expect(verbs).toEqual(['run', 'rm', 'run'])
      const second = r.log.filter((l) => l.startsWith('run '))[1]
      expect(second).toContain(`--label biffo.port=${r.ports[1]} `)
      expect(r.out).toContain(`@localhost:${PUBLISHED}/`)
    },
  )

  it('gives up after a bounded number of ports and leaves no container', () => {
    const r = run({ runFailures: 100 })
    expect(r.status).not.toBe(0)
    expect(r.ports).toHaveLength(5)
    expect(r.containerLeft).toBe(false)
  })

  it('removes the container and prints the full error on any other run failure', () => {
    const error = `docker: Error response from daemon: ${'x'.repeat(400)} the-end`
    const r = run({ runFailures: 1, error })
    expect(r.status).not.toBe(0)
    expect(r.said).toContain(error)
    expect(r.ports).toHaveLength(1)
    expect(r.containerLeft).toBe(false)
  })

  it('does not remove a container it did not create (name conflict)', () => {
    const r = run({
      runFailures: 1,
      error: 'Conflict. The container name "/x" is already in use by container "abc".',
    })
    expect(r.status).not.toBe(0)
    expect(r.log.some((l) => l.startsWith('rm '))).toBe(false)
  })

  it('moves an existing container whose port is taken', () => {
    const r = run({ existing: true, startFailures: 1 })
    expect(r.status, r.said).toBe(0)
    expect(r.log).toContain('rm -f -v biffo-pg-test-port')
    expect(r.ports).toHaveLength(1)
    expect(r.out).toContain(`@localhost:${PUBLISHED}/`)
  })

  it('reads the port of an existing container back from docker port', () => {
    const r = run({ existing: true })
    expect(r.status, r.said).toBe(0)
    expect(r.ports).toEqual([])
    expect(r.out).toContain(`@localhost:${PUBLISHED}/`)
  })

  it('with BIFFO_PG_PORT set, fails naming the port without trying another', () => {
    const r = run({ runFailures: 100, env: { BIFFO_PG_PORT: '45678' } })
    expect(r.status).not.toBe(0)
    expect(r.said).toContain('port 45678 is already in use')
    expect(r.ports).toEqual([45678])
    expect(r.containerLeft).toBe(false)
  })

  it('with BIFFO_PG_PORT set, a failed start of a never-started container removes it', () => {
    const r = run({ existing: true, startFailures: 1, env: { BIFFO_PG_PORT: '45678' } })
    expect(r.status).not.toBe(0)
    expect(r.said).toContain('BIFFO_PG_PORT=45678')
    expect(r.ports).toEqual([])
    expect(r.containerLeft).toBe(false)
  })
})

describe('pg-test-db.sh readiness timeout', () => {
  it('prints the last psql error before the container logs', () => {
    const message = 'psql: error: server closed the connection unexpectedly'
    const r = run({ psqlError: message })
    expect(r.status).not.toBe(0)
    expect(r.said).toContain(message)
    expect(r.said.indexOf(message)).toBeLessThan(r.said.indexOf('logs of biffo-pg-test-port'))
  })
})
