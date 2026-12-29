import { describe, expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

const meta = { id: 'r1', roots: [{ path: '/w/repo', gitdir: '/w/repo/.git', common: '/w/repo/.git' }], base: 'HEAD' }

/** A review attached to this session, held in memory beneath the plugin. */
function world(on: On) {
  const files: Record<string, string> = {
    '/state/reviews/r1/meta.json': JSON.stringify(meta),
    '/state/reviews/r1/claude.jsonl': `${JSON.stringify({ e: 'attached', pid: 7, session: 's', cwd: '/w/repo' })}\n`,
  }
  const prompts: string[] = []
  const session = { status: 'busy' as 'busy' | 'idle' }
  on('env.get', (_$, e) => ({ value: e.name === 'CLAUDE_REVIEW_STATE' ? '/state' : undefined }))
  on('process.hookEnv', () => ({ value: { CLAUDE_PID: '7' } }))
  on('session.cwd', () => ({ value: '/w/repo' }))
  on('session.info', () => ({ value: { state: { status: session.status } } as never }))
  on('fs.stat', (_$, e) => ({ value: { kind: 'dir', realPath: e.path } as never }))
  on('fs.exists', () => ({ value: true }))
  on('fs.list', () => ({ value: [{ name: 'r1' }] as never }))
  on('fs.read', (_$, e) => ({ value: files[e.path] ?? '' }))
  on('fs.write', (_$, e) => {
    files[e.path] = e.text
    return { value: undefined }
  })
  on('process.run', (_$, e) => {
    const [name, , path] = e.argv
    if (name === 'tee') files[path!] = (files[path!] ?? '') + (e.init?.stdin ?? '')
    return { value: { exitCode: 0, stdout: 'abc123\n', stderr: '' } as never }
  })
  on('ui.status', () => ({ value: undefined }))
  on('prompt.submit', (_$, e) => {
    prompts.push(e.text)
    return { text: e.text }
  })
  const comment = (n: number, body: string) => {
    const event = { e: 'comment', id: `m${n}`, thread: `t${n}`, root: '/w/repo', file: 'a.ts', l1: 1, l2: 1, side: 'new' }
    files['/state/reviews/r1/user.jsonl'] = `${files['/state/reviews/r1/user.jsonl'] ?? ''}${JSON.stringify({ ...event, body })}\n`
  }
  on('session.id', () => ({ value: 's' }))
  return { files, prompts, session, comment }
}

describe('handing over', () => {
  test('/review-done records the round, and the message is built only once it can be sent', async ($, on) => {
    const clock = mock.clock(on)
    const { files, prompts, session, comment } = world(on)
    comment(1, 'first')
    await $.command.run({ command: 'review-done', args: '' })
    expect(files['/state/reviews/r1/claude.jsonl']).toContain('{"e":"end","n":1}')
    expect(files['/state/reviews/r1/snapshots.json']).toContain('abc123')

    await clock.advance(5000)
    expect(prompts).toEqual([])

    comment(2, 'added while busy')
    session.status = 'idle'
    await clock.advance(5000)
    expect(prompts[0]).toContain('added while busy')
    expect(prompts[0]).toContain('reviews your changes in Neovim')
  })
})
