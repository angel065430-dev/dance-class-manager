/**
 * Run against a fresh, disposable local database with all migrations applied.
 * Usage: node supabase/tests/single_session_registration_check.mjs <psql> <port> <database>
 * Uses the postgres role and commits fixtures. Drop the disposable database afterward.
 */
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { setTimeout as delay } from 'node:timers/promises'

const [psql, port, database] = process.argv.slice(2)
if (!psql || !/^\d+$/.test(port ?? '') || !database || !/^[a-zA-Z0-9_]+$/.test(database)) {
  throw new Error('Expected psql executable, local port and disposable database name')
}

function connect(applicationName) {
  const child = spawn(psql, ['-XqAt', '-h', '127.0.0.1', '-p', port,
    '-U', 'postgres', '-d', database, '-v', 'ON_ERROR_STOP=1'], {
    env: { ...process.env, PGAPPNAME: applicationName, PGCLIENTENCODING: 'UTF8' },
  })
  let stdout = ''
  let stderr = ''
  child.stdout.setEncoding('utf8').on('data', (data) => { stdout += data })
  child.stderr.setEncoding('utf8').on('data', (data) => { stderr += data })
  const finished = new Promise((resolve, reject) => {
    child.on('error', reject)
    child.on('close', (code) => resolve({ code, stdout, stderr }))
  })
  return { child, finished, output: () => stdout }
}

async function query(sql, applicationName = 'single-observer') {
  const { child, finished } = connect(applicationName)
  child.stdin.end(sql)
  return finished
}

async function checked(sql) {
  const result = await query(sql)
  if (result.code !== 0) throw new Error(result.stderr)
  return result.stdout.trim()
}

async function waitFor(condition, explanation) {
  for (let attempt = 0; attempt < 100; attempt++) {
    if (await condition()) return
    await delay(50)
  }
  throw new Error(explanation)
}

async function race(winnerSql, contenderSql, verifyContender) {
  const winner = connect('single-winner')
  let contender
  try {
    winner.child.stdin.write(`BEGIN; SET LOCAL statement_timeout = '15s';
      ${winnerSql}
      SELECT 'winner-ready';\n`)
    await waitFor(() => winner.output().includes('winner-ready'), 'First writer did not acquire the lock')
    contender = query(`SET statement_timeout = '15s'; ${contenderSql}`, 'single-contender')
    await waitFor(async () => (await checked(`
      SELECT EXISTS (
        SELECT 1 FROM pg_stat_activity contender
        JOIN pg_stat_activity winner ON winner.pid = ANY(pg_blocking_pids(contender.pid))
        WHERE contender.application_name = 'single-contender'
          AND winner.application_name = 'single-winner'
      );`)) === 't', 'Second writer did not block behind the first connection')
    winner.child.stdin.end('COMMIT;\n')
    const committed = await winner.finished
    if (committed.code !== 0) throw new Error(committed.stderr)
    verifyContender(await contender)
  } finally {
    if (!winner.child.stdin.destroyed) winner.child.stdin.end('ROLLBACK;\n')
    await winner.finished
    await contender
  }
}

const fixture = readFileSync(new URL('./shared_session_capacity_check.sql', import.meta.url), 'utf8')
  .split('-- Fixture')[1].split('-- End fixture.')[0]
  .replace(/^.*\r?\n/, '')
await checked(`BEGIN; ${fixture} COMMIT;`)

const classId = '40000000-0000-0000-0000-000000000001'
const sessionId = '50000000-0000-0000-0000-000000000001'
const single = '10000000-0000-0000-0000-000000000002'
const makeup = '10000000-0000-0000-0000-000000000003'
const secondSession = '50000000-0000-0000-0000-000000000002'
const cancelledSession = '50000000-0000-0000-0000-000000000003'
const admin = '10000000-0000-0000-0000-000000000004'
const adminClaim = `SET "request.jwt.claim.sub" TO '${admin}';`

function asStudent(student, sql) {
  return `SET ROLE authenticated; SET "request.jwt.claim.sub" TO '${student}'; ${sql}`
}

function submit(session, payment, key) {
  return `SELECT public.rpc_submit_single_session_registration('${session}', '${payment}', '${key}');`
}

