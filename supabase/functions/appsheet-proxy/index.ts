// CC Flow - AppSheet proxy (Supabase Edge Function "appsheet-proxy")
//
// Why this exists: the website used to send the AppSheet key from the browser,
// so the key was readable in the public site files. This function holds the
// key on the server instead. The website sends its AppSheet requests here,
// and this function checks who is asking and what they want before passing
// the request on to AppSheet.
//
// Rules:
//   - Signed-in staff (company email, or an active row in allowed_emails, the
//     same rule as the sign-up check) may run only the table + action pairs
//     the website already uses (ALLOWED below). Nothing can be deleted.
//   - Anyone, signed in or not, may run ONE thing: the "Delivered" action on
//     one order, by Order ID. That is what the docket QR code page does.
//   - Only these request properties pass through: Locale, Location, Timezone,
//     Selector. RunAsUserEmail and anything else are refused.
//
// "Verify JWT" can stay ON (the default) while the website uses Supabase's
// legacy anon key, because that key passes the check. This function checks
// callers itself either way. If the website moves to the new
// "sb_publishable_" keys, switch "Verify JWT" OFF for this function, or the
// signed-out docket QR page will be refused.
//
// Secrets this function needs (Edge Functions -> Secrets):
//   APPSHEET_APP_ID       the CC Flow 2026 app id
//   APPSHEET_ACCESS_KEY   an AppSheet application access key used ONLY here
//   ALLOWED_ORIGINS       optional, comma separated website addresses
// Supabase provides SUPABASE_URL, SUPABASE_ANON_KEY and
// SUPABASE_SERVICE_ROLE_KEY automatically.

const APPSHEET_BASE = 'https://www.appsheet.com/api/v2'

const DEFAULT_ORIGINS = [
  'https://claddingcreations.github.io',
  'http://localhost:5173',
  'http://localhost:4173',
]

// Table + action pairs the website uses (from dashboard/src/services/appsheetApi.ts).
export const ALLOWED: Record<string, readonly string[]> = {
  Find: [
    'projects_dashboard_summary_slice',
    'items_dashboard_summary_slice',
    'Projects',
    'Orders',
    'Items Request',
    'Items',
    'Sheets',
    'Sheets Inventory',
    'Supplier',
    'Delivery_Dockets',
    'People Allowance',
    'Documents',
    'Specifications',
  ],
  Add: ['Documents', 'Stages Order', 'Panels', 'Orders cut', 'Specifications', 'Sheets Inventory'],
  Edit: ['Documents', 'Orders cut', 'Specifications'],
  Delivered: ['Orders cut'],
}

const ALLOWED_PROPERTIES = new Set(['Locale', 'Location', 'Timezone', 'Selector'])
const ANON_PROPERTIES = new Set(['Locale', 'Location', 'Timezone'])

type EnvLike = { get(name: string): string | undefined }
type FetchLike = (input: string, init?: RequestInit) => Promise<Response>

type Caller =
  | { kind: 'staff'; email: string }
  | { kind: 'anonymous' }
  | { kind: 'invalid'; reason: string }
  | { kind: 'denied'; reason: string }

type Checked = {
  table: string
  action: string
  body: { Action: string; Properties: Record<string, unknown>; Rows: Record<string, unknown>[] }
  anonymousOk: boolean
}

// ---------- small helpers ----------

function allowedOrigins(env: EnvLike): string[] {
  const raw = env.get('ALLOWED_ORIGINS')
  if (!raw) return DEFAULT_ORIGINS
  return raw.split(',').map((s) => s.trim().replace(/\/+$/, '')).filter(Boolean)
}

function corsHeaders(origin: string, origins: string[]): Record<string, string> {
  return {
    'Access-Control-Allow-Origin': origins.includes(origin) ? origin : origins[0],
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Max-Age': '86400',
    Vary: 'Origin',
  }
}

function reply(status: number, message: string, cors: Record<string, string>): Response {
  return new Response(JSON.stringify({ error: message }), {
    status,
    headers: { ...cors, 'Content-Type': 'application/json' },
  })
}

function firstKey(jsonMap: string | undefined): string | undefined {
  // SUPABASE_PUBLISHABLE_KEYS / SUPABASE_SECRET_KEYS are JSON objects of name -> key.
  if (!jsonMap) return undefined
  try {
    const parsed = JSON.parse(jsonMap) as Record<string, string>
    return Object.values(parsed)[0]
  } catch {
    return undefined
  }
}

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
}

