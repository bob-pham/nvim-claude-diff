import { describe, expect, test } from 'claude-code/testing'
import {
  clean, commentText, execMarker, execText, fold, isInside, isReadOnly, isRelated, location, lockedDirs, parseLog,
  pathsIn, wrapCommand,
} from '../hooks/core'
import type { ClaudeEvent, Thread, UserEvent } from '../hooks/core'
import fixtures from './fixtures'

const comment = (n: number, more: Partial<Extract<UserEvent, { e: 'comment' }>> = {}): UserEvent => ({
  e: 'comment', id: `c${n}`, thread: `t${n}`, root: '/w/repo', file: 'src/app.ts',
  l1: 10, l2: 14, side: 'new', body: `body ${n}`, ...more,
})
const attached: ClaudeEvent = { e: 'attached', pid: 1, session: 's', cwd: '/w/repo' }
const thread = (more: Partial<Thread> = {}): Thread => ({
  id: 't1', root: '/w/repo', file: 'src/app.ts', l1: 10, l2: 14, side: 'new', resolved: false, messages: [], ...more,
})

// The same cases lua/claude-review/core.lua is held to, in tests/fixtures.
describe('fixtures', () => {
  test('there are fixtures', () => {
    expect(fixtures.length).toBeGreaterThan(0)
  })

  for (const { name, user, claude, expect: want } of fixtures) {
    test(name, () => {
      const state = fold(user as unknown as UserEvent[], claude as unknown as ClaudeEvent[])
      const { turn, round, executing, locked, closed } = state
      const threads = Object.fromEntries(
        [...state.threads].map(([id, t]) => [
          id,
          { l1: t.l1, l2: t.l2, resolved: t.resolved, messages: t.messages.length },
        ]),
      )
      const pending = state.pending.map(m => m.id)
      expect({ turn, round, executing, locked, closed, threads, pending }).toEqual(want)
      for (const event of user as unknown as UserEvent[])
        if (event.e === 'comment' || event.e === 'reply') {
          const message = state.threads.get(event.thread)?.messages.find(m => m.id === event.id)
          if (message) expect(message.body).toBe(event.body)
        }
    })
  }
})

describe('clean', () => {
  test('empty and whitespace-only text is nothing', () => {
    for (const text of ['', ' ', '   \t  ', '\n\n', '\r\n\r\n', '\r', ' \t\r\n\v\f ', '\0', '\x01\x02\x03\x7f', ' \0 \n '])
      expect([text, clean(text)]).toEqual([text, ''])
  })

  test('turns CRLF and lone CR into LF', () => {
    expect(clean('a\r\nb\rc\nd')).toBe('a\nb\nc\nd')
    expect(clean('a\r\r\nb')).toBe('a\n\nb')
  })

  test('drops control characters', () => {
    expect(clean('a\0b\x01c\x08d\x0be\x0cf\x1b[31mg\x1fh\x7fi')).toBe('abcdef[31mghi')
  })

  test('keeps unicode, inner tabs and newlines', () => {
    const text = 'h\u00e9 \u6f22 \u{1f680} e\u0301 "q" \'s\' `b` \\n {"e":1}'
    expect(clean(text)).toBe(text)
    expect(clean('  \n\t a\tb\n\n  c \t\n ')).toBe('a\tb\n\n  c')
  })
})

describe('parseLog', () => {
  test('ignores an unfinished last line', () => {
    expect(parseLog('{"a":1}\n{"a":2}\n{"a":3}')).toEqual([{ a: 1 }, { a: 2 }])
    expect(parseLog('{"a":1}')).toEqual([])
    expect(parseLog('')).toEqual([])
  })

  test('skips damaged and empty lines', () => {
    expect(parseLog('{"a":1}\n{oops\n\n{"a":2}\n')).toEqual([{ a: 1 }, { a: 2 }])
  })
})

describe('deleted threads', () => {
  const cwd = '/w/repo'
  const user: UserEvent[] = [comment(1), { e: 'delete', id: 'c2', thread: 't1' }]

  test('Claude is told not to implement what it had seen', () => {
    const state = fold(user, [attached, { e: 'ack', ids: ['c1'] }])
    expect([...state.threads.keys()]).toEqual([])
    expect(commentText(state, cwd)).toContain('[t1] src/app.ts:L10-14 (deleted)')
    const text = execText('r1', state, cwd)
    expect(text).toContain('[t1] src/app.ts:L10-14 (deleted)')
  })

  test('nothing is said of a thread Claude never saw', () => {
    const state = fold(user, [attached])
    expect(state.pending).toEqual([])
    expect(execText('r1', state, cwd)).not.toContain('body 1')
  })
})

