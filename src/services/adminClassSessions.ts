import type { MakeupCopayPaymentReport } from './leaveMakeup'
﻿import { supabase } from '@/lib/supabaseClient'

export type ClassSessionStatus = 'scheduled' | 'cancelled'

export interface AdminClassSession {
  id: string
  class_id: string
  session_date: string
  start_at: string
  end_at: string
  status: ClassSessionStatus
  original_session_date: string | null
  postponement_pending: boolean
  base_makeup_capacity: number
  notes: string | null
  created_at: string
  updated_at: string
}

export interface SessionPostponementImpact {
  leave_count: number
  makeup_count: number
  single_count: number
}

export async function fetchSessionPostponementImpact(sessionId: string) {
  const { data, error } = await supabase.rpc('rpc_admin_get_session_postponement_impact', {
    p_session_id: sessionId,
  })
  if (error) throw error
  return data as SessionPostponementImpact
}

export async function postponeSession(
  session: AdminClassSession,
  schedule?: { date: string; start: string; end: string },
) {
  const { data, error } = await supabase.rpc('rpc_admin_postpone_session', {
    p_session_id: session.id,
    p_updated_at: session.updated_at,
    ...(schedule && { p_date: schedule.date, p_start: schedule.start, p_end: schedule.end }),
  })
  if (error) throw error
  const updated = Array.isArray(data) ? data[0] : data
  if (!updated || updated.id !== session.id) throw new Error('session_changed')
  return updated as AdminClassSession
}

interface RosterStudent {
  name: string
  payment_label?: '已付款' | '現場待付款'
}

export interface AdminSessionRoster {
  session_id: string
  class_code: string | null
  class_name: string
  session_date: string
  start_at: string
  end_at: string
  status: ClassSessionStatus
  capacity: number
  remaining_seats: number
  expected_attendees: number
  term_attendees: RosterStudent[]
  leaves: RosterStudent[]
  makeup: RosterStudent[]
  single: RosterStudent[]
}

export interface AdminSessionAttendance extends Omit<
  AdminSessionRoster,
  'term_attendees' | 'leaves' | 'makeup' | 'single'
> {
  term_count: number
  leave_count: number
  makeup_count: number
  single_count: number
  on_site_pending_count: number
}

export async function fetchAdminDailyAttendance(date: string): Promise<AdminSessionAttendance[]> {
  const { data, error } = await supabase.rpc('rpc_admin_get_daily_session_attendance', {
    p_date: date,
  })
  if (error) throw error
  return data as AdminSessionAttendance[]
}

export async function fetchAdminSessionRoster(sessionId: string): Promise<AdminSessionRoster> {
  const { data, error } = await supabase.rpc('rpc_admin_get_session_roster', {
    p_session_id: sessionId,
  })
  if (error) throw error
  return data as AdminSessionRoster
}

export async function fetchAdminClassSessions(
  classId: string,
): Promise<AdminClassSession[]> {
  const { data, error } = await supabase
    .from('class_sessions')
    .select(
      'id,class_id,session_date,start_at,end_at,status,original_session_date,postponement_pending,base_makeup_capacity,notes,created_at,updated_at',
    )
    .eq('class_id', classId)
    .order('session_date', { ascending: true })

  if (error) {
    throw new Error(error.message)
  }

  return (data ?? []) as AdminClassSession[]
}

export async function generateAdminClassSessions(
  classId: string,
): Promise<number> {
  const { data, error } = await supabase.rpc('rpc_generate_class_sessions', {
    p_class_id: classId,
  })

  if (error) {
    throw new Error(error.message)
  }

  return Number(data ?? 0)
}

export async function updateAdminClassSessionStatus(
  sessionId: string,
  status: ClassSessionStatus,
): Promise<AdminClassSession> {
  const { data, error } = await supabase
    .from('class_sessions')
    .update({ status })
    .eq('id', sessionId)
    .select(
      'id,class_id,session_date,start_at,end_at,status,original_session_date,postponement_pending,base_makeup_capacity,notes,created_at,updated_at',
    )
    .single()

  if (error) {
    throw new Error(error.message)
  }

  return data as AdminClassSession
}

export async function updateAdminClassSessionTime(
  session: AdminClassSession,
  start: string,
  end: string,
): Promise<AdminClassSession> {
  const isTime = (value: string) => /^([01]\d|2[0-3]):[0-5]\d$/.test(value)
  if (!isTime(start) || !isTime(end) || start >= end) {
    throw new Error('請輸入同一天的開始與結束時間，且結束須晚於開始。')
  }
  const { data, error } = await supabase
    .from('class_sessions')
    .update({
      start_at: `${session.session_date}T${start}:00+08:00`,
      end_at: `${session.session_date}T${end}:00+08:00`,
    })
    .eq('id', session.id)
    .eq('status', 'scheduled')
    .eq('updated_at', session.updated_at)
    .select(
      'id,class_id,session_date,start_at,end_at,status,original_session_date,postponement_pending,base_makeup_capacity,notes,created_at,updated_at',
    )
    .maybeSingle()

  if (error?.message === 'session_has_active_makeup_bookings') {
    throw new Error('這堂已有有效補課預約，不能直接調課。')
  }
  if (error) throw new Error(error.message)
  if (!data) throw new Error('這堂的資料已變更，請重新載入後再試。')
  return data as AdminClassSession
}

export interface AdminMakeupCopay extends MakeupCopayPaymentReport {
  id: string
  name: string
  status: import('./leaveMakeup').MakeupCopayStatus
  class_name?: string
  start_at?: string
  copay_report_due_at?: string | null
  copay_expired?: boolean
}

export async function fetchAdminMakeupCopays(sessionId?: string): Promise<AdminMakeupCopay[]> {
  const { data, error } = sessionId
    ? await supabase.rpc('rpc_admin_list_session_makeup_copays', { p_session_id: sessionId })
    : await supabase.rpc('rpc_admin_list_makeup_copays')
  if (error) throw error
  return data as AdminMakeupCopay[]
}

export async function recordAdminMakeupCopay(
  bookingId: string,
  action: 'receive' | 'refund',
): Promise<void> {
  const { error } = await supabase.rpc('rpc_admin_record_makeup_copay', {
    p_booking_id: bookingId,
    p_action: action,
  })
  if (error) throw error
}
