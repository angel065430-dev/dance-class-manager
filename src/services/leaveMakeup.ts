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

export interface MakeupBooking extends Session {
  class_session_id: string
  id: string
  points: number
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
): Promise<void> {
  const rpc = copay ? 'rpc_reserve_session_makeup_with_copay' : 'rpc_reserve_session_makeup'
  const { error } = await supabase.rpc(rpc, {
    p_session_id: sessionId,
    p_request_key: requestKey,
  })
  if (error) throw error
}
export async function cancelSessionMakeup(bookingId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_cancel_session_makeup', { p_booking_id: bookingId })
  if (error) throw error
}