function expectError(result, expected) {
  if (result.code === 0 || !result.stderr.includes(expected)) {
    throw new Error(`Expected ${expected}, got ${JSON.stringify(result)}`)
  }
}

function assert(condition, message) {
  if (!condition) throw new Error(message)
}

await checked(`
  INSERT INTO auth.users (id, email) VALUES ('${admin}', 'single-session-admin@example.test');
  INSERT INTO public.user_roles (user_id, role) VALUES ('${admin}', 'admin');
  ${adminClaim}
  UPDATE public.classes SET single_session_price = 500, is_open_for_registration = false WHERE id = '${classId}';
  UPDATE public.class_sessions SET start_at = now() + interval '6 hours',
    end_at = now() + interval '7 hours' WHERE id = '${sessionId}';`)
expectError(await query(asStudent(single, submit(sessionId, 'line_pay_on_site', 'disabled'))), 'single_session_not_open')
await checked(`
  UPDATE public.venues SET single_session_registration_enabled = true
  WHERE id = (SELECT venue_id FROM public.classes WHERE id = '${classId}');`)
expectError(await query(asStudent(single, submit(cancelledSession, 'line_pay_on_site', 'cancelled'))),
  'single_session_not_open')

await checked(`UPDATE public.classes SET single_session_enabled = true WHERE id = '${classId}';`)
assert(await checked(asStudent(single, `SELECT count(*) FROM public.rpc_get_open_single_session_options()
  WHERE session_id = '${sessionId}' AND price = 500;`)) === '1',
  'The enabled class must offer this slot even with full-term enrollment closed')

// Deliberately reuse the full-term fixture's raw idempotency key.
const cashKey = 'shared-capacity-fixture'
expectError(await query(asStudent(single, submit(sessionId, 'cash_on_site', 'cash-disabled'))),
  'single_session_payment_method_not_available')
const cashSql = asStudent(single, submit(sessionId, 'line_pay_on_site', cashKey))
const cash = JSON.parse(await checked(cashSql))
assert(cash.total_amount === 500 && cash.payment_status === 'pending'
  && cash.payment_due_at === null && cash.on_site_payment_label === '現場待付款', 'Incorrect cash receipt')
assert(await checked(`SELECT public.fn_session_remaining_seats('${sessionId}');`) === '0', 'Cash registration did not occupy the last seat')
assert(JSON.parse(await checked(cashSql)).registration_id === cash.registration_id, 'Changed registration on retry')
assert(await checked(`
  SELECT count(*) FROM public.registrations
  WHERE class_session_id = '${sessionId}' AND registration_type = 'single_session';`) === '1', 'Retry occupied a second seat')
expectError(await query(asStudent(single, submit(sessionId, 'prepaid', cashKey))), 'idempotency_key_conflict')
expectError(await query(asStudent(single, submit(sessionId, 'line_pay_on_site', 'cash-new-key'))), 'single_session_already_registered')
console.log('PASS: on-site LINE Pay occupies a seat; cash, changed inputs and duplicate registrations are rejected')

const confirmCash = `SELECT public.rpc_admin_mark_order_paid('${cash.order_id}');`
expectError(await query(asStudent(single, confirmCash)), 'forbidden')
expectError(await query(asStudent(single, `
  SELECT public.rpc_submit_payment_reference('${cash.order_id}', 'line_pay');`)),
'on_site_line_pay_requires_admin_confirmation')
await checked(asStudent(admin, confirmCash))
assert(await checked(`
  SELECT payment_status = 'paid' AND paid_at IS NOT NULL AND payment_due_at IS NULL
    AND on_site_payment_label = '已付款' FROM public.orders WHERE id = '${cash.order_id}';`) === 't',
'Admin confirmation did not settle cash payment')
console.log('PASS: on-site LINE Pay stays pending without a deadline until admin records receipt')

