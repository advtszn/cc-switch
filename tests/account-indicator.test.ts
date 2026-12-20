import { expect, test } from 'claude-code/testing'

const INDEX = 'personal\tA\ta@example.com\nwork\tB\tb@example.com\n'
const MODE = { plugin: 'cc-switch', surface: 'terminal', component: 'SessionMode' } as const

function engine(on: any, accountId: string | undefined, email?: string, recorded?: string) {
  on('session.start', (_: unknown, e: { cwd: string }) => ({ cwd: e.cwd }))
  on('clock.every', () => new Promise(() => {})) // the first period never ends
  on('ui.render', { component: 'SessionMode' }, (_: unknown, e: any) => {
    seen = e.props.modes
    return { type: 'Text', props: {}, children: [] }
  })
  on('session.identity', () => ({ value: { kind: 'claude.ai', accountId, email } }))
  on('process.run', () => ({
    value: { exitCode: 0, stdout: '/home/.claude.json\n/cfg/cc-switch/index', stderr: '' },
  }))
  on('fs.read', (_: unknown, e: { path: string }) => {
    if (e.path === '/cfg/cc-switch/index') return { value: INDEX }
    if (e.path === '/home/.claude.json' && recorded)
      return { value: JSON.stringify({ oauthAccount: { accountUuid: recorded, emailAddress: 'r@example.com' } }) }
    throw new Error('ENOENT')
  })
}

// The test's own ui.render hook sits beneath the plugin, where Claude Code's footer is:
// it sees the modes the plugin hands on.
let seen: readonly string[] = []

async function modes($: any, _on: any) {
  seen = []
  const ui = await $.ui.mount({ ...MODE, props: { modes: ['focus'] } })
  await ui.unmount()
  return seen.join(' & ')
}

test('shows the saved name of the active account after the other modes', async ($, on) => {
  engine(on, 'B')
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  const text = await modes($, on)
  expect(text).toBe('focus & account: work')
})

test('falls back to the email for an unsaved account', async ($, on) => {
  engine(on, 'C', 'c@example.com')
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  expect(await modes($, on)).toContain('account: c@example.com')
})

test('adds nothing without a Claude login', async ($, on) => {
  engine(on, undefined)
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  expect(await modes($, on)).toBe('focus')
})

test('uses the login record when the account id is withheld', async ($, on) => {
  engine(on, undefined, undefined, 'A')
  await $.session.start({ cwd: '/w', surface: 'terminal', isInteractive: true })
  expect(await modes($, on)).toBe('focus & account: personal')
})
