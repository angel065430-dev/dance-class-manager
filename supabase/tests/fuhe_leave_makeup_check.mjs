/**
 * Run against a fresh, disposable local database with all migrations applied.
 * Usage: node supabase/tests/fuhe_leave_makeup_check.mjs <psql> <port> <database>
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

async function race(winnerSql, contenderSql, verifyContender, beforeCommit = '') {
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
    winner.child.stdin.end(`${beforeCommit} COMMIT;\n`)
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

const a = '10000000-0000-0000-0000-000000000001'
const b = '10000000-0000-0000-0000-000000000002'
const admin = '10000000-0000-0000-0000-000000000003'
const asAdmin = `SET "request.jwt.claim.sub" TO '${admin}';`
const venue = '20000000-0000-0000-0000-000000000001'
const term = (n) => `30000000-0000-0000-0000-00000000000${n}`
const cls = (n) => `40000000-0000-0000-0000-00000000000${n}`
const session = (n) => `50000000-0000-0000-0000-00000000000${n}`
const key = (n) => `60000000-0000-0000-0000-00000000000${n}`
const student = (id, sql) => `SET ROLE authenticated; SET "request.jwt.claim.sub" TO '${id}'; ${sql}`
const leave = (id, n) => student(id, `SELECT public.rpc_submit_term_session_leave('${session(n)}');`)
const reserve = (id, n, k) => student(id, `SELECT public.rpc_reserve_session_makeup('${session(n)}', '${key(k)}');`)
const cancel = (id, booking) => student(id, `SELECT public.rpc_cancel_session_makeup('${booking}');`)
const status = (id, booking) => student(id, `SELECT public.rpc_get_session_makeup_status('${booking}');`)

function assert(condition, message) {
  if (!condition) throw new Error(message)
}

function error(result, expected) {
  assert(result.code !== 0 && result.stderr.includes(expected), `Expected ${expected}, got ${JSON.stringify(result)}`)
}

await checked(`
  INSERT INTO public.user_roles (user_id, role) VALUES ('${admin}', 'admin') ON CONFLICT DO NOTHING;
  ${asAdmin}
  UPDATE public.venues SET leave_makeup_enabled = true WHERE id = '${venue}';
  INSERT INTO public.terms (id, venue_id, name, start_date, end_date)
    VALUES ('${term(2)}', '${venue}', 'Other term', current_date, current_date + 40);
  INSERT INTO public.classes (id, venue_id, term_id, name, weekdays, start_time, end_time, capacity,
                              business_mode, full_term_price, is_active, is_open_for_registration)
    SELECT x.id, '${venue}', x.term_id, 'Makeup test', ARRAY[6], '19:00', '20:00', 1,
      'self_operated', 1000, true, true
    FROM (VALUES ('${cls(2)}'::uuid, '${term(1)}'::uuid), ('${cls(3)}', '${term(2)}'),
                 ('${cls(4)}', '${term(1)}')) AS x(id, term_id);
  UPDATE public.class_sessions SET
    start_at = start_at + interval '14 days', end_at = start_at + interval '14 days 50 minutes',
    session_date = session_date + 14 WHERE id IN ('${session(1)}', '${session(2)}');
  WITH dates AS (
    SELECT date_trunc('week', now() AT TIME ZONE 'Asia/Taipei')::date + 12 AS saturday
  ), data AS (
    SELECT x.*, (saturday + offset_days + time '10:00') AT TIME ZONE 'Asia/Taipei' AS starts
    FROM dates CROSS JOIN (VALUES (4, 2, 0, 80), (5, 3, 0, 50),
      (6, 4, 0, 50), (7, 4, 7, 50), (8, 1, 28, 80)) x(n, c, offset_days, minutes)
  )
  INSERT INTO public.class_sessions (id, class_id, session_date, start_at, end_at)
    SELECT ('50000000-0000-0000-0000-00000000000' || n)::uuid,
      ('40000000-0000-0000-0000-00000000000' || c)::uuid,
      (starts AT TIME ZONE 'Asia/Taipei')::date, starts, starts + make_interval(mins => minutes)
    FROM data;
`)
await checked(student(b, `SELECT public.rpc_submit_full_term_registrations(ARRAY['${cls(1)}'::uuid], 'makeup-test-b');`))

error(await query(reserve(a, 4, 1)), 'makeup_booking_disabled')
const initialLeave = student(a, `SELECT public.rpc_submit_term_session_leave('${session(1)}', '${key(7)}');`)
const grant1 = JSON.parse(await checked(initialLeave))
assert(grant1.points === 1 && JSON.parse(await checked(leave(a, 1))).grant_id === grant1.grant_id, 'Leave replay changed grant')
assert(await checked(`SELECT public.fn_session_remaining_seats('${session(1)}');`) === '1', 'Leave did not release the seat')
const readScopes = () => checked(student(a, 'SELECT public.rpc_get_my_fuhe_leave_makeup();'))
const leaveOnly = JSON.parse(await readScopes())[0]
assert(leaveOnly.available_points === 1 && leaveOnly.leaves.length > 0
  && leaveOnly.makeup_booking_enabled === false && leaveOnly.candidates.length === 0,
  'Leave-only venue exposed candidates or hid the leave grant')
error(await query(reserve(a, 6, 1)), 'makeup_booking_disabled')
assert(await checked(`SELECT public.fn_session_remaining_seats('${session(6)}')
  FROM public.leave_point_grants WHERE id = ${grant1.grant_id} AND remaining_units = 2;`) === '1',
  'Denied booking took the seat or points')
await checked(`UPDATE public.venues SET makeup_booking_enabled = true WHERE id = '${venue}';`)
assert(JSON.parse(await readScopes())[0].candidates.length > 0, 'Makeup opt-in did not expose eligible candidates')
error(await query(reserve(a, 4, 1)), 'insufficient_makeup_points')
console.log('PASS: leave-only mode releases a seat and grants once while list and reservation stay closed')
const grant2 = JSON.parse(await checked(leave(a, 2)))
const crossTermBooking = await checked(reserve(a, 5, 0))
await checked(cancel(a, crossTermBooking))
const withdraw = (id, grant) => student(id, `SELECT public.rpc_withdraw_term_session_leave(${grant});`)
error(await query(withdraw(b, grant1.grant_id)), 'leave_not_found')
await checked(withdraw(a, grant1.grant_id))
error(await query(initialLeave), 'leave_already_withdrawn')
assert(await checked(`SELECT public.fn_session_remaining_seats('${session(1)}');`) === '0',
  'Withdrawing leave did not reclaim the seat')
const cap = await checked(`UPDATE public.venues SET leave_point_latest_makeup_date =
  (SELECT (start_at AT TIME ZONE 'Asia/Taipei')::date FROM public.class_sessions WHERE id = '${session(4)}')
  WHERE id = '${venue}' RETURNING leave_point_latest_makeup_date;`)
const replacementSql = student(a,
  `SELECT public.rpc_submit_term_session_leave('${session(1)}', '${key(8)}');`)
const replacement = JSON.parse(await checked(replacementSql))
assert(replacement.grant_id !== grant1.grant_id, 'New leave reused a withdrawn grant')
assert(JSON.parse(await checked(replacementSql)).grant_id === replacement.grant_id, 'Keyed retry duplicated leave')
assert(await checked(`SELECT expires_on FROM public.leave_point_grants WHERE id = ${replacement.grant_id};`)
  === cap, 'New leave did not use the venue deadline')
await checked(`UPDATE public.classes SET makeup_point_units = 3 WHERE id = '${cls(4)}';`)
error(await query(reserve(a, 7, 8)), 'insufficient_makeup_points')
await checked(`UPDATE public.classes SET makeup_point_units = NULL WHERE id = '${cls(4)}';`)
const isolatedVenue = '20000000-0000-0000-0000-000000000002'
await checked(`
  INSERT INTO public.venues (id, name, address, business_mode, is_active, is_public, leave_makeup_enabled, makeup_booking_enabled)
  VALUES ('${isolatedVenue}', 'Other venue', 'Local fixture', 'self_operated', true, true, true, true);
  INSERT INTO public.terms (id, venue_id, name, start_date, end_date)
  VALUES ('${term(3)}', '${isolatedVenue}', 'Other venue term', current_date, current_date + 40);
  INSERT INTO public.classes (id, venue_id, term_id, name, weekdays, start_time, end_time, capacity,
    business_mode, full_term_price, is_active, is_open_for_registration)
  VALUES ('${cls(5)}', '${isolatedVenue}', '${term(3)}', 'Other venue class', ARRAY[6], '19:00', '20:00', 1,
    'self_operated', 1000, true, true);
  INSERT INTO public.class_sessions (id, class_id, session_date, start_at, end_at)
  VALUES ('${session(9)}', '${cls(5)}', current_date + 1, now() + interval '1 day',
    now() + interval '1 day 50 minutes');`)
await checked(student(a, `SELECT public.rpc_submit_full_term_registrations(ARRAY['${cls(5)}'::uuid], 'other-venue-term');`))
await checked(`UPDATE public.classes SET capacity = 2 WHERE id = '${cls(5)}';
  INSERT INTO public.class_sessions (id, class_id, session_date, start_at, end_at)
  VALUES ('50000000-0000-0000-0000-000000000010', '${cls(5)}', current_date + 2,
    now() + interval '2 days', now() + interval '2 days 50 minutes');`)
await checked(leave(a, 9))
await checked(`${asAdmin} INSERT INTO public.classes (id, venue_id, term_id, name, weekdays, start_time, end_time, capacity,
    business_mode, full_term_price, is_active, is_open_for_registration)
  VALUES ('${cls(6)}', '${isolatedVenue}', '${term(3)}', 'Second other venue class', ARRAY[6], '19:00', '20:00', 1,
    'self_operated', 1000, true, true);
  UPDATE public.class_sessions SET class_id = '${cls(6)}' WHERE id = '50000000-0000-0000-0000-000000000010';`)
const venueTarget = '50000000-0000-0000-0000-000000000010'
await checked(`${asAdmin} UPDATE public.class_sessions SET
    start_at = (date_trunc('week', now() AT TIME ZONE 'Asia/Taipei')::date + 12 + time '10:00') AT TIME ZONE 'Asia/Taipei',
    end_at = ((date_trunc('week', now() AT TIME ZONE 'Asia/Taipei')::date + 12 + time '10:00') AT TIME ZONE 'Asia/Taipei')
      + interval '80 minutes' WHERE id = '${venueTarget}';`)
error(await query(student(a, `SELECT public.rpc_reserve_session_makeup('${venueTarget}', '${key(9)}');`)),
  'insufficient_makeup_points')
assert(await checked(`SELECT count(*) = 0 FROM public.makeup_bookings WHERE class_session_id = '${venueTarget}';`) === 't',
  'Cross-venue points left a booking')
assert(await checked(`SELECT sum(remaining_units) FROM public.leave_point_grants
  WHERE student_id = '${a}' AND venue_id = '${venue}';`) === '4', 'Cross-venue attempt spent source points')
console.log('PASS: another enabled venue cannot use source-venue points, even with a local partial balance')
const booking = await checked(reserve(a, 4, 1))
assert(await checked(reserve(a, 4, 1)) === booking, 'Reservation replay changed booking')
assert(await checked(`
  SELECT string_agg(grant_id || ':' || units, ',' ORDER BY grant_id)
  FROM public.makeup_point_allocations WHERE booking_id = '${booking}';`)
  === `${grant2.grant_id}:2,${replacement.grant_id}:1`, 'Expected FIFO spending across both grants')
error(await query(withdraw(a, grant2.grant_id)), 'leave_points_already_spent')
assert(await checked(`SELECT (SELECT start_at FROM public.class_sessions WHERE id = '${session(4)}')
  < (SELECT start_at FROM public.class_sessions WHERE id = '${session(1)}');`) === 't', 'Makeup fixture must precede original leave')
await checked(cancel(a, booking))
await checked(cancel(a, booking))
assert(await checked(`SELECT expires_on FROM public.leave_point_grants WHERE id = ${replacement.grant_id};`)
  === cap, 'Refund altered the grant deadline')
assert(await checked(`SELECT count(*) FROM public.leave_point_grants
  WHERE student_id = '${a}' AND venue_id = '${venue}' AND remaining_units = 2;`) === '2', 'Cancellation did not refund original grants exactly once')
assert(await checked(`SELECT public.fn_session_remaining_seats('${session(4)}');`) === '1', 'Cancellation did not release seat')
assert(await checked(status(a, booking)) === 'cancelled', 'Wrong cancellation status')
console.log('PASS: leave withdrawal, cross-term redemption, FIFO and exact refund')

await checked(`UPDATE public.venues SET leave_point_latest_makeup_date = NULL WHERE id = '${venue}';
  UPDATE public.leave_point_grants SET expires_on = NULL WHERE id = ${replacement.grant_id};`)
error(await query(reserve(a, 1, 2)), 'student_already_has_session_seat')
assert(JSON.parse(await checked(leave(b, 8))).points === 1.5, 'Saturday 80-minute grant did not earn 1.5 points')

const move = (n, interval, duration = 50) => `
  ${asAdmin}
  UPDATE public.class_sessions SET start_at = statement_timestamp() + interval '${interval}',
    end_at = statement_timestamp() + interval '${interval}' + make_interval(mins => ${duration})
  WHERE id = '${session(n)}';`
await race(`SELECT public.fn_lock_session_capacity_class('${cls(1)}'); ${move(2, '2 hours')}`,
  leave(b, 2), (result) => error(result, 'term_leave_closed'))
await checked(move(6, '90 minutes 3 seconds'))
const used = await checked(reserve(a, 6, 3))
await race(`SELECT public.fn_lock_session_capacity_class('${cls(4)}');`,
  cancel(a, used), (result) => error(result, 'makeup_cancellation_closed'), 'SELECT pg_sleep(3);')
assert(await checked(status(a, used)) === 'used', 'Uncancelled booking must become used without attendance')
error(await query(reserve(b, 6, 3)), 'makeup_reservation_closed')
console.log('PASS: cutoff rechecked after lock and booking becomes used without attendance')

await race(reserve(a, 7, 4), reserve(b, 7, 4), (result) => error(result, 'session_capacity_full'))
assert(await checked(`SELECT sum(remaining_units) FROM public.leave_point_grants WHERE student_id = '${b}';`) === '3',
  'Failed capacity attempt spent points')
await checked(cancel(a, await checked(reserve(a, 7, 4))))
await race(reserve(b, 7, 5), reserve(b, 4, 6), (result) => error(result, 'insufficient_makeup_points'))
assert(await checked(`SELECT count(*) FROM public.makeup_bookings
  WHERE student_id = '${b}' AND cancelled_at IS NULL;`) === '1', 'Failed redemption left an extra booking')
console.log('PASS: concurrent RPCs cannot oversell a seat or overspend one student across classes')
