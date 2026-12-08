/**
 * Run against a fresh, disposable local database with all migrations applied.
 * Usage: node supabase/tests/shared_session_capacity_race.mjs <psql> <port> <database>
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

async function query(sql, applicationName = 'capacity-observer') {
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
  const winner = connect('capacity-winner')
  let contender
  try {
    winner.child.stdin.write(`BEGIN; SET LOCAL statement_timeout = '15s';
      ${winnerSql}
      SELECT 'winner-ready';\n`)
    await waitFor(() => winner.output().includes('winner-ready'), 'First writer did not acquire the lock')
    contender = query(`SET statement_timeout = '15s'; ${contenderSql}`, 'capacity-contender')
    await waitFor(async () => (await checked(`
      SELECT EXISTS (
        SELECT 1 FROM pg_stat_activity contender
        JOIN pg_stat_activity winner ON winner.pid = ANY(pg_blocking_pids(contender.pid))
        WHERE contender.application_name = 'capacity-contender'
          AND winner.application_name = 'capacity-winner'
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
const registerSingle = `
  WITH new_order AS (
    INSERT INTO public.orders (student_id, venue_id, subtotal_amount, total_amount)
    SELECT '${single}', venue_id, 0, 0 FROM public.classes WHERE id = '${classId}'
    RETURNING id
  )
  INSERT INTO public.registrations (student_id, class_id, term_id, order_id, class_session_id, registration_type)
  SELECT '${single}', c.id, c.term_id, o.id, '${sessionId}', 'single_session'
  FROM public.classes c CROSS JOIN new_order o WHERE c.id = '${classId}';`
const reserveMakeup = `INSERT INTO public.session_capacity_makeups VALUES ('${sessionId}', '${makeup}');`
const cancelMakeup = `DELETE FROM public.session_capacity_makeups WHERE class_session_id = '${sessionId}';`
const leaveKey = `'${sessionId}', (SELECT id FROM public.registrations WHERE class_id = '${classId}'
  AND registration_type = 'full_term' AND status = 'active')`

function expectCapacityError(result) {
  if (result.code === 0 || !result.stderr.includes('session_capacity_full')) {
    throw new Error(`Expected capacity rejection, received ${JSON.stringify(result)}`)
  }
}

await race(registerSingle, reserveMakeup, expectCapacityError)
console.log('PASS: single-session booking wins the last seat against makeup')

await checked(`INSERT INTO public.session_capacity_leaves VALUES (${leaveKey});`)
await race(reserveMakeup,
  `DELETE FROM public.session_capacity_leaves WHERE class_session_id = '${sessionId}';`,
  expectCapacityError)
console.log('PASS: leave withdrawal cannot reclaim a seat committed by makeup')

await race(cancelMakeup,
  `DELETE FROM public.session_capacity_leaves WHERE class_session_id = '${sessionId}';`,
  (result) => { if (result.code !== 0) throw new Error(result.stderr) })
console.log('PASS: leave withdrawal can reclaim a seat after makeup cancellation commits')

await checked(`UPDATE public.registrations SET status = 'cancelled' WHERE registration_type = 'single_session';`)
await race(reserveMakeup, `
  SELECT set_config('request.jwt.claim.sub', '${single}', false);
  SELECT public.rpc_submit_full_term_registrations(ARRAY['${classId}'::uuid], 'race-full-term')->'failures'->0->>'reason';
`, (result) => {
  if (result.code !== 0 || result.stdout.trim().split(/\r?\n/).at(-1) !== 'full') {
    throw new Error(`Expected full-term RPC to return full, received ${JSON.stringify(result)}`)
  }
})
console.log('PASS: full-term submission rechecks after makeup takes the last seat')

await race(`
  SELECT set_config('request.jwt.claim.sub', '10000000-0000-0000-0000-000000000001', true);
  SELECT public.rpc_cancel_my_pending_registration((
    SELECT id FROM public.registrations WHERE class_id = '${classId}'
      AND registration_type = 'full_term' AND status = 'active'
  ));
`, registerSingle, (result) => {
  if (result.code !== 0) throw new Error(result.stderr)
})
console.log('PASS: single-session booking can use a seat after pending term cancellation commits')
