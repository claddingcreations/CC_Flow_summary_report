// Tests for supabase/functions/appsheet-proxy/index.ts
// Run with:  node --test supabase/tests/appsheet-proxy.test.ts
// Uses a fake AppSheet and a fake Supabase - nothing real is called.

import { test, beforeEach } from 'node:test'
import assert from 'node:assert/strict'
import { handle, clearCallerCache, ALLOWED } from '../functions/appsheet-proxy/index.ts'

const SB = 'https://project.supabase.co'
const ANON = 'eyJanon.public.key'
const SERVICE = 'eyJservice.role.key'
const APPSHEET_KEY = 'V2-TESTK-EYAAA-BBBBB-CCCCC-DDDDD-EEEEE-FFFFF-GGGGG'

const USERS: Record<string, { email: string; banned_until?: string }> = {
  'tok-staff': { email: 'Chris@CladdingCreations.com.au' },
  'tok-external': { email: 'sub@gmail.com' },
  'tok-outsider': { email: 'stranger@gmail.com' },
  'tok-banned': { email: 'old@claddingcreations.com.au', banned_until: '2999-01-01T00:00:00Z' },
}
const ALLOWLIST = new Set(['sub@gmail.com'])

let mode = 'flexible'
let appsheetCalls: { url: string; key: string | null; body: unknown }[] = []
let appsheetStatus = 200
let authCalls = 0

function env(extra: Record<string, string> = {}) {
  const values: Record<string, string> = {
    APPSHEET_APP_ID: 'app-123',
    APPSHEET_ACCESS_KEY: APPSHEET_KEY,
    SUPABASE_URL: SB,
    SUPABASE_ANON_KEY: ANON,
    SUPABASE_SERVICE_ROLE_KEY: SERVICE,
    ...extra,
  }
  return { get: (n: string) => values[n] }
}

const fakeFetch = async (input: string, init: RequestInit = {}): Promise<Response> => {
  const headers = new Headers(init.headers)
  if (input.startsWith('https://www.appsheet.com/')) {
    appsheetCalls.push({ url: input, key: headers.get('ApplicationAccessKey'), body: JSON.parse(String(init.body)) })
    return new Response(JSON.stringify({ Rows: [{ ok: true }] }), {
      status: appsheetStatus,
      headers: { 'Content-Type': 'application/json' },
    })
  }
  if (input === `${SB}/auth/v1/user`) {
    authCalls++
    assert.equal(headers.get('apikey'), ANON)
    const token = (headers.get('Authorization') ?? '').replace('Bearer ', '')
    const user = USERS[token]
    return user ? Response.json(user) : new Response('{"msg":"invalid JWT"}', { status: 401 })
  }
  if (input.startsWith(`${SB}/rest/v1/signup_access_settings`)) {
    assert.equal(headers.get('Authorization'), `Bearer ${SERVICE}`)
    return Response.json([{ allowed_domain: 'claddingcreations.com.au', mode }])
  }
  if (input.startsWith(`${SB}/rest/v1/allowed_emails`)) {
    const email = decodeURIComponent(new URL(input).searchParams.get('email')!.replace(/^eq\./, ''))
    return Response.json(ALLOWLIST.has(email) ? [{ email }] : [])
  }
  throw new Error(`unexpected fetch ${input}`)
}

function call(payload: unknown, opts: { token?: string; origin?: string; method?: string; env?: ReturnType<typeof env> } = {}) {
  const headers: Record<string, string> = { 'Content-Type': 'application/json', Origin: opts.origin ?? 'https://claddingcreations.github.io' }
  if (opts.token) headers.Authorization = `Bearer ${opts.token}`
  const req = new Request(`${SB}/functions/v1/appsheet-proxy`, {
    method: opts.method ?? 'POST',
    headers,
    body: opts.method === 'OPTIONS' || opts.method === 'GET' ? undefined : JSON.stringify(payload),
  })
  return handle(req, opts.env ?? env(), fakeFetch)
}

