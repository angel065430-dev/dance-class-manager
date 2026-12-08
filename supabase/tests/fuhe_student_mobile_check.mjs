/**
 * Mobile browser integration with the actual Vue route and PostgreSQL RPCs.
 * Run against a fresh local database and Vite set to a local Supabase URL.
 * This adapter substitutes local session bootstrap and HTTP transport for Supabase Auth/PostgREST.
 * Usage: node supabase/tests/fuhe_student_mobile_check.mjs <psql> <port> <db> <browser-exe> <vite-port>
 */
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { setTimeout as delay } from 'node:timers/promises'
import { chromium, expect } from '@playwright/test'

const [psql, port, database, browserExe, vitePort] = process.argv.slice(2)
assert(psql && browserExe && /^\d+$/.test(port) && /^\d+$/.test(vitePort) && /^\w+$/.test(database))
const app = `http://127.0.0.1:${vitePort}`
const id = '10000000-0000-0000-0000-000000000001'
const original = '50000000-0000-0000-0000-000000000001'
const originalClass = '40000000-0000-0000-0000-000000000001'
const makeupClass = '40000000-0000-0000-0000-000000000002'

async function sql(statement, student = false) {
  const prefix = student ? `SET ROLE authenticated; SET "request.jwt.claim.sub" TO '${id}'; ` : ''
  return new Promise((resolve, reject) => {
    const child = spawn(psql, ['-XqAt', '-h', '127.0.0.1', '-p', port, '-U', 'postgres',
      '-d', database, '-v', 'ON_ERROR_STOP=1'], { env: { ...process.env, PGCLIENTENCODING: 'UTF8' } })
    let stdout = ''
    let stderr = ''
    child.stdout.setEncoding('utf8').on('data', (chunk) => { stdout += chunk })
    child.stderr.setEncoding('utf8').on('data', (chunk) => { stderr += chunk })
    child.on('error', reject)
    child.stdin.on('error', reject)
    child.on('close', (code) => {
      if (code === 0) resolve(stdout.trim())
      else reject(Object.assign(new Error(stderr), { stderr }))
    })
    child.stdin.end(prefix + statement + '\n')
  })
}
const fixture = readFileSync(new URL('./shared_session_capacity_check.sql', import.meta.url), 'utf8')
  .split('-- Fixture')[1].split('-- End fixture.')[0].replace(/^.*\r?\n/, '')
await sql(`BEGIN; ${fixture}
  UPDATE public.venues SET leave_makeup_enabled = true;
  UPDATE public.classes SET name = '期課測試' WHERE id = '${originalClass}';
  UPDATE public.class_sessions SET end_at = start_at + interval '50 minutes' WHERE class_id = '${originalClass}';
  INSERT INTO public.classes (id, venue_id, term_id, name, weekdays, start_time, end_time, capacity,
    business_mode, full_term_price, is_active)
  SELECT '${makeupClass}', venue_id, term_id, '補課測試', weekdays, start_time, end_time, 1,
    business_mode, full_term_price, true FROM public.classes WHERE id = '${originalClass}';
  INSERT INTO public.class_sessions (class_id, session_date, start_at, end_at)
  SELECT '${makeupClass}', session_date, start_at, end_at FROM public.class_sessions WHERE id = '${original}';
COMMIT;`)

