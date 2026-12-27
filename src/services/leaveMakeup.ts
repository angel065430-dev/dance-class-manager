import { supabase } from '@/lib/supabaseClient'

interface Session {
  class_name: string
  start_at: string
  cutoff: string
}
export interface LeaveSession extends Session {
  session_id: string
  grant_id: number | null
  expires_on: string | null
  granted_points: number | null
  can_leave: boolean
  can_withdraw: boolean
}
export interface MakeupSession extends Session {
  session_id: string
  class_id: string
  class_code: string | null
  points: number
  seats: number
  eligible_points: number
  venue_allows_copay?: boolean
}
export type MakeupCopayStatus = 'unpaid' | 'paid' | 'cancelled' | 'refund_due' | 'refunded'

export interface MakeupCopayPaymentReport {
  payment_method?: 'bank_transfer' | 'line_pay' | null
  payment_reference?: string | null
}

export interface MakeupBooking extends Session, MakeupCopayPaymentReport {
  class_session_id: string
  id: string
  points: number
  copay_report_due_at?: string | null
  copay_expired?: boolean
  copay_status?: MakeupCopayStatus | null
  status: 'reserved' | 'cancelled' | 'used'
}
export interface LeaveMakeupScope {
  venue_id: string
  term_id: string
  venue_name: string
  term_name: string
  available_points: number
  point_expiries: { expires_on: string | null; points: number }[]
  makeup_booking_enabled: boolean
  leaves: LeaveSession[]
  candidates: MakeupSession[]
  bookings: MakeupBooking[]
}
export async function fetchMyLeaveMakeup(): Promise<LeaveMakeupScope[]> {
  const { data, error } = await supabase.rpc('rpc_get_my_fuhe_leave_makeup')
  if (error) throw error
  return data as LeaveMakeupScope[]
}
export async function submitSessionLeave(
  sessionId: string,
  requestKey: string,
): Promise<{ grant_id: number; points: number }> {
  const { data, error } = await supabase.rpc('rpc_submit_term_session_leave', {
    p_session_id: sessionId,
    p_request_key: requestKey,
  })
  if (error) throw error
  return data as { grant_id: number; points: number }
}
export async function withdrawSessionLeave(grantId: number): Promise<void> {
  const { error } = await supabase.rpc('rpc_withdraw_term_session_leave', { p_grant_id: grantId })
  if (error) throw error
}
export async function reserveSessionMakeup(
  sessionId: string,
  requestKey: string,
  copay = false,
): Promise<string> {
  const rpc = copay ? 'rpc_reserve_session_makeup_with_copay' : 'rpc_reserve_session_makeup'
  const { data, error } = await supabase.rpc(rpc, {
    p_session_id: sessionId,
    p_request_key: requestKey,
  })
  if (error) throw error
  return data as string
}
export async function cancelSessionMakeup(bookingId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_cancel_session_makeup', { p_booking_id: bookingId })
  if (error) throw error
}



export async function reportMakeupCopay(
  bookingId: string,
  method: NonNullable<MakeupCopayPaymentReport['payment_method']>,
  reference: string | null,
): Promise<void> {
  const { error } = await supabase.rpc('rpc_report_makeup_copay', {
    p_booking_id: bookingId,
    p_method: method,
    p_reference: reference,
  })
  if (error) throw error
}