// ---------- request checks ----------

export function checkRequest(payload: unknown): Checked | { error: string; status: number } {
  if (!isPlainObject(payload)) return { error: 'Request must be a JSON object', status: 400 }
  const table = payload.table
  const body = payload.body
  if (typeof table !== 'string' || !table) return { error: 'Missing table', status: 400 }
  if (!isPlainObject(body)) return { error: 'Missing body', status: 400 }

  const action = body.Action
  if (typeof action !== 'string') return { error: 'Missing Action', status: 400 }
  const tables = ALLOWED[action]
  if (!tables) return { error: `Action not allowed: ${action}`, status: 403 }
  if (!tables.includes(table)) return { error: `Not allowed: ${action} on ${table}`, status: 403 }

  const props = body.Properties ?? {}
  if (!isPlainObject(props)) return { error: 'Properties must be an object', status: 400 }
  for (const key of Object.keys(props)) {
    if (!ALLOWED_PROPERTIES.has(key)) return { error: `Property not allowed: ${key}`, status: 403 }
  }

  const rows = body.Rows ?? []
  if (!Array.isArray(rows) || !rows.every(isPlainObject)) {
    return { error: 'Rows must be a list of objects', status: 400 }
  }

  // The one thing a signed-out visitor may do: mark ONE order delivered by its Order ID.
  const anonymousOk =
    action === 'Delivered' &&
    table === 'Orders cut' &&
    rows.length === 1 &&
    Object.keys(rows[0]).length === 1 &&
    typeof rows[0]['Order ID'] === 'string' &&
    (rows[0]['Order ID'] as string).trim().length > 0 &&
    (rows[0]['Order ID'] as string).length <= 64 &&
    Object.keys(props).every((k) => ANON_PROPERTIES.has(k))

  return {
    table,
    action,
    body: { Action: action, Properties: props, Rows: rows as Record<string, unknown>[] },
    anonymousOk,
  }
}

// ---------- who is calling ----------

const callerCache = new Map<string, { caller: Caller; expires: number }>()
const CACHE_MS = 60_000

export function clearCallerCache(): void {
  callerCache.clear()
}

export async function identify(req: Request, env: EnvLike, fetchFn: FetchLike): Promise<Caller> {
  const header = req.headers.get('Authorization') ?? ''
  const token = header.toLowerCase().startsWith('bearer ') ? header.slice(7).trim() : ''
  const anonKey = env.get('SUPABASE_ANON_KEY') ?? firstKey(env.get('SUPABASE_PUBLISHABLE_KEYS'))

  // No token, or the website's public key = not signed in.
  if (!token || token === anonKey || token.startsWith('sb_publishable_')) return { kind: 'anonymous' }

  const cached = callerCache.get(token)
  if (cached && cached.expires > Date.now()) return cached.caller

  const caller = await lookUpCaller(token, env, fetchFn, anonKey)
  if (callerCache.size > 500) callerCache.clear()
  callerCache.set(token, { caller, expires: Date.now() + CACHE_MS })
  return caller
}

async function lookUpCaller(
  token: string,
  env: EnvLike,
  fetchFn: FetchLike,
  anonKey: string | undefined,
): Promise<Caller> {
  const base = (env.get('SUPABASE_URL') ?? '').replace(/\/+$/, '')
  if (!base || !anonKey) return { kind: 'denied', reason: 'Server not configured (Supabase settings missing)' }

  // 1. Is the sign-in real? Supabase Auth answers only for a valid, current session.
  const userRes = await fetchFn(`${base}/auth/v1/user`, {
    headers: { apikey: anonKey, Authorization: `Bearer ${token}` },
  })
  if (!userRes.ok) return { kind: 'invalid', reason: 'Session not valid. Sign in again.' }
  const user = (await userRes.json()) as { email?: string; banned_until?: string | null }
  const email = (user.email ?? '').trim().toLowerCase()
  if (!email) return { kind: 'denied', reason: 'Account has no email' }
  if (user.banned_until && Date.parse(user.banned_until) > Date.now()) {
    return { kind: 'denied', reason: 'Account access is switched off' }
  }

  // 2. Same rule as the sign-up check (public.hook_validate_signup_allowlist).
  const serviceKey = env.get('SUPABASE_SERVICE_ROLE_KEY') ?? firstKey(env.get('SUPABASE_SECRET_KEYS'))
  if (!serviceKey) return { kind: 'denied', reason: 'Server not configured (service key missing)' }
  const dbHeaders: Record<string, string> = { apikey: serviceKey, Accept: 'application/json' }
  if (serviceKey.startsWith('eyJ')) dbHeaders.Authorization = `Bearer ${serviceKey}`

  let domain = 'claddingcreations.com.au'
  let mode = 'flexible'
  const settingsRes = await fetchFn(
    `${base}/rest/v1/signup_access_settings?select=allowed_domain,mode&singleton=eq.true`,
    { headers: dbHeaders },
  )
  if (settingsRes.ok) {
    const rows = (await settingsRes.json()) as { allowed_domain?: string; mode?: string }[]
    if (rows[0]?.allowed_domain) domain = rows[0].allowed_domain.toLowerCase()
    if (rows[0]?.mode) mode = rows[0].mode
  }

  const domainOk = email.split('@')[1] === domain
  const listRes = await fetchFn(
    `${base}/rest/v1/allowed_emails?select=email&is_active=eq.true&email=eq.${encodeURIComponent(email)}`,
    { headers: dbHeaders },
  )
  if (!listRes.ok) return { kind: 'denied', reason: 'Could not check the access list' }
  const listed = ((await listRes.json()) as unknown[]).length > 0

  const ok = mode === 'strict' ? domainOk && listed : domainOk || listed
  return ok ? { kind: 'staff', email } : { kind: 'denied', reason: 'This account is not on the staff access list' }
}