const boundaries = await checked(`
  WITH test_cases(action, cutoff, expected_before, expected_at, expected_after) AS (VALUES
    ('term_leave', interval '2 hours', true, false, false),
    ('single_register', interval '90 minutes', true, false, false),
    ('single_on_site_cancel', interval '90 minutes', true, false, false),
    ('makeup_reserve', interval '90 minutes', true, false, false),
    ('makeup_cancel', interval '90 minutes', true, false, false)
  ), session_time AS (SELECT timestamptz '2030-01-01 20:00:00+08' AS starts)
  SELECT bool_and(
    public.fn_session_action_before_cutoff(action, starts, starts - cutoff - interval '1 microsecond') = expected_before
    AND public.fn_session_action_before_cutoff(action, starts, starts - cutoff) = expected_at
    AND public.fn_session_action_before_cutoff(action, starts, starts - cutoff + interval '1 microsecond') = expected_after
    AND public.fn_single_session_payment_window(starts, starts - interval '36 hours 1 microsecond') = 'bank_transfer'
    AND public.fn_single_session_payment_window(starts, starts - interval '36 hours') = 'on_site'
    AND public.fn_single_session_payment_window(starts, starts - interval '36 hours' + interval '1 microsecond') = 'on_site'
    AND public.fn_single_session_payment_window(starts, starts - interval '90 minutes 1 microsecond') = 'on_site'
    AND public.fn_single_session_payment_window(starts, starts - interval '90 minutes') = 'closed'
    AND public.fn_single_session_payment_window(starts, starts - interval '90 minutes' + interval '1 microsecond') = 'closed'
  ) FROM test_cases CROSS JOIN session_time;`)
assert(boundaries === 't', 'Unexpected 36-hour, 2-hour or 90-minute boundary')
console.log('PASS: 36-hour, 2-hour and 90-minute rules at equality and ±1 microsecond')

expectError(await query(asStudent(makeup, submit(secondSession, 'bank_transfer', 'disabled-transfer'))),
  'single_session_bank_transfer_disabled')
expectError(await query(asStudent(makeup, submit(secondSession, 'prepaid', 'disabled-legacy-transfer'))),
  'single_session_bank_transfer_disabled')
expectError(await query(asStudent(makeup, submit(secondSession, 'line_pay_on_site', 'too-early'))),
  'single_session_payment_method_not_available')
assert(await checked(`SELECT public.fn_session_remaining_seats('${secondSession}');`) === '1',
  'A blocked payment option occupied a seat')
console.log('PASS: transfer and early on-site RPC requests leave the seat available')

const moveToCutoff = `${adminClaim} UPDATE public.class_sessions SET start_at = clock_timestamp() + interval '90 minutes',
  end_at = clock_timestamp() + interval '3 hours' WHERE id = '${secondSession}';`
await race(`SELECT public.fn_lock_session_capacity_class('${classId}'); ${moveToCutoff}`,
  asStudent(makeup, submit(secondSession, 'cash_on_site', 'closed-while-waiting')),
  (result) => expectError(result, 'single_session_registration_closed'))
assert(await checked(`SELECT public.fn_session_remaining_seats('${secondSession}');`) === '1',
  'A request at the cutoff occupied a seat')
console.log('PASS: waiting RPC rechecks the 90-minute cutoff after locking')

const reopen = `${adminClaim} UPDATE public.class_sessions SET start_at = clock_timestamp() + interval '17 hours',
  end_at = clock_timestamp() + interval '18 hours' WHERE id = '${secondSession}';`
await race(`SELECT public.fn_lock_session_capacity_class('${classId}'); ${reopen}`,
  asStudent(makeup, submit(secondSession, 'bank_transfer', 'window-changed-while-waiting')),
  (result) => expectError(result, 'single_session_payment_method_not_available'))
expectError(await query(asStudent(single, submit(secondSession, 'line_pay', 'online-line-pay'))),
  'invalid_single_session_request')
console.log('PASS: waiting RPC rechecks the 36-hour payment window after locking')

const onSiteLinePay = submit(secondSession, 'line_pay_on_site', 'onsite-line-pay')
await race(asStudent(single, onSiteLinePay),
  asStudent(makeup, submit(secondSession, 'cash_on_site', 'last-seat')),
  (result) => expectError(result, 'session_capacity_full'))
