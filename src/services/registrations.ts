import { supabase } from '@/lib/supabaseClient'

export interface FullTermPricePreview {
  subtotal: number
  total: number
  percentages: number[]
}

export async function previewFullTermPrice(classIds: string[]): Promise<FullTermPricePreview> {
  const { data, error } = await supabase.rpc('rpc_preview_full_term_price', { p_class_ids: classIds })
  if (error) throw error
  if (!data) throw new Error('無法試算期課金額')
  return data
}


export async function adminConvertPaidSingleToTerm(id: string, balance: number, received: boolean) {
  const { error } = await supabase.rpc('rpc_admin_convert_paid_single_to_term', {
    p_registration_id: id,
    p_expected_balance: balance,
    p_balance_received: received,
  })
  if (!error) return
  if (error.message === 'term_capacity_full') throw new Error('期課或其中一堂已額滿。')
  if (error.message === 'already_converted') throw new Error('這筆單堂已轉入期課，請重新整理。')
  if (error.message === 'term_balance_changed') throw new Error('補款金額已變動，請重新整理後確認。')
  if (error.message === 'conflicting_registration') throw new Error('此學員已有同班報名或補課紀錄。')
  throw new Error('無法轉入期課，請確認單堂收款與班級狀態。')
}

export async function adminCancelPaidTermRegistration(registrationId: string, reason: string) {
  const { error } = await supabase.rpc('rpc_admin_cancel_paid_term_registration', {
    p_registration_id: registrationId,
    p_reason: reason,
  })
  if (error?.message === 'paid_registration_has_leave_or_makeup') {
    throw new Error('此班已有請假紀錄、發點或有效補課預約，請人工處理。')
  }
  if (error) throw new Error('無法取消已付款期課，請重新整理後再試。')
}
import type { RegistrationWithClass, SubmitRegistrationsResult } from '@/types/database'

/** 供前端產生一次性的 idempotency key（REGISTRATION_MVP_PLAN.md 第 C 節）。 */
export function generateIdempotencyKey(): string {
  return crypto.randomUUID()
}

export interface SingleSessionOption {
  session_id: string
  class_id: string
  class_name: string
  class_code: string | null
  venue_name: string
  session_date: string
  start_at: string
  end_at: string
  price: number
  remaining_seats: number
  no_show_count: number
  prepay?: boolean
  prepay_line_only?: boolean
}

export async function fetchOpenSingleSessionOptions(): Promise<SingleSessionOption[]> {
  const { data, error } = await supabase.rpc('rpc_get_open_single_session_options')
  if (error) throw error
  return (data ?? []).map((row: SingleSessionOption) => ({
    ...row,
    price: Number(row.price),
    remaining_seats: Number(row.remaining_seats),
    no_show_count: Number(row.no_show_count),
  }))
}

export async function submitSingleSessionRegistration(sessionId: string, prepay = false): Promise<void> {
  const { error } = await supabase.rpc('rpc_submit_single_session_registration', {
    p_session_id: sessionId,
    p_payment_option: prepay ? 'prepaid' : 'line_pay_on_site',
    p_idempotency_key: generateIdempotencyKey(),
  })
  if (error) throw error
}

export async function cancelMySingleSessionRegistration(registrationId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_cancel_my_single_session_registration', {
    p_registration_id: registrationId,
  })
  if (error) throw error
}

export async function adminConfirmSingleSessionNoShow(registrationId: string): Promise<number> {
  const { data, error } = await supabase.rpc('rpc_admin_confirm_single_session_no_show', {
    p_registration_id: registrationId,
  })
  if (error) throw error
  return Number(data)
}

/**
 * 一次提交一堂或多堂期課報名。全部成功或全部失敗（見
 * rpc_submit_full_term_registrations 的 migration 註解與
 * REGISTRATION_MVP_PLAN.md 第 C 節）。
 */
