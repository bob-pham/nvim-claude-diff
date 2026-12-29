import type { EngineInterface, Register } from 'claude-code'
import {
  BRIEF, LOCKED, clean, commentText, execMarker, execText, fold, isInside, isReadOnly, isRelated, location, lockedDirs, parseLog, pathsIn, wrapCommand,
} from './core'
import type { ClaudeEvent, Lock, Meta, Root, Sandbox, State, UserEvent } from './core'

const TOOL = 'mcp__nvim-review__review'
const DEBOUNCE_MS = 1500
const ID = /^[a-z0-9-]+$/

type Dollar = EngineInterface
type Me = { pid: number; dir: string; cwd: string; plan?: string }

const message = (err: unknown) => (err instanceof Error ? err.message : String(err))

let me: Me | undefined
let sandbox: Sandbox | undefined
let isSending = false
let background = 0 // shell tasks still running when the last turn ended
const waiting = new Set<string>() // reviews to attach once the running turn ends
const scheduled = new Set<string>()
const briefed = new Set<string>() // `session:review` pairs that have had the instructions
const wrapped = new Map<string, string>() // sandboxed command -> the one Claude wrote

// ---- files --------------------------------------------------------------

async function stateDir($: Dollar): Promise<string> {
  const own = await $.env.get('CLAUDE_REVIEW_STATE')
  if (own) return own
  const xdg = await $.env.get('XDG_STATE_HOME')
  return `${xdg || `${await $.env.get('HOME')}/.local/state`}/claude-review`
}

async function real($: Dollar, path: string): Promise<string | undefined> {
  const stat = await $.fs.stat(path, { resolve: true }).catch(() => undefined)
  if (stat) return stat.realPath
  const cut = path.lastIndexOf('/')
  if (cut < 0) return undefined
  const name = path.slice(cut + 1)
  if (name === '' || name === '.' || name === '..') return undefined
  const parent = cut === 0 ? '/' : await real($, path.slice(0, cut))
  return parent === undefined ? undefined : `${parent.replace(/\/$/, '')}/${name}`
}

async function identify($: Dollar): Promise<Me> {
  if (me) return me
  const env = await $.process.hookEnv()
  const cwd = await $.session.cwd()
  me = { pid: Number(env.CLAUDE_PID), dir: await stateDir($), cwd: (await real($, cwd)) ?? cwd }
  return me
}

const readText = ($: Dollar, path: string) => $.fs.read(path).catch(() => '')

async function append($: Dollar, id: string, ...events: ClaudeEvent[]) {
  const { dir } = await identify($)
  const stdin = events.map(ev => `${JSON.stringify(ev)}\n`).join('')
  const { exitCode, stderr } = await $.process.run(['tee', '-a', `${dir}/reviews/${id}/claude.jsonl`], { stdin })
  if (exitCode !== 0) throw new Error(`could not save to the review: ${stderr}`)
}

async function load($: Dollar, id: string): Promise<{ meta: Meta; state: State } | undefined> {
  if (!ID.test(id)) return undefined
  const base = `${(await identify($)).dir}/reviews/${id}`
  const meta = await readText($, `${base}/meta.json`)
  if (meta === '') return undefined
  const [user, claude] = await Promise.all([
    readText($, `${base}/user.jsonl`),
    readText($, `${base}/claude.jsonl`),
  ])
  return { meta: JSON.parse(meta) as Meta, state: fold(parseLog<UserEvent>(user), parseLog<ClaudeEvent>(claude)) }
}

async function activeIds($: Dollar): Promise<string[]> {
  const dir = `${(await identify($)).dir}/active`
  if (!(await $.fs.exists(dir))) return []
  return (await $.fs.list(dir)).map(entry => entry.name).filter(name => ID.test(name))
}

async function active($: Dollar) {
  const all = await Promise.all((await activeIds($)).map(id => load($, id)))
  return all.filter(r => r !== undefined).filter(r => !r.state.closed)
}

const mine = async ($: Dollar) => {
  const { pid } = await identify($)
  return (await active($)).filter(r => r.state.attached?.pid === pid)
}

async function writeSession($: Dollar) {
  const self = await identify($)
  const now = await $.session.cwd()
  self.cwd = (await real($, now)) ?? now
  const { pid, dir, cwd, plan } = self
  const session = await $.session.id()
  await $.fs.write(`${dir}/sessions/${pid}.json`, JSON.stringify({ pid, session, cwd, plan }))
}