// ---------- main handler ----------

export async function handle(req: Request, env: EnvLike, fetchFn: FetchLike = fetch): Promise<Response> {
  const started = Date.now()
  const cors = corsHeaders(req.headers.get('Origin') ?? '', allowedOrigins(env))

  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors })
  if (req.method !== 'POST') return reply(405, 'Use POST', cors)

  const appId = env.get('APPSHEET_APP_ID')
  const accessKey = env.get('APPSHEET_ACCESS_KEY')
  if (!appId || !accessKey) {
    return reply(500, 'Server not configured: set APPSHEET_APP_ID and APPSHEET_ACCESS_KEY', cors)
  }

  let payload: unknown
  try {
    payload = await req.json()
  } catch {
    return reply(400, 'Request body is not JSON', cors)
  }

  const checked = checkRequest(payload)
  if ('error' in checked) {
    console.log(JSON.stringify({ result: 'refused', status: checked.status, reason: checked.error }))
    return reply(checked.status, checked.error, cors)
  }

  let caller = await identify(req, env, fetchFn)
  // A stale session on the QR page should not stop a delivery: treat it as signed out.
  if (caller.kind === 'invalid' && checked.anonymousOk) caller = { kind: 'anonymous' }
  if (caller.kind === 'invalid') return reply(401, caller.reason, cors)
  if (caller.kind === 'denied') {
    console.log(JSON.stringify({ result: 'denied', table: checked.table, action: checked.action, reason: caller.reason }))
    return reply(403, caller.reason, cors)
  }
  if (caller.kind === 'anonymous' && !checked.anonymousOk) {
    return reply(401, 'Sign in required', cors)
  }

  const url = `${APPSHEET_BASE}/apps/${encodeURIComponent(appId)}/tables/${encodeURIComponent(checked.table)}/Action`
  let upstream: Response
  try {
    upstream = await fetchFn(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ApplicationAccessKey: accessKey },
      body: JSON.stringify(checked.body),
    })
  } catch (err) {
    console.log(JSON.stringify({ result: 'appsheet-unreachable', table: checked.table, action: checked.action }))
    return reply(502, `Could not reach AppSheet: ${err instanceof Error ? err.message : 'unknown error'}`, cors)
  }

  console.log(
    JSON.stringify({
      result: 'forwarded',
      who: caller.kind === 'staff' ? caller.email : 'signed-out',
      table: checked.table,
      action: checked.action,
      rows: checked.body.Rows.length,
      status: upstream.status,
      ms: Date.now() - started,
    }),
  )

  return new Response(upstream.body, {
    status: upstream.status,
    headers: { ...cors, 'Content-Type': upstream.headers.get('Content-Type') ?? 'application/json' },
  })
}

// Start the server on Supabase (Deno). Under the test runner (Node) there is no Deno.
const denoRuntime = (globalThis as { Deno?: { serve: (h: (r: Request) => Promise<Response>) => void; env: EnvLike } }).Deno
if (denoRuntime) {
  denoRuntime.serve((req: Request) => handle(req, denoRuntime.env))
}
