// Pure logic: no `$` here, so everything can be tested directly.
// The event format is shared with lua/claude-review/store.lua.

/** `gitdir` is the worktree's own; `common` is shared by every worktree of the repository. */
export type Root = { path: string; gitdir: string; common: string }
export type Meta = { id: string; roots: Root[]; base: string; created: number }

/** Thread id to its lines, and the text of the first one, as Neovim last saw them. */
export type Anchors = Record<string, [l1: number, l2: number, text?: string]>

export type UserEvent =
  | {
      e: 'comment'
      id: string
      thread: string
      root: string
      file: string
      l1: number
      l2: number
      side: 'new' | 'old'
      body: string
    }
  // `after` is how many of Claude's replies the thread had, which puts the two logs in order.
  | { e: 'reply'; id: string; thread: string; body: string; after?: number; anchors?: Anchors }
  | { e: 'resolve'; thread: string; resolved: boolean }
  | { e: 'end'; n: number; anchors?: Anchors }
  | { e: 'take'; n: number }
  | { e: 'close' }

export type ClaudeEvent =
  // `background` counts commands left running, which the lock cannot stop.
  | { e: 'attached'; pid: number; session: string; cwd: string; background?: number }
  | { e: 'ack'; ids: string[] }
  // `done` means Claude has nothing left to do there. Only the user resolves a thread.
  | { e: 'reply'; thread: string; body: string; done?: boolean }
  | { e: 'plan'; text: string }
  | { e: 'exec'; n: number }
  | { e: 'finish'; n: number; summary: string }

export type Message = { id?: string; by: 'user' | 'claude'; body: string; after?: number }
export type Thread = {
  id: string
  root: string
  file: string
  l1: number
  l2: number
  side: 'new' | 'old'
  resolved: boolean
  messages: Message[]
}
export type State = {
  attached?: { pid: number; session: string; cwd: string }
  round: number
  turn: 'user' | 'claude'
  executing: boolean
  locked: boolean
  closed: boolean
  threads: Map<string, Thread>
  pending: { id: string; thread: string; body: string; isReply: boolean }[]
  plan: string
}

/** Makes text safe to store and show; empty when nothing is left. */
export const clean = (text: string) =>
  text.replace(/\r\n?/g, '\n').replace(/[\x00-\x08\x0b-\x1f\x7f]/g, '').replace(/^[ \t\n]+|(?<![ \t\n])[ \t\n]+$/g, '')

/** Parses complete lines only: a line still being written has no newline yet. */
export function parseLog<T>(text: string): T[] {
  const out: T[] = []
  const lines = text.split('\n')
  lines.pop()
  for (const line of lines) {
    if (line === '') continue
    try {
      out.push(JSON.parse(line) as T)
    } catch {
      // A damaged line must not lose the rest of the review.
    }
  }
  return out
}