async function showStatus($: Dollar) {
  const { cwd } = await identify($)
  const here = (await active($)).find(r => r.meta.roots.some(root => isRelated(cwd, root.path)) && r.state.attached)
  if (!here) $.ui.status(undefined)
  else $.ui.status(here.state.locked ? 'review: your turn, edits locked' : 'review: Claude is applying changes')
}

// ---- delivery -----------------------------------------------------------

const isIdle = async ($: Dollar) => (await $.session.info()).state?.status === 'idle'

async function attach($: Dollar, id: string) {
  waiting.delete(id)
  const { pid, cwd } = await identify($)
  await append($, id, { e: 'attached', pid, cwd, session: await $.session.id(), background })
  await showStatus($)
}

async function begin($: Dollar, id: string, isNow: boolean) {
  if (!isNow && !(await isIdle($))) {
    waiting.add(id)
    return
  }
  await attach($, id)
  await deliver($, id)
}

async function deliver($: Dollar, id: string) {
  const review = await load($, id)
  const { pid, cwd } = await identify($)
  if (!review || review.state.closed || review.state.attached?.pid !== pid || isSending) return
  const { state } = review
  if (state.turn === 'claude' && state.executing) return
  if (state.turn === 'user' && state.pending.length === 0) return
  // A submitted prompt is fixed now but waits for the session to be idle, so a comment saved or deleted
  // in the meantime would be left out. Build it only once it can go straight in.
  if (!(await isIdle($))) return schedule($, id)
  isSending = true
  try {
    const key = `${await $.session.id()}:${id}`
    const body =
      state.turn === 'claude' ? execText(id, state, cwd) : `${commentText(state, cwd)}\n(Their turn: do not edit.)`
    const text = briefed.has(key) ? body : `${BRIEF}\n\n${body}`
    const sent = await $.prompt.submit({ text, asUser: true })
    // Refused, for example after Esc: it stays pending, and `turn.complete` tries again.
    if (sent.drop !== undefined) return
    briefed.add(key)
    if (state.pending.length) await append($, id, { e: 'ack', ids: state.pending.map(m => m.id) })
  } finally {
    isSending = false
  }
  // Something may have arrived while the prompt was being sent.
  schedule($, id)
}

function schedule($: Dollar, id: string, delay = DEBOUNCE_MS) {
  if (scheduled.has(id)) return
  scheduled.add(id)
  $.clock.after(delay, async () => {
    scheduled.delete(id)
    await deliver($, id).catch(err => $.ui.log(`delivery failed: ${message(err)}`))
  })
}

async function ring($: Dollar, line: string) {
  const bell = JSON.parse(line) as { type: string; review: string; now?: boolean }
  if (!ID.test(bell.review)) return
  if (bell.type === 'start') await begin($, bell.review, bell.now === true)
  else if (bell.type === 'end') schedule($, bell.review, 0)
  else schedule($, bell.review)
  await showStatus($)
}

async function listen($: Dollar) {
  const { dir, pid } = await identify($)
  const inbox = `${dir}/sessions/${pid}.inbox`
  await $.fs.write(inbox, '')
  let rest = ''
  for await (const piece of $.process.spawn({ argv: ['tail', '-n', '+1', '-F', inbox] })) {
    if (piece.stream !== 'stdout') continue
    const lines = (rest + piece.text).split('\n')
    rest = lines.pop() ?? ''
    for (const line of lines)
      if (line) void ring($, line).catch(err => $.ui.log(`review request failed: ${message(err)}`))
  }
}

// ---- starting a review from Claude ---------------------------------------

async function git($: Dollar, cwd: string, ...args: string[]) {
  const { exitCode, stdout } = await $.process.run(['git', '-C', cwd, ...args])
  return exitCode === 0 ? stdout.trim() : undefined
}

async function findRoots($: Dollar, cwd: string): Promise<Root[]> {
  const top = await git($, cwd, 'rev-parse', '--show-toplevel')
  const tops = top ? [top] : []
  if (!top)
    for (const entry of await $.fs.list(cwd))
      if (await $.fs.exists(`${cwd}/${entry.name}/.git`)) tops.push(`${cwd}/${entry.name}`)
  const roots: Root[] = []
  for (const path of tops) {
    const gitdir = await git($, path, 'rev-parse', '--absolute-git-dir')
    const at = await real($, path)
    const common = await git($, path, 'rev-parse', '--path-format=absolute', '--git-common-dir')
    if (gitdir && common && at)
      roots.push({ path: at, gitdir: (await real($, gitdir)) ?? gitdir, common: (await real($, common)) ?? common })
  }
  return roots
}