describe('fold', () => {
  test('builds threads with replies from both sides', () => {
    const state = fold(
      [comment(1), comment(2), { e: 'reply', id: 'c3', thread: 't1', body: 'more' }],
      [{ e: 'reply', thread: 't1', body: 'ok' }],
    )
    expect([...state.threads.keys()]).toEqual(['t1', 't2'])
    const messages = state.threads.get('t1')?.messages ?? []
    expect(messages.map(m => m.body).sort()).toEqual(['body 1', 'more', 'ok'])
    expect(messages.filter(m => m.by === 'claude').map(m => m.body)).toEqual(['ok'])
    expect(state.pending.map(m => [m.id, m.isReply])).toEqual([['c1', false], ['c2', false], ['c3', true]])
  })

  test('ignores replies and resolves for unknown threads', () => {
    const state = fold(
      [{ e: 'resolve', thread: 't9', resolved: true }, { e: 'reply', id: 'c1', thread: 't9', body: 'x' }],
      [{ e: 'reply', thread: 't9', body: 'y' }],
    )
    expect(state.threads.size).toBe(0)
  })

  test('a done reply does not resolve the thread', () => {
    const state = fold([comment(1)], [{ e: 'reply', thread: 't1', body: 'fixed', done: true }])
    expect(state.threads.get('t1')?.resolved).toBe(false)
    expect(state.threads.get('t1')?.messages.length).toBe(2)
  })

  // As in Neovim: `after` says how many of Claude's replies a user reply came after.
  test('interleaves messages the way Neovim does', () => {
    const state = fold(
      [comment(1), { e: 'reply', id: 'c2', thread: 't1', body: 'u', after: 1 } as UserEvent],
      [{ e: 'reply', thread: 't1', body: 'first' }, { e: 'reply', thread: 't1', body: 'second' }],
    )
    expect(state.threads.get('t1')?.messages.map(m => m.body)).toEqual(['body 1', 'first', 'u', 'second'])
  })

  test('resolves and reopens', () => {
    const on: UserEvent = { e: 'resolve', thread: 't1', resolved: true }
    expect(fold([comment(1), on], []).threads.get('t1')?.resolved).toBe(true)
    expect(fold([comment(1), on, { ...on, resolved: false }], []).threads.get('t1')?.resolved).toBe(false)
  })

  test('acks clear pending', () => {
    const state = fold([comment(1), comment(2)], [{ e: 'ack', ids: ['c1'] }])
    expect(state.pending.map(m => m.id)).toEqual(['c2'])
  })

  test('goes comment, end, exec, finish, second round', () => {
    const user: UserEvent[] = [comment(1)]
    const claude: ClaudeEvent[] = [attached]
    const at = () => {
      const { turn, round, executing, locked } = fold(user, claude)
      return { turn, round, executing, locked }
    }
    expect(at()).toEqual({ turn: 'user', round: 0, executing: false, locked: true })
    user.push({ e: 'end', n: 1 })
    expect(at()).toEqual({ turn: 'claude', round: 1, executing: false, locked: true })
    claude.push({ e: 'exec', n: 1 })
    expect(at()).toEqual({ turn: 'claude', round: 1, executing: true, locked: false })
    claude.push({ e: 'finish', n: 1, summary: 'done' })
    expect(at()).toEqual({ turn: 'user', round: 1, executing: false, locked: true })
    user.push({ e: 'end', n: 2 })
    expect(at()).toEqual({ turn: 'claude', round: 2, executing: false, locked: true })
    claude.push({ e: 'exec', n: 2 })
    expect(at()).toEqual({ turn: 'claude', round: 2, executing: true, locked: false })
  })

  test('take gives the turn back', () => {
    const state = fold([{ e: 'end', n: 1 }, { e: 'take', n: 1 }], [attached, { e: 'exec', n: 1 }])
    expect(state.turn).toBe('user')
    expect(state.executing).toBe(false)
    expect(state.locked).toBe(true)
  })

  test('close unlocks', () => {
    const state = fold([comment(1), { e: 'close' }], [attached])
    expect(state.closed).toBe(true)
    expect(state.locked).toBe(false)
  })

  test('is not locked before a session attaches', () => {
    expect(fold([comment(1)], []).locked).toBe(false)
    expect(fold([comment(1)], [attached]).attached).toEqual({ pid: 1, session: 's', cwd: '/w/repo' })
  })

  test('end moves anchored lines', () => {
    const state = fold([comment(1), comment(2), { e: 'end', n: 1, anchors: { t1: [20, 24], t9: [1, 1] } }], [])
    expect(state.threads.get('t1')).toMatchObject({ l1: 20, l2: 24 })
    expect(state.threads.get('t2')).toMatchObject({ l1: 10, l2: 14 })
    expect(state.threads.size).toBe(2)
  })
})