const uuid = (value) => {
  assert(typeof value === 'string' && /^[0-9a-f-]{36}$/i.test(value))
  return `'${value}'::uuid`
}
const endpoints = {
  rpc_get_my_fuhe_leave_makeup: () => 'SELECT public.rpc_get_my_fuhe_leave_makeup()',
  rpc_submit_term_session_leave: (body) => `SELECT public.rpc_submit_term_session_leave(${uuid(body.p_session_id)})`,
  rpc_reserve_session_makeup: (body) =>
    `SELECT to_json(public.rpc_reserve_session_makeup(${uuid(body.p_session_id)}, ${uuid(body.p_request_key)}))`,
  rpc_cancel_session_makeup: (body) => `SELECT public.rpc_cancel_session_makeup(${uuid(body.p_booking_id)})`,
  user_roles: () => `SELECT jsonb_agg(jsonb_build_object('role', role)) FROM public.user_roles WHERE user_id = '${id}'`,
  registrations: () => `SELECT jsonb_agg(to_jsonb(r) || jsonb_build_object('classes',
    jsonb_build_object('name', c.name, 'venues', to_jsonb(v), 'terms', to_jsonb(t)), 'orders', to_jsonb(o)))
    FROM public.registrations r JOIN public.classes c ON c.id = r.class_id JOIN public.venues v ON v.id = c.venue_id
    JOIN public.terms t ON t.id = c.term_id JOIN public.orders o ON o.id = r.order_id`,
  class_sessions: () => `SELECT jsonb_agg(s ORDER BY session_date) FROM public.class_sessions s WHERE class_id = '${originalClass}'`,
  venue_payment_settings: () => 'SELECT NULL::jsonb',
}
let ready = false
for (let i = 0; i < 100 && !ready; i++) {
  ready = await fetch(app).then((response) => response.ok).catch(() => false)
  if (!ready) await delay(150)
}
assert(ready, 'Local Vite server did not start')
const browser = await chromium.launch({ executablePath: browserExe, headless: true, args: ['--no-proxy-server'] })
try {
  const page = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
  await page.addInitScript((studentId) => {
    localStorage.setItem('sb-127-auth-token', JSON.stringify({
      access_token: 'local-test-token', refresh_token: 'local-test-refresh',
      expires_at: Math.floor(Date.now() / 1000) + 3600,
      user: { id: studentId, aud: 'authenticated', role: 'authenticated' },
    }))
  }, id)
  await page.route(`${app}/**`, async (route) => {
    try {
      const request = route.request()
      const url = new URL(request.url())
      if (!url.pathname.startsWith('/rest/v1/')) {
        const response = await fetch(url)
        await route.fulfill({ status: response.status,
          contentType: response.headers.get('content-type') ?? 'application/octet-stream',
          body: Buffer.from(await response.arrayBuffer()) })
        return
      }
      const endpoint = url.pathname.split('/').at(-1)
      assert(Object.hasOwn(endpoints, endpoint), `Unexpected endpoint ${endpoint}`)
      const output = await sql(endpoints[endpoint](request.postDataJSON()), true)
      await route.fulfill({ contentType: 'application/json', body: output || 'null' })
    } catch (error) {
      const message = error.stderr?.match(/ERROR:\s+([^\r\n]+)/)?.[1] ?? error.message
      await route.fulfill({ status: 400, json: { message } })
    }
  })

  page.on('pageerror', (error) => console.error(error))
  page.on('requestfailed', (request) => console.error(request.failure()?.errorText, request.url()))
  await page.goto(`${app}/my-registrations`, { waitUntil: 'domcontentloaded', timeout: 60000 })
  await expect(page.getByRole('heading', { name: '我的報名' })).toBeVisible()
  const panel = page.getByRole('region', { name: '請假與補課' })
  const target = panel.getByRole('listitem').filter({ hasText: '補課測試' })
  await expect(panel.getByText('可用點數 0 點')).toBeVisible()
  await expect(panel.getByText(/請假截止/).first()).toBeVisible()
  await expect(target.getByRole('button', { name: '點數不足' })).toBeDisabled()
  await panel.getByRole('button', { name: '請假', exact: true }).first().tap()
  await expect(panel.getByText('請假成功，取得 1 點。')).toBeVisible()
  await expect(panel.getByText('可用點數 1 點')).toBeVisible()
  await expect(target.getByText(/預約／取消截止/)).toBeVisible()
  await target.getByRole('button', { name: '預約補課' }).tap()
  await expect(panel.getByText('補課預約成功。')).toBeVisible()
  await expect(panel.getByText('可用點數 0 點')).toBeVisible()
  await expect(panel.getByText('已預約・1 點')).toBeVisible()
  await panel.getByRole('button', { name: '取消補課' }).tap()
  await expect(panel.getByText('補課已取消，已退回 1 點。')).toBeVisible()
  await expect(panel.getByText('可用點數 1 點')).toBeVisible()
  await expect(panel.getByText('已取消・1 點')).toBeVisible()
  await expect(target.filter({ hasText: '剩餘 1 席' }).getByRole('button', { name: '預約補課' })).toBeEnabled()
  assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'Horizontal overflow')
  console.log('PASS: 390×844 touch browser, local student, leave → points → reserve → cancel → restore')
  const makeupSession = await sql(`SELECT id FROM public.class_sessions WHERE class_id = '${makeupClass}';`)
  const candidate = target.filter({ hasText: '預約／取消截止' })
  await sql(`INSERT INTO public.session_capacity_makeups VALUES
    (${uuid(makeupSession)}, '10000000-0000-0000-0000-000000000002');`)
  await candidate.getByRole('button', { name: '預約補課' }).tap()
  await expect(panel.getByRole('alert')).toHaveText('這堂課剛好額滿，未扣點。')
  await expect(candidate.getByRole('button', { name: '已額滿' })).toBeDisabled()
  await sql(`DELETE FROM public.session_capacity_makeups WHERE class_session_id = ${uuid(makeupSession)};`)
  await page.reload()
  await expect(candidate.getByRole('button', { name: '預約補課' })).toBeEnabled()
  await sql(`UPDATE public.class_sessions SET start_at = now() + interval '90 minutes',
    end_at = now() + interval '140 minutes' WHERE id = ${uuid(makeupSession)};`)
  await candidate.getByRole('button', { name: '預約補課' }).tap()
  await expect(panel.getByRole('alert')).toHaveText('已過補課預約截止時間。')
  await expect(candidate).toHaveCount(0)
  await expect(panel.getByText('可用點數 1 點')).toBeVisible()
  console.log('PASS: stale mobile view reports actual full and cutoff errors and refreshes')
} finally {
  await browser.close()
}