const find = (table: string, props: Record<string, unknown> = {}) => ({
  table,
  body: { Action: 'Find', Properties: { Locale: 'en-AU', Location: '-28.0167, 153.4000', Timezone: 'E. Australia Standard Time', ...props }, Rows: [] },
})
const delivered = (rows: Record<string, unknown>[], props: Record<string, unknown> = {}) => ({
  table: 'Orders cut',
  body: { Action: 'Delivered', Properties: { Locale: 'en-US', Location: '-28.0167, 153.4000', Timezone: 'E. Australia Standard Time', ...props }, Rows: rows },
})

beforeEach(() => {
  appsheetCalls = []
  appsheetStatus = 200
  authCalls = 0
  mode = 'flexible'
  clearCallerCache()
})

test('browser pre-check (OPTIONS) answers with CORS for the live site', async () => {
  const res = await call(null, { method: 'OPTIONS' })
  assert.equal(res.status, 200)
  assert.equal(res.headers.get('Access-Control-Allow-Origin'), 'https://claddingcreations.github.io')
  assert.match(res.headers.get('Access-Control-Allow-Headers')!, /authorization/)
})

test('unknown website origin is not echoed back', async () => {
  const res = await call(null, { method: 'OPTIONS', origin: 'https://evil.example' })
  assert.equal(res.headers.get('Access-Control-Allow-Origin'), 'https://claddingcreations.github.io')
})

test('GET is refused', async () => {
  const res = await call(null, { method: 'GET' })
  assert.equal(res.status, 405)
})

test('signed out: reading Projects is refused, AppSheet never called', async () => {
  const res = await call(find('Projects'))
  assert.equal(res.status, 401)
  assert.equal(appsheetCalls.length, 0)
})

test('signed out with the public key: reading Projects is refused', async () => {
  const res = await call(find('Projects'), { token: ANON })
  assert.equal(res.status, 401)
  assert.equal(appsheetCalls.length, 0)
})

test('signed out: QR page "Delivered" on one order goes through with the server key', async () => {
  const res = await call(delivered([{ 'Order ID': 'CC-1234' }]), { token: ANON })
  assert.equal(res.status, 200)
  assert.deepEqual(await res.json(), { Rows: [{ ok: true }] })
  assert.equal(appsheetCalls.length, 1)
  assert.equal(appsheetCalls[0].key, APPSHEET_KEY)
  assert.equal(appsheetCalls[0].url, 'https://www.appsheet.com/api/v2/apps/app-123/tables/Orders%20cut/Action')
  assert.deepEqual((appsheetCalls[0].body as { Rows: unknown }).Rows, [{ 'Order ID': 'CC-1234' }])
})

test('signed out: "Delivered" with an extra column is refused', async () => {
  const res = await call(delivered([{ 'Order ID': 'CC-1', Status: 'Hacked' }]))
  assert.equal(res.status, 401)
  assert.equal(appsheetCalls.length, 0)
})

test('signed out: "Delivered" on two orders at once is refused', async () => {
  const res = await call(delivered([{ 'Order ID': 'A' }, { 'Order ID': 'B' }]))
  assert.equal(res.status, 401)
})

test('signed out: "Delivered" with a Selector is refused', async () => {
  const res = await call(delivered([{ 'Order ID': 'A' }], { Selector: 'Filter(Orders cut, TRUE)' }))
  assert.equal(res.status, 401)
})

test('expired session on the QR page still lets "Delivered" through as signed out', async () => {
  const res = await call(delivered([{ 'Order ID': 'CC-9' }]), { token: 'tok-expired' })
  assert.equal(res.status, 200)
  assert.equal(appsheetCalls.length, 1)
})

test('expired session elsewhere asks the person to sign in again', async () => {
  const res = await call(find('Projects'), { token: 'tok-expired' })
  assert.equal(res.status, 401)
  assert.match((await res.json()).error, /Sign in again/)
})