export async function submitFullTermRegistrations(
  classIds: string[],
  idempotencyKey: string,
): Promise<SubmitRegistrationsResult> {
  const { data, error } = await supabase.rpc('rpc_submit_full_term_registrations', {
    p_class_ids: classIds,
    p_idempotency_key: idempotencyKey,
  })

  if (error) throw error

  return data as SubmitRegistrationsResult
}

/**
 * 學生提交付款資料。
 * 銀行轉帳需提供帳號末五碼；LINE Pay 不需末五碼。
 * 真正的付款完成狀態仍只能由管理員確認。
 */
export async function submitPaymentReference(
  orderId: string,
  paymentMethod: 'bank_transfer' | 'line_pay',
  paymentReference: string | null = null,
): Promise<void> {
  const { error } = await supabase.rpc('rpc_submit_payment_reference', {
    p_order_id: orderId,
    p_payment_method: paymentMethod,
    p_payment_reference: paymentReference,
  })

  if (error) throw error
}

/** 學生「我的報名」：RLS 已限制只能看到自己的列，這裡不需要再傳 student_id。 */
export async function fetchMyRegistrations(): Promise<RegistrationWithClass[]> {
  const { data, error } = await supabase
    .from('registrations')
    .select(
      `
      id, student_id, class_id, term_id, order_id, class_session_id,
      registration_type, status, created_at, cancelled_at, cancelled_reason,
      classes ( name, class_code, venues ( id, name, address ), terms ( name ) ),
      orders ( created_at, payment_status, payment_method, payment_reference, paid_at, total_amount, on_site_payment_label, payment_due_at, single_prepay_line_only ),
      class_sessions!registrations_class_session_id_fkey ( start_at, session_date )
    `,
    )
    .order('created_at', { ascending: false })

  if (error) throw error

  return (data ?? []).map((row) => {
    const cls = Array.isArray(row.classes) ? row.classes[0] : row.classes
    const venue = cls ? (Array.isArray(cls.venues) ? cls.venues[0] : cls.venues) : undefined
    const term = cls ? (Array.isArray(cls.terms) ? cls.terms[0] : cls.terms) : undefined
    const order = Array.isArray(row.orders) ? row.orders[0] : row.orders
    const session = Array.isArray(row.class_sessions) ? row.class_sessions[0] : row.class_sessions

    return {
      id: row.id,
      student_id: row.student_id,
      class_id: row.class_id,
      term_id: row.term_id,
      order_id: row.order_id,
      class_session_id: row.class_session_id,
      registration_type: row.registration_type,
      status: row.status,
      created_at: row.created_at,
      cancelled_at: row.cancelled_at,
      cancelled_reason: row.cancelled_reason,
      class_name: cls?.name ?? '',
      class_code: cls?.class_code ?? null,
      venue_id: venue?.id ?? '',
      venue_name: venue?.name ?? '',
      venue_address: venue?.address ?? null,
      term_name: term?.name ?? '',
      order_created_at: order?.created_at ?? row.created_at,
      total_amount: Number(order?.total_amount ?? 0),
      payment_status: order?.payment_status ?? 'pending',
      payment_method: order?.payment_method ?? null,
      payment_reference: order?.payment_reference ?? null,
      paid_at: order?.paid_at ?? null,
      on_site_payment_label: order?.on_site_payment_label ?? null,
      payment_due_at: order?.payment_due_at ?? null,
      single_prepay_line_only: order?.single_prepay_line_only ?? false,
      session_start_at: session?.start_at ?? null,
      session_date: session?.session_date ?? null,
    } satisfies RegistrationWithClass
  })
}

/**
 * Admin 報名清單。RLS 的 is_admin() 會允許看到所有學生的列；
 * 這裡額外 join profiles 取得學生姓名/手機供後台顯示。
 */
export async function fetchAllRegistrationsForAdmin(): Promise<
  Array<RegistrationWithClass & {
    student_name: string | null
    student_phone: string | null
    student_line_display_name: string | null
    session_status: 'scheduled' | 'cancelled' | null
  }>
