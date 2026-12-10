import { createClient } from 'npm:@supabase/supabase-js@2'
import { corsHeaders, internalStudentEmail, isStrongPin, json, sha256Hex } from '../_shared/security.ts'

Deno.serve(async (request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })
  if (request.method !== 'POST') return json({ success: false, error: 'method_not_allowed' }, 405)

  const url = Deno.env.get('SUPABASE_URL')
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY')
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
  if (!url || !anonKey || !serviceKey) return json({ success: false, error: 'server_not_configured' }, 500)

  const token = request.headers.get('Authorization')?.match(/^Bearer (\S+)$/i)?.[1]
  if (!token) return json({ success: false, error: 'unauthorized' }, 401)

  try {
    const authOptions = { auth: { persistSession: false, autoRefreshToken: false } }
    const auth = createClient(url, anonKey, authOptions)
    const { data: caller, error: callerError } = await auth.auth.getUser(token)
    if (callerError || !caller.user) return json({ success: false, error: 'unauthorized' }, 401)

    const admin = createClient(url, serviceKey, authOptions)
    const { data: role, error: roleError } = await admin.from('user_roles').select('user_id')
      .eq('user_id', caller.user.id).eq('role', 'student').maybeSingle()
    if (roleError) return json({ success: false, error: 'authorization_check_failed' }, 503)
    if (!role) return json({ success: false, error: 'forbidden' }, 403)

    const body = await request.json()
    if (!body || typeof body.currentPin !== 'string' || !/^\d{6}$/.test(body.currentPin))
      return json({ success: false, error: '目前的 PIN 錯誤' }, 400)
    if (!isStrongPin(body.newPin))
      return json({ success: false, error: 'PIN 必須為 6 位數字，且不可全部相同或連號' }, 400)
    if (body.newPin !== body.confirmPin)
      return json({ success: false, error: '兩次輸入的新 PIN 不一致' }, 400)
    if (body.newPin === body.currentPin)
      return json({ success: false, error: '新 PIN 必須與目前的 PIN 不同' }, 400)

    const { data: profile, error: profileError } = await admin.from('profiles').select('phone')
      .eq('id', caller.user.id).maybeSingle()
    if (profileError || !profile?.phone) return json({ success: false, error: '帳號查詢失敗' }, 503)
    const email = await internalStudentEmail(profile.phone)
    if (email !== caller.user.email) return json({ success: false, error: 'forbidden' }, 403)

    const phoneHash = await sha256Hex(profile.phone)
    const { data: attempts, error: throttleError } = await admin.rpc('reserve_student_login_attempt', {
      p_phone_hash: phoneHash,
    })
    if (throttleError || !Array.isArray(attempts) || attempts.length !== 1)
      return json({ success: false, error: '登入安全檢查暫時無法完成，請稍後再試' }, 503)
    const throttled = () => json({ success: false, error: '嘗試次數過多，請 15 分鐘後再試或聯絡老師' }, 429)
    if (!attempts[0].allowed) return throttled()

    const { data, error } = await auth.auth.signInWithPassword({ email, password: body.currentPin })
    try {
      if (error || !data.session || data.user?.id !== caller.user.id) {
        return attempts[0].lock_on_failure
          ? throttled()
          : json({ success: false, error: '目前的 PIN 錯誤' }, 401)
      }
      const { error: clearError } = await admin.rpc('clear_student_login_failures', { p_phone_hash: phoneHash })
      if (clearError) return json({ success: false, error: '登入安全確認失敗，請稍後再試' }, 503)

      // Use the freshly verified student's session, never the service role, to update the PIN.
      const { error: updateError } = await auth.auth.updateUser({ password: body.newPin })
      return updateError
        ? json({ success: false, error: 'PIN 更改失敗，請稍後再試' }, 500)
        : json({ success: true })
    } finally {
      if (data.session) await auth.auth.signOut({ scope: 'local' })
    }
  } catch {
    return json({ success: false, error: 'invalid_request' }, 400)
  }
})