test('staff: reading Projects with a Selector is passed through unchanged', async () => {
  const payload = find('Projects', { Selector: 'Filter(Projects, [Status]="Active")' })
  const res = await call(payload, { token: 'tok-staff' })
  assert.equal(res.status, 200)
  assert.equal(appsheetCalls[0].key, APPSHEET_KEY)
  assert.deepEqual(appsheetCalls[0].body, payload.body)
})

test('staff: every table + action the website uses is allowed', async () => {
  for (const [action, tables] of Object.entries(ALLOWED)) {
    for (const table of tables) {
      const rows = action === 'Find' ? [] : [{ 'Order ID': 'X' }]
      const res = await call({ table, body: { Action: action, Properties: {}, Rows: rows } }, { token: 'tok-staff' })
      assert.equal(res.status, 200, `${action} on ${table}`)
    }
  }
  assert.equal(authCalls, 1, 'sign-in is checked once and then remembered for a minute')
})

test('staff: Delete is refused everywhere', async () => {
  const res = await call({ table: 'Panels', body: { Action: 'Delete', Rows: [{ Name: 'P1' }] } }, { token: 'tok-staff' })
  assert.equal(res.status, 403)
  assert.equal(appsheetCalls.length, 0)
})

test('staff: a table the website does not use is refused', async () => {
  const res = await call(find('Users'), { token: 'tok-staff' })
  assert.equal(res.status, 403)
})

test('staff: Edit on Panels (not used by the website) is refused', async () => {
  const res = await call({ table: 'Panels', body: { Action: 'Edit', Rows: [{ Name: 'P1' }] } }, { token: 'tok-staff' })
  assert.equal(res.status, 403)
})

test('staff: RunAsUserEmail (acting as another user) is refused', async () => {
  const res = await call(find('Projects', { RunAsUserEmail: 'boss@claddingcreations.com.au' }), { token: 'tok-staff' })
  assert.equal(res.status, 403)
  assert.equal(appsheetCalls.length, 0)
})

test('approved outside email (allowed_emails) is let in', async () => {
  const res = await call(find('Projects'), { token: 'tok-external' })
  assert.equal(res.status, 200)
})

test('signed in but not company email and not on the list: refused', async () => {
  const res = await call(find('Projects'), { token: 'tok-outsider' })
  assert.equal(res.status, 403)
  assert.equal(appsheetCalls.length, 0)
})

test('account with access switched off (banned) is refused', async () => {
  const res = await call(find('Projects'), { token: 'tok-banned' })
  assert.equal(res.status, 403)
})

test('strict mode: company email must also be on the list', async () => {
  mode = 'strict'
  const res = await call(find('Projects'), { token: 'tok-staff' })
  assert.equal(res.status, 403)
})

test('AppSheet error status is passed back to the website', async () => {
  appsheetStatus = 500
  const res = await call(find('Projects'), { token: 'tok-staff' })
  assert.equal(res.status, 500)
})

test('missing AppSheet secrets gives a clear setup error', async () => {
  const res = await call(find('Projects'), { token: 'tok-staff', env: env({ APPSHEET_ACCESS_KEY: '' }) })
  assert.equal(res.status, 500)
  assert.match((await res.json()).error, /APPSHEET_ACCESS_KEY/)
})

test('bad JSON and missing fields are refused', async () => {
  const req = new Request(`${SB}/functions/v1/appsheet-proxy`, { method: 'POST', body: 'not json' })
  assert.equal((await handle(req, env(), fakeFetch)).status, 400)
  assert.equal((await call({ body: { Action: 'Find' } }, { token: 'tok-staff' })).status, 400)
  assert.equal((await call({ table: 'Projects' }, { token: 'tok-staff' })).status, 400)
})

test('ALLOWED_ORIGINS secret replaces the default list', async () => {
  const res = await call(null, { method: 'OPTIONS', origin: 'https://flow.example.com.au', env: env({ ALLOWED_ORIGINS: 'https://flow.example.com.au/' }) })
  assert.equal(res.headers.get('Access-Control-Allow-Origin'), 'https://flow.example.com.au')
})
