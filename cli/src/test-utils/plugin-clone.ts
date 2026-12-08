import { execa } from '../lib/exec.js'

/** Env that stops an inherited `GIT_DIR` (set inside git hooks) redirecting a
 * fixture's git commands at the real repository. */
const env = { GIT_DIR: undefined, GIT_WORK_TREE: undefined, GIT_INDEX_FILE: undefined }

const git = (dir: string, ...args: string[]) => execa('git', args, { cwd: dir, env })

export async function addGitRemote(dir: string, name: string, url: string): Promise<void> {
  await git(dir, 'remote', 'add', name, url)
}

/**
 * Turns `dir` into a git repository with one commit holding its contents, and
 * an `origin` remote when `remoteUrl` is given. Returns the commit's SHA.
 */
export async function makeGitClone(dir: string, remoteUrl?: string): Promise<string> {
  await git(dir, 'init', '-q', '-b', 'main')
  await git(dir, 'add', '-A')
  await git(
    dir,
    '-c',
    'user.email=test@example.com',
    '-c',
    'user.name=Test',
    '-c',
    'commit.gpgsign=false',
    'commit',
    '-q',
    '--allow-empty',
    '-m',
    'init',
  )
  if (remoteUrl) await addGitRemote(dir, 'origin', remoteUrl)
  return (await git(dir, 'rev-parse', 'HEAD')).stdout.trim()
}
