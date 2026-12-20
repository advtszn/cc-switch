// Shows the account this session is signed in to, by its cc-switch name, at the right of
// the prompt footer (on the row that says "bypass permissions on").
import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register, Timer } from 'claude-code'

const account = atom({ plugin: 'cc-switch', key: 'account' } as const, null)

const REFRESH_MS = 15_000 // Claude Code re-reads the shared login every 30 s

let paths: { claudeJson: string; index: string } | null = null
let timer: Timer | null = null

async function homePaths($: EngineInterface): Promise<{ claudeJson: string; index: string }> {
  if (paths === null) {
    const { stdout } = await $.process.run([
      '/bin/sh', '-c',
      'printf "%s\\n%s" "$HOME/.claude.json" "${XDG_CONFIG_HOME:-$HOME/.config}/cc-switch/index"',
    ])
    const [claudeJson, index] = stdout.split('\n')
    paths = { claudeJson: claudeJson ?? '', index: index ?? '' }
  }
  return paths
}

// This session's account. Built-in privacy rules can keep the account id from a plugin,
// so fall back to the login record in ~/.claude.json, which cc-switch keeps current
// (one login is shared by every session, so it names this session's account too).
async function activeAccount($: EngineInterface): Promise<{ id?: string; email?: string }> {
  const { accountId, email } = await $.session.identity()
  if (accountId) return { id: accountId, email }
  try {
    const config = JSON.parse(await $.fs.read((await homePaths($)).claudeJson))
    const record = config?.oauthAccount
    if (record?.accountUuid) return { id: record.accountUuid, email: record.emailAddress ?? email }
  } catch {
    // unreadable: show nothing
  }
  return { email }
}

// The name cc-switch saved for this session's account; else its email; else null.
async function label($: EngineInterface): Promise<string | null> {
  const { id, email } = await activeAccount($)
  if (!id) return email ?? null
  try {
    const index = await $.fs.read((await homePaths($)).index)
    for (const line of index.split('\n')) {
      const [name, uuid] = line.split('\t')
      if (uuid === id && name) return name
    }
  } catch {
    // no accounts saved yet
  }
  return email ?? 'unsaved'
}

async function refresh($: EngineInterface): Promise<void> {
  const next = await label($).catch(() => null)
  if (next !== (await read($, account))) await update($, account, () => next)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await refresh($)
    timer?.cancel()
    timer = $.clock.every(REFRESH_MS, () => void refresh($))
    return started
  })

  on('ui.render', { component: 'SessionMode' }, async ($, e, next) => {
    const name = await read($, account)
    if (name === null) return next(e)
    return next({ ...e, props: { ...e.props, modes: [...e.props.modes, `account: ${name}`] } })
  })
}