async function openInNvim($: Dollar, id: string): Promise<boolean> {
  const { dir, cwd } = await identify($)
  if (!(await $.fs.exists(`${dir}/nvim`))) return false
  for (const entry of await $.fs.list(`${dir}/nvim`)) {
    try {
      const nvim = JSON.parse(await $.fs.read(`${dir}/nvim/${entry.name}`)) as { server: string; cwd: string }
      if (!isRelated(cwd, nvim.cwd)) continue
      const expr = `v:lua.require'claude-review'.remote_open('${id}')`
      const ran = await $.process.run(['nvim', '--server', nvim.server, '--remote-expr', expr], { timeoutMs: 3000 })
      if (ran.exitCode === 0) return true
      await $.fs.remove(`${dir}/nvim/${entry.name}`)
    } catch {
      // That Neovim is gone; try the next one.
    }
  }
  return false
}

async function startHere($: Dollar, base: string): Promise<string> {
  const { dir, cwd } = await identify($)
  const roots = await findRoots($, cwd)
  if (roots.length === 0) return 'There is no git repository here to review.'
  const existing = (await active($)).find(r => r.meta.roots.some(a => roots.some(b => a.path === b.path)))
  const id = existing?.meta.id ?? `r${Date.now().toString(36)}`
  if (!existing) {
    const meta: Meta = { id, roots, base: base || 'HEAD', created: Math.floor(Date.now() / 1000) }
    await $.fs.write(`${dir}/reviews/${id}/meta.json`, JSON.stringify(meta))
    await $.fs.write(`${dir}/active/${id}`, '')
  }
  await attach($, id)
  schedule($, id)
  return (await openInNvim($, id))
    ? `Review ${id} is open in Neovim. It is the user's turn; edits are locked.`
    : `Review ${id} is ready and edits are locked. Tell the user to run :ClaudeReview in Neovim, in this project.`
}

// ---- handing over from Claude ----------------------------------------------

// The same commit lua/claude-review/git.lua records, without touching the index, stash or branches.
// `cp -p` keeps the index's time, or git would trust file times it should check.
const SNAPSHOT = `set -e
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
real=$(git rev-parse --path-format=absolute --git-path index)
[ ! -f "$real" ] || cp -p "$real" "$dir/index"
export GIT_INDEX_FILE="$dir/index"
export GIT_AUTHOR_NAME=claude-review GIT_AUTHOR_EMAIL=claude-review@localhost
export GIT_COMMITTER_NAME=claude-review GIT_COMMITTER_EMAIL=claude-review@localhost
git add -A
sha=$(git commit-tree "$(git write-tree)" -m 'claude-review snapshot')
git update-ref "refs/claude-review/$1" "$sha"
echo "$sha"`

async function handOver($: Dollar): Promise<string> {
  const review = (await mine($))[0]
  if (!review) return 'No review is attached to this session.'
  const { meta, state } = review
  if (state.turn === 'claude') return "It is already Claude's turn."
  const { dir } = await identify($)
  const file = `${dir}/reviews/${meta.id}/snapshots.json`
  const snapshots = JSON.parse((await readText($, file)) || '{}') as Record<string, string>
  for (const root of meta.roots) {
    const ran = await $.process.run(['bash', '-c', SNAPSHOT, 'snapshot', meta.id], { cwd: root.path })
    if (ran.exitCode === 0) snapshots[root.path] = ran.stdout.trim()
    else delete snapshots[root.path]
  }
  await $.fs.write(file, JSON.stringify(snapshots))
  await append($, meta.id, { e: 'end', n: state.round + 1 })
  schedule($, meta.id, 0)
  await showStatus($)
  return "Claude's turn. Anything not saved in Neovim is not included."
}

// ---- the lock ---------------------------------------------------------------

async function currentLock($: Dollar): Promise<Lock | undefined> {
  const locked = (await active($)).filter(r => r.state.locked)
  if (locked.length === 0) return undefined
  const { dir, cwd } = await identify($)
  return { roots: locked.flatMap(r => r.meta.roots), stateDir: (await real($, dir)) ?? dir, cwd }
}