export function fold(user: UserEvent[], claude: ClaudeEvent[]): State {
  const threads = new Map<string, Thread>()
  const sent: State['pending'] = []
  const over = new Set<number>()
  const executed = new Set<number>()
  const acked = new Set<string>()
  let round = 0
  let closed = false
  let attached: State['attached']
  let plan = ''

  for (const ev of user) {
    if (ev.e === 'comment') {
      const { root, file, l1, l2, side } = ev
      threads.set(ev.thread, {
        id: ev.thread, root, file, l1, l2, side, resolved: false,
        messages: [{ id: ev.id, by: 'user', body: ev.body }],
      })
      sent.push({ id: ev.id, thread: ev.thread, body: ev.body, isReply: false })
    } else if (ev.e === 'reply') {
      const thread = threads.get(ev.thread)
      if (!thread) continue
      thread.messages.push({ id: ev.id, by: 'user', body: ev.body, after: ev.after ?? 0 })
      sent.push({ id: ev.id, thread: ev.thread, body: ev.body, isReply: true })
    } else if (ev.e === 'resolve') {
      const thread = threads.get(ev.thread)
      if (thread) thread.resolved = ev.resolved
    } else if (ev.e === 'end') {
      round = Math.max(round, ev.n)
    } else if (ev.e === 'take') over.add(ev.n)
    else if (ev.e === 'close') closed = true

    if ('anchors' in ev)
      for (const [id, [l1, l2]] of Object.entries(ev.anchors ?? {})) {
        const thread = threads.get(id)
        if (thread) Object.assign(thread, { l1, l2 })
      }
  }

  const replies = new Map<string, Message[]>()
  for (const ev of claude) {
    if (ev.e === 'attached') attached = { pid: ev.pid, session: ev.session, cwd: ev.cwd }
    else if (ev.e === 'ack') ev.ids.forEach(id => acked.add(id))
    else if (ev.e === 'reply')
      replies.set(ev.thread, [...(replies.get(ev.thread) ?? []), { by: 'claude', body: ev.body }])
    else if (ev.e === 'plan') plan = ev.text
    else if (ev.e === 'exec') executed.add(ev.n)
    else if (ev.e === 'finish') over.add(ev.n)
  }

  for (const [id, theirs] of replies) {
    const thread = threads.get(id)
    if (!thread) continue
    let used = 0
    const merged: Message[] = []
    for (const message of thread.messages) {
      while (used < Math.min(message.after ?? 0, theirs.length)) merged.push(theirs[used++]!)
      merged.push(message)
    }
    thread.messages = [...merged, ...theirs.slice(used)]
  }

  const turn = round > 0 && !over.has(round) ? 'claude' : 'user'
  const executing = turn === 'claude' && executed.has(round)
  return {
    attached, round, turn, executing, closed, threads, plan,
    // The lock holds until the execute prompt starts, so the planning turn
    // still running when the user hands over cannot edit early.
    locked: attached !== undefined && !closed && !executing,
    pending: sent.filter(m => !acked.has(m.id)),
  }
}

export const isInside = (path: string, dir: string) =>
  path === dir || path.startsWith(dir.endsWith('/') ? dir : `${dir}/`)

export const isRelated = (cwd: string, dir: string) => isInside(cwd, dir) || isInside(dir, cwd)