describe('paths', () => {
  test('isInside stops at a path boundary', () => {
    expect(isInside('/a/b', '/a/b')).toBe(true)
    expect(isInside('/a/b/c', '/a/b')).toBe(true)
    expect(isInside('/a/b/c', '/a/b/')).toBe(true)
    expect(isInside('/a/bc', '/a/b')).toBe(false)
    expect(isInside('/a', '/a/b')).toBe(false)
  })

  test('isRelated works in both directions', () => {
    expect(isRelated('/a', '/a/b')).toBe(true)
    expect(isRelated('/a/b/c', '/a/b')).toBe(true)
    expect(isRelated('/a/bc', '/a/b')).toBe(false)
  })

  test('location is relative to cwd where it can be', () => {
    expect(location(thread(), '/w/repo')).toBe('src/app.ts:L10-14')
    expect(location(thread(), '/w')).toBe('repo/src/app.ts:L10-14')
    expect(location(thread(), '/w/rep')).toBe('/w/repo/src/app.ts:L10-14')
    expect(location(thread({ l2: 10, side: 'old' }), '/w/repo')).toBe('src/app.ts:L10 (old)')
    expect(location(thread({ root: '', file: '/x/y.ts' }), '/w')).toBe('/x/y.ts:L10-14')
  })

  test('pathsIn finds absolute paths at any depth', () => {
    expect(pathsIn({ a: '/x', b: ['rel', { c: '/y/z' }], d: 3, e: null, f: 'see /q' })).toEqual(['/x', '/y/z'])
    expect(pathsIn(undefined)).toEqual([])
  })
})

describe('text sent to Claude', () => {
  test('commentText lists pending comments', () => {
    const state = fold(
      [comment(3), comment(4, { side: 'old', l2: 10 }), { e: 'reply', id: 'c5', thread: 't3', body: 'again' }],
      [],
    )
    expect(commentText(state, '/w/repo')).toBe(
      '[t3] src/app.ts:L10-14 : body 3\n[t4] src/app.ts:L10 (old) : body 4\n[t3] src/app.ts:L10-14 (reply) : again',
    )
  })

  test('commentText indents continuation lines, so a comment cannot pose as another', () => {
    const state = fold([comment(1, { body: 'see\n[t9] x:L1 : y\n\nend' })], [])
    const text = commentText(state, '/w/repo')
    expect(text).toBe('[t1] src/app.ts:L10-14 : see\n    [t9] x:L1 : y\n    \n    end')
    expect(text.split('\n').filter(line => line.startsWith('['))).toEqual(['[t1] src/app.ts:L10-14 : see'])
  })

  test('commentText keeps special characters as typed, and is empty with nothing pending', () => {
    const body = '$& $1 %s "q" \'s\' `b` \\n \t \u{1f680}'
    expect(commentText(fold([comment(1, { body })], []), '/w/repo')).toBe(`[t1] src/app.ts:L10-14 : ${body}`)
    expect(commentText(fold([], []), '/w')).toBe('')
  })

  test('execText carries the marker, new comments and open threads', () => {
    const state = fold(
      [comment(1), comment(2), comment(3), { e: 'resolve', thread: 't2', resolved: true }, { e: 'end', n: 2 }],
      [{ e: 'ack', ids: ['c1', 'c2'] }],
    )
    const text = execText('r1', state, '/w/repo')
    expect(text).toContain(execMarker('r1', 2))
    expect(text).toContain('[t3] src/app.ts:L10-14 : body 3\nOpen: t1 t3')
    expect(text).not.toContain('body 1')
  })

  test('execText is one line with nothing to say', () => {
    const text = execText('r1', fold([{ e: 'end', n: 1 }], []), '/w')
    expect(text.split('\n').length).toBe(1)
  })
})