async function pickSandbox($: Dollar): Promise<Sandbox> {
  // One sandbox cannot start inside another, so with Claude's own turned on use the read-only list.
  const own = (await $.settings.read({ key: 'sandbox' })) as { enabled?: boolean } | undefined
  if (own?.enabled) return 'none'
  if (sandbox) return sandbox
  const works = async (...argv: string[]) => {
    const ran = await $.process.run(argv).catch(() => undefined)
    return ran?.exitCode === 0
  }
  if (await works('/usr/bin/sandbox-exec', '-p', '(version 1)(allow default)', '/usr/bin/true')) sandbox = 'sandbox-exec'
  else if (await works('bwrap', '--dev-bind', '/', '/', 'true')) sandbox = 'bwrap'
  else sandbox = 'none'
  return sandbox
}

async function touchesLock($: Dollar, paths: string[], lock: Lock) {
  const closed = lockedDirs(lock)
  for (const path of paths) {
    const at = await real($, path)
    if (at === undefined || closed.some(dir => isInside(at, dir))) return true
  }
  return false
}

// ---- hooks ------------------------------------------------------------------

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    if (!e.isInteractive) return started
    await $.tool.register({
      name: 'review',
      description:
        'Code review in Neovim. "reply": post to threads. "status": list them. "start": begin a review.',
      inputSchema: {
        type: 'object',
        properties: {
          action: { type: 'string', enum: ['start', 'reply', 'status'] },
          replies: {
            type: 'array',
            items: {
              type: 'object',
              properties: {
                thread: { type: 'string' },
                body: { type: 'string' },
                done: { type: 'boolean', description: 'Nothing left for you on this thread' },
              },
              required: ['thread', 'body'],
            },
          },
          base: { type: 'string', description: 'For start; default HEAD' },
        },
        required: ['action'],
      },
      // Listed up front, so the first reply does not cost a ToolSearch round trip.
      isDeferred: false,
    })
    await $.command.register({ name: 'unlock-review', description: 'End the Neovim review here and let Claude edit' })
    await $.command.register({ name: 'review-done', description: "End your review turn and start Claude's" })
    await writeSession($)
    await showStatus($)
    void listen($).catch(err => $.ui.log(`cannot hear Neovim: ${message(err)}`))
    return started
  })

  on('session.end', async ($, e, next) => {
    const { dir, pid } = await identify($)
    if (e.reason !== 'clear') {
      await $.fs.remove(`${dir}/sessions/${pid}.json`).catch(() => undefined)
      await $.fs.remove(`${dir}/sessions/${pid}.inbox`).catch(() => undefined)
    }
    return next(e)
  })

  on('turn.start', async ($, e, next) => {
    if (e.agentId === undefined) {
      await writeSession($) // /clear changes the session's id
      for (const { meta, state } of await mine($))
        if (state.turn === 'claude' && !state.executing && e.text.includes(execMarker(meta.id, state.round)))
          await append($, meta.id, { e: 'exec', n: state.round })
      await showStatus($)
    }
    return next(e)
  })

  on('turn.complete', async ($, e, next) => {
    const done = await next(e)
    if (e.agentId !== undefined) return done
    if (!e.isAborted && e.reason === 'answer') {
      const isBusy = (await $.agent.list()).some(agent => agent.status === 'running')
      for (const { meta, state } of await mine($))
        if (state.executing && !isBusy)
          await append($, meta.id, { e: 'finish', n: state.round, summary: e.answer.slice(0, 2000) })
    }
    for (const id of [...waiting]) $.clock.after(0, () => begin($, id, true))
    for (const { meta } of await mine($)) schedule($, meta.id)
    await showStatus($)
    return done
  })

  on('classic.Stop', ($, e, next) => {
    background = (e.background_tasks ?? []).filter(task => task.type === 'shell').length
    return next(e)
  })

  on('command.run', { command: 'unlock-review' }, async $ => {
    const { cwd, dir } = await identify($)
    const here = (await active($)).filter(r => r.meta.roots.some(root => isRelated(cwd, root.path)))
    for (const { meta } of here) {
      // The one place this side writes the user's log: they typed the command.
      const log = `${dir}/reviews/${meta.id}/user.jsonl`
      await $.process.run(['tee', '-a', log], { stdin: `${JSON.stringify({ e: 'close' })}\n` })
      await $.fs.remove(`${dir}/active/${meta.id}`).catch(() => undefined)
      for (const root of meta.roots) await git($, root.path, 'update-ref', '-d', `refs/claude-review/${meta.id}`)
    }
    await showStatus($)
    return { text: here.length ? 'Review closed. Claude can edit again.' : 'No review is open here.' }
  })

  on('command.run', { command: 'review-done' }, async $ => ({ text: await handOver($) }))

  on('tool.call', { tool: TOOL }, async ($, e) => {
    const input = e as unknown as {
      action: string; replies?: { thread?: string; body?: string; done?: boolean }[]; base?: string
    }
    if (input.action === 'start') return { result: await startHere($, input.base ?? '') }
    const review = (await mine($))[0]
    if (!review) return { deny: 'No review is attached to this session.' }
    const { meta, state } = review
    const { cwd } = await identify($)
    switch (input.action) {
      case 'reply': {
        const events: ClaudeEvent[] = []
        for (const { thread = '', body = '', done } of input.replies ?? []) {
          if (state.deleted.some(d => d.thread.id === thread))
            return { deny: `Nothing posted: the user deleted ${thread}. Do not implement it.` }
          if (!state.threads.has(thread)) return { deny: `Nothing posted: no thread ${thread}.` }
          if (clean(body) === '') return { deny: `Nothing posted: the reply to ${thread} has no body.` }
          events.push({ e: 'reply', thread, body: clean(body), ...(done ? { done: true } : {}) })
        }
        if (events.length === 0) return { deny: 'Nothing posted: no replies.' }
        // One at a time: the engine does not load a module that spreads into a call taking `$`.
        for (const event of events) await append($, meta.id, event)
        return { result: 'Posted.' }
      }
      case 'status': {
        const lines = [...state.threads.values()].map(t => {
          const said = t.messages.map(m => `${m.by}: ${m.body}`).join(' | ')
          return `[${t.id}] ${location(t, cwd)}${t.resolved ? ' (resolved)' : ''} ${said}`
        })
        return { result: [`${state.turn}'s turn`, ...lines].join('\n') }
      }
      default:
        return { deny: `Unknown action ${input.action}.` }
    }
  })

  on('tool.call', { tool: /^(Edit|Write|NotebookEdit)$/ }, async ($, e, next) => {
    const lock = await currentLock($)
    if (!lock) return next(e)
    const input = e as unknown as { file_path?: string; notebook_path?: string }
    const path = input.file_path ?? input.notebook_path
    if (path === undefined || (await touchesLock($, [path], lock))) return { deny: LOCKED }
    return next(e)
  }).catch(($, e, next) => (next.called ? next(e) : { deny: `The review lock could not be checked. ${LOCKED}` }))

  on('tool.call', { tool: /^(Bash|Monitor|PowerShell)$/ }, async ($, e, next) => {
    const lock = await currentLock($)
    const { command } = e as unknown as { command?: string }
    if (!lock || command === undefined) return next(e)
    const kind = await pickSandbox($)
    if (kind === 'none' || (e.tool as string) === 'PowerShell')
      return isReadOnly(command)
        ? next(e)
        : { deny: `${LOCKED} No sandbox is available, so only simple read-only commands run during a review.` }
    const wrap = wrapCommand(command, lock, kind)
    wrapped.set(wrap, command)
    try {
      return await next({ ...e, command: wrap } as typeof e)
    } finally {
      wrapped.delete(wrap)
    }
  }).catch(($, e, next) => (next.called ? next(e) : { deny: `The review lock could not be checked. ${LOCKED}` }))

  // Permission rules are written for the command Claude asked for, not the sandboxed form.
  on('tool.check', { tool: /^(Bash|Monitor)$/ }, async ($, e, next) => {
    const input = e.input as { command?: string }
    const command = input.command === undefined ? undefined : wrapped.get(input.command)
    if (command === undefined) return next(e)
    const { decision, reason } = await $.tool.check({ tool: e.tool, input: { ...input, command } })
    // An ask made here would always go to the person; the engine's own ask follows the session's mode.
    if (decision === 'ask') return next(e)
    return reason === undefined ? { decision } : { decision, reason }
  }).catch(() => ({ decision: 'deny' as const }))

  on('tool.call', { tool: /^mcp__/ }, async ($, e, next) => {
    if (e.tool === TOOL) return next(e)
    const paths = pathsIn(e)
    if (paths.length === 0) return next(e)
    const lock = await currentLock($)
    return lock && (await touchesLock($, paths, lock)) ? { deny: LOCKED } : next(e)
  }).catch(($, e, next) => (next.called ? next(e) : { deny: `The review lock could not be checked. ${LOCKED}` }))

  // Remember the plan so Neovim can show it beside the first diff.
  on('tool.call', { tool: 'ExitPlanMode' }, async ($, e, next) => {
    const { planFilePath } = e as unknown as { planFilePath?: string }
    const self = await identify($)
    if (planFilePath) {
      self.plan = planFilePath
      await writeSession($)
    }
    return next(e)
  })
}