export function location(t: Thread, cwd: string): string {
  const full = t.root === '' ? t.file : `${t.root}/${t.file}`
  const path = isInside(full, cwd) ? full.slice(cwd.length).replace(/^\//, '') : full
  const lines = t.l1 === t.l2 ? `L${t.l1}` : `L${t.l1}-${t.l2}`
  return `${path}:${lines}${t.side === 'old' ? ' (old)' : ''}`
}

export function commentText(state: State, cwd: string): string {
  return state.pending
    .map(m => {
      const thread = state.threads.get(m.thread)
      const where = thread ? location(thread, cwd) : '?'
      // Indented, so a line of a comment that looks like another comment is not taken for one.
      return `[${m.thread}] ${where}${m.isReply ? ' (reply)' : ''} : ${m.body.replaceAll('\n', '\n    ')}`
    })
    .join('\n')
}

export const execMarker = (id: string, n: number) => `Review ${id}, round ${n}: your turn.`

export function execText(id: string, state: State, cwd: string): string {
  const open = [...state.threads.values()].filter(t => !t.resolved)
  const parts = [
    `${execMarker(id, state.round)} The lock is lifted. Carry out the plan now, reply on each ` +
      'thread you acted on, then call the review tool with action "finish".',
  ]
  if (state.pending.length) parts.push(`New comments:\n${commentText(state, cwd)}`)
  if (open.length)
    parts.push(`Open threads: ${open.map(t => `[${t.id}] ${location(t, cwd)}`).join(', ')}`)
  parts.push(state.plan ? `Your plan:\n${state.plan}` : 'You saved no plan; work from the threads.')
  return parts.join('\n\n')
}

// ---- the lock -------------------------------------------------------------

export type Lock = { roots: Root[]; stateDir: string; cwd: string }

const sq = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`
const sb = (s: string) => `"${s.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"`

/** Everything the lock closes. */
export const lockedDirs = (lock: Lock) => [lock.stateDir, ...lock.roots.flatMap(r => [r.path, r.gitdir, r.common])]

/**
 * Parts of a repository that its other worktrees write too. A session working
 * elsewhere keeps them, so a review of one worktree does not stop commits in another.
 */
const shared = (common: string) =>
  ['objects', 'refs', 'logs', 'worktrees', 'packed-refs', 'packed-refs.lock'].map(n => `${common}/${n}`)

export type Sandbox = 'sandbox-exec' | 'bwrap' | 'none'

export function wrapCommand(command: string, lock: Lock, sandbox: Exclude<Sandbox, 'none'>): string {
  // Rules apply in order and the last match wins: close everything, reopen what
  // is shared, then close the reviewed worktree's own git directory again.
  const isElsewhere = (r: Root) => !isRelated(lock.cwd, r.path)
  const isMain = (r: Root) => r.gitdir === r.common
  const denied = [
    lock.stateDir,
    ...lock.roots.flatMap(r => (isElsewhere(r) && !isMain(r) ? [r.path, r.gitdir] : [r.path, r.gitdir, r.common])),
  ]
  const open = lock.roots.filter(r => isElsewhere(r) && isMain(r)).flatMap(r => shared(r.common))
  const reclosed = open.length ? lock.roots.filter(r => !isMain(r)).map(r => r.gitdir) : []
  const run = `bash -c ${sq(command)}`
  if (sandbox === 'sandbox-exec') {
    const list = (paths: string[]) => paths.map(p => `(subpath ${sb(p)})`).join(' ')
    const profile =
      `(version 1)(allow default)(deny file-write* ${list(denied)})` +
      (open.length ? `(allow file-write* ${list(open)})` : '') +
      (reclosed.length ? `(deny file-write* ${list(reclosed)})` : '')
    return `GIT_OPTIONAL_LOCKS=0 /usr/bin/sandbox-exec -p ${sq(profile)} ${run}`
  }
  const binds = [
    ...denied.map(p => `--ro-bind-try ${sq(p)} ${sq(p)}`),
    ...open.map(p => `--bind-try ${sq(p)} ${sq(p)}`),
    ...reclosed.map(p => `--ro-bind-try ${sq(p)} ${sq(p)}`),
  ]
  return `GIT_OPTIONAL_LOCKS=0 bwrap --dev-bind / / ${binds.join(' ')} ${run}`
}

const READERS = new Set([
  'ls', 'cat', 'head', 'tail', 'wc', 'grep', 'rg', 'stat', 'pwd', 'echo', 'cut', 'tr', 'jq', 'diff', 'which',
])
const GIT_READERS = new Set(['status', 'diff', 'log', 'show', 'blame', 'ls-files', 'rev-parse', 'grep'])

/** With no sandbox available: only plain pipelines of commands known to read. */
export function isReadOnly(command: string): boolean {
  if (/[;&<>`$(){}\n\\]/.test(command)) return false
  // Options that write or run something, however quoted; git accepts shortened long names.
  const bare = command.replace(/['"]/g, '')
  if (/(^|\s)(--(o(?!neline(\s|$))|pre|ext|textc|hostname)|-[a-zA-Z]*[oO])/.test(bare)) return false
  return command.split('|').every(part => {
    const [name, sub] = part.trim().split(/\s+/)
    if (name === 'git') return sub !== undefined && GIT_READERS.has(sub)
    return name !== undefined && READERS.has(name)
  })
}

/** Every absolute path found anywhere in a tool's arguments. */
export function pathsIn(value: unknown): string[] {
  if (typeof value === 'string') return value.startsWith('/') ? [value] : []
  if (Array.isArray(value)) return value.flatMap(pathsIn)
  if (value && typeof value === 'object') return Object.values(value).flatMap(pathsIn)
  return []
}

export const LOCKED =
  'The user is reviewing this code, so it is read-only for you until they end their turn. ' +
  'Do not look for another way to write. Put the change in your review plan instead. ' +
  'The user can unlock with :ClaudeReviewDone or :ClaudeReviewClose in Neovim, or /unlock-review here.'