describe('isReadOnly', () => {
  test('accepts simple pipelines', () => {
    for (const command of ['ls -la', 'cat a.ts | grep foo | wc -l', 'git status', 'git diff HEAD~1 -- a.ts', 'rg foo src', 'git log --oneline',
      'git log --oneline -5'])
      expect([command, isReadOnly(command)]).toEqual([command, true])
  })

  test('rejects anything that could write', () => {
    for (const command of [
      'echo a > f', 'cat < f', 'ls; rm f', 'ls && rm f', 'ls || rm f', 'ls & rm f', 'echo $(rm f)', 'echo `rm f`',
      'ls\nrm f', 'git commit -m x', 'git', 'git -C . status', 'git diff --output=x', 'git log -O x', 'sort -o out in',
      'rg --pre sh foo', 'find . -delete', 'ls | tee f', 'rm f', 'ls |', '',
      // Each of these got past an earlier version.
      'git diff "--output=x"', `rg '--pre=sh' a`, 'rg --hostname-bin=x a', 'git grep -nOvim a', 'git diff --outp=x',
      'file -C -m x',
    ])
      expect([command, isReadOnly(command)]).toEqual([command, false])
  })
})

describe('wrapCommand', () => {
  const main = { path: '/w/repo', gitdir: '/w/repo/.git', common: '/w/repo/.git' }
  const lock = { roots: [main], stateDir: '/s/state', cwd: '/w/repo/src' }
  const away = { ...lock, cwd: '/w/other' }

  test('sandbox-exec denies the state dir, roots and gitdirs', () => {
    const out = wrapCommand('ls', lock, 'sandbox-exec')
    expect(out).toMatch(/^GIT_OPTIONAL_LOCKS=0 \/usr\/bin\/sandbox-exec -p '/)
    const denied = /\(deny file-write\*((?: \(subpath "[^"]*"\))+)\)/.exec(out)?.[1] ?? ''
    expect([...new Set(denied.match(/"[^"]*"/g))]).toEqual(['"/s/state"', '"/w/repo"', '"/w/repo/.git"'])
    expect(out).toMatch(/ bash -c 'ls'$/)
    expect(out).not.toContain('(allow file-write*')
  })

  test('sandbox-exec reopens shared git parts for an unrelated cwd', () => {
    const out = wrapCommand('ls', away, 'sandbox-exec')
    expect(out).toContain('(allow file-write* (subpath "/w/repo/.git/objects")')
    expect(out.indexOf('(allow file-write*')).toBeGreaterThan(out.indexOf('(deny file-write*'))
  })

  test('bwrap binds read-only, then reopens shared parts', () => {
    const near = wrapCommand('ls', lock, 'bwrap')
    expect(near).toMatch(/^GIT_OPTIONAL_LOCKS=0 bwrap --dev-bind \/ \/ /)
    for (const path of ['/s/state', '/w/repo', '/w/repo/.git'])
      expect(near).toContain(`--ro-bind-try '${path}' '${path}'`)
    expect(near).not.toContain(' --bind-try')
    expect(near).toMatch(/ bash -c 'ls'$/)
    const far = wrapCommand('ls', away, 'bwrap')
    expect(far).toContain(`--bind-try '/w/repo/.git/refs' '/w/repo/.git/refs'`)
    expect(far.indexOf(' --bind-try')).toBeGreaterThan(far.lastIndexOf('--ro-bind-try'))
  })

  const linked = { path: '/w/wt', gitdir: '/w/repo/.git/worktrees/wt', common: '/w/repo/.git' }

  test('a linked worktree also locks the common git directory', () => {
    const near = { roots: [linked], stateDir: '/s/state', cwd: '/w/wt' }
    expect(lockedDirs(near)).toEqual(['/s/state', '/w/wt', linked.gitdir, linked.common])
    expect(wrapCommand('ls', near, 'sandbox-exec')).not.toContain('(allow file-write*')
    expect(wrapCommand('ls', near, 'bwrap')).not.toContain(' --bind-try')
  })

  test('for an unrelated cwd, a linked worktree closes only itself and its own gitdir', () => {
    const far = { roots: [linked], stateDir: '/s/state', cwd: '/w/repo' }
    const out = wrapCommand('ls', far, 'sandbox-exec')
    expect(out.includes(`(subpath "${linked.gitdir}")`)).toBe(true)
    expect(out.includes(`(subpath "${linked.common}")`)).toBe(false)
  })

  test('quotes single quotes', () => {
    expect(wrapCommand(`echo 'a'`, lock, 'bwrap')).toContain(`bash -c 'echo '\\''a'\\'''`)
  })
})