const winner = JSON.parse(await checked(asStudent(single, onSiteLinePay)))
assert(await checked(asStudent(makeup, `SELECT count(*) FROM public.rpc_get_open_single_session_options()
  WHERE session_id = '${secondSession}';`)) === '0', 'Full slots must not be offered')
assert(winner.payment_status === 'pending' && winner.payment_due_at === null
  && winner.on_site_payment_label === '現場待付款', 'Incorrect on-site LINE Pay receipt')
assert(await checked(`
  SELECT count(*) = 1 AND count(*) FILTER (WHERE o.payment_method = 'line_pay_on_site'
    AND o.payment_due_at IS NULL) = 1
  FROM public.registrations r JOIN public.orders o ON o.id = r.order_id
  WHERE r.class_session_id = '${secondSession}' AND r.status = 'active';`) === 't', 'Expected one active seat')
expectError(await query(asStudent(single,
  `SELECT public.rpc_submit_payment_reference('${winner.order_id}', 'line_pay');`)),
  'on_site_line_pay_requires_admin_confirmation')
await checked(asStudent(admin, `SELECT public.rpc_admin_mark_order_paid('${winner.order_id}');`))
assert(await checked(`SELECT payment_status = 'paid' AND on_site_payment_label = '已付款'
  FROM public.orders WHERE id = '${winner.order_id}';`) === 't', 'Admin confirmation did not settle LINE Pay')
console.log('PASS: on-site LINE Pay requires admin confirmation and exactly one contender gets the last seat')

const cancelSession = '50000000-0000-0000-0000-000000000004'
const noShowOne = '50000000-0000-0000-0000-000000000005'
const noShowTwo = '50000000-0000-0000-0000-000000000006'
const blockedSession = '50000000-0000-0000-0000-000000000007'
await checked(`
  INSERT INTO public.class_sessions(id, class_id, session_date, start_at, end_at, status)
  SELECT id, '${classId}', current_date + n, now() + interval '6 hours',
         now() + interval '7 hours', 'scheduled'
  FROM (VALUES
    ('${cancelSession}'::uuid, 4), ('${noShowOne}'::uuid, 5),
    ('${noShowTwo}'::uuid, 6), ('${blockedSession}'::uuid, 7)
  ) AS x(id, n);`)

const cancelled = JSON.parse(await checked(asStudent(makeup,
  submit(cancelSession, 'line_pay_on_site', 'student-cancel'))))
await checked(asStudent(makeup,
  `SELECT public.rpc_cancel_my_single_session_registration('${cancelled.registration_id}');`))
assert(await checked(`SELECT public.fn_session_remaining_seats('${cancelSession}');`) === '1',
  'Student cancellation did not release the seat')
expectError(await query(asStudent(makeup,
  `SELECT public.rpc_cancel_my_single_session_registration('${cancelled.registration_id}');`)),
  'single_session_already_cancelled')
console.log('PASS: student cancellation before the 90-minute cutoff releases the shared seat exactly once')

for (const [index, session] of [noShowOne, noShowTwo].entries()) {
  const booking = JSON.parse(await checked(asStudent(makeup,
    submit(session, 'line_pay_on_site', `no-show-${index + 1}`))))
  await checked(`${adminClaim} UPDATE public.class_sessions SET start_at = now() - interval '1 minute',
    end_at = now() + interval '59 minutes' WHERE id = '${session}';`)
  const count = await checked(asStudent(admin,
    `SELECT public.rpc_admin_confirm_single_session_no_show('${booking.registration_id}');`))
  assert(count === String(index + 1), 'Unexpected no-show count')
  const replay = await checked(asStudent(admin,
    `SELECT public.rpc_admin_confirm_single_session_no_show('${booking.registration_id}');`))
  assert(replay === count, 'The same registration counted twice')
}
expectError(await query(asStudent(makeup,
  submit(blockedSession, 'line_pay_on_site', 'blocked-after-two'))),
  'on_site_payment_blocked_after_two_no_shows')
assert(await checked(`SELECT public.fn_session_remaining_seats('${blockedSession}');`) === '1',
  'Blocked student occupied a seat')
console.log('PASS: admin-only no-show is idempotent and two no-shows block later on-site payment')