> {
  const { data, error } = await supabase
    .from('registrations')
    .select(
      `
      id, student_id, class_id, term_id, order_id, class_session_id,
      registration_type, status, created_at, cancelled_at, cancelled_reason,
      classes ( name, class_code, venues ( id, name, address ), terms ( name ) ),
      orders ( created_at, payment_status, payment_method, payment_reference, paid_at, total_amount, on_site_payment_label, payment_due_at, single_prepay_line_only ),
      class_sessions!registrations_class_session_id_fkey ( start_at, session_date, status ),
      profiles ( name, phone, line_display_name )
    `,
    )
    .order('created_at', { ascending: false })

  if (error) throw error

  return (data ?? []).map((row) => {
    const cls = Array.isArray(row.classes) ? row.classes[0] : row.classes
    const venue = cls ? (Array.isArray(cls.venues) ? cls.venues[0] : cls.venues) : undefined
    const term = cls ? (Array.isArray(cls.terms) ? cls.terms[0] : cls.terms) : undefined
    const order = Array.isArray(row.orders) ? row.orders[0] : row.orders
    const profile = Array.isArray(row.profiles) ? row.profiles[0] : row.profiles
    const session = Array.isArray(row.class_sessions) ? row.class_sessions[0] : row.class_sessions

    return {
      id: row.id,
      student_id: row.student_id,
      class_id: row.class_id,
      term_id: row.term_id,
      order_id: row.order_id,
      class_session_id: row.class_session_id,
      registration_type: row.registration_type,
      status: row.status,
      created_at: row.created_at,
      cancelled_at: row.cancelled_at,
      cancelled_reason: row.cancelled_reason,
      class_name: cls?.name ?? '',
      class_code: cls?.class_code ?? null,
      venue_id: venue?.id ?? '',
      venue_name: venue?.name ?? '',
      venue_address: venue?.address ?? null,
      term_name: term?.name ?? '',
      order_created_at: order?.created_at ?? row.created_at,
      total_amount: Number(order?.total_amount ?? 0),
      payment_status: order?.payment_status ?? 'pending',
      payment_method: order?.payment_method ?? null,
      payment_reference: order?.payment_reference ?? null,
      paid_at: order?.paid_at ?? null,
      on_site_payment_label: order?.on_site_payment_label ?? null,
      payment_due_at: order?.payment_due_at ?? null,
      single_prepay_line_only: order?.single_prepay_line_only ?? false,
      session_start_at: session?.start_at ?? null,
      session_date: session?.session_date ?? null,
      student_name: profile?.name ?? null,
      session_status: session?.status ?? null,
      student_phone: profile?.phone ?? null,
      student_line_display_name: profile?.line_display_name ?? null,
    }
  })
}

/**
 * Admin 確認訂單已收款。
 * 權限由 rpc_admin_mark_order_paid 伺服器端再次檢查，
 * 一般學生無法自行把付款狀態改成 paid。
 */
export async function adminMarkOrderPaid(orderId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_admin_mark_order_paid', {
    p_order_id: orderId,
  })

  if (error) throw error
}

/**
 * 學生取消尚未付款、且尚未提交付款資訊的單堂期課報名。
 * 後端會在同一交易內釋放名額並重新計算該訂單的金額與多堂優惠。
 */
export async function cancelMyPendingRegistration(registrationId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_cancel_my_pending_registration', {
    p_registration_id: registrationId,
  })

  if (error) throw error
}

/**
 * Admin 代學生取消尚未確認收款的單堂期課報名。
 * 權限、付款狀態、名額釋放與訂單重算均由後端 RPC 強制處理。
 */
export async function adminCancelPendingRegistration(registrationId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_admin_cancel_pending_registration', {
    p_registration_id: registrationId,
  })

  if (error) throw error
}

