import { supabase } from '@/lib/supabaseClient'
import type { DanceClass, Term, Venue } from '@/types/database'
export interface CreateAdminClassInput {
  venue_id: string
  term_id: string
  name: string
  class_code?: string | null
  weekdays: number[]
  start_time: string
  end_time: string
  capacity: number
  business_mode: 'self_operated' | 'external_center'
  full_term_price: number
  single_session_price?: number | null
  single_session_enabled?: boolean
  single_session_prepay?: boolean
  single_session_opening_mode?: 'standard' | 'immediate' | 'scheduled'
  single_session_opens_at?: string | null
  makeup_point_units?: number | null
  default_base_makeup_capacity?: number
  full_term_registration_opens_at?: string | null
  is_open_for_registration?: boolean
  is_active?: boolean
}



export interface UpdateAdminClassInput {
  venue_id: string
  term_id: string
  name: string
  class_code?: string | null
  weekdays: number[]
  start_time: string
  end_time: string
  capacity: number
  business_mode: 'self_operated' | 'external_center'
  full_term_price: number
  single_session_price?: number | null
  single_session_enabled?: boolean
  single_session_prepay?: boolean
  single_session_opening_mode?: 'standard' | 'immediate' | 'scheduled'
  single_session_opens_at?: string | null
  makeup_point_units?: number | null
  default_base_makeup_capacity?: number
  full_term_registration_opens_at?: string | null
  is_open_for_registration: boolean
  is_active: boolean
}

export async function fetchAdminVenues(): Promise<Venue[]> {
  const { data, error } = await supabase
    .from('venues')
    .select('id, name, address, business_mode, is_active, is_public, created_at')
    .order('name', { ascending: true })

  if (error) throw error
  return data ?? []
}

export async function fetchAdminTerms(): Promise<Term[]> {
  const { data, error } = await supabase
    .from('terms')
    .select('id, venue_id, name, start_date, end_date, is_active')
    .order('start_date', { ascending: false })

  if (error) throw error
  return data ?? []
}

export async function fetchAdminClasses(): Promise<DanceClass[]> {
  const { data, error } = await supabase
    .from('classes')
    .select(`
      id,
      venue_id,
      term_id,
      name,
      class_code,
      weekdays,
      start_time,
      end_time,
      capacity,
      business_mode,
      full_term_price,
      single_session_price,
      single_session_enabled,
      single_session_prepay,
      single_session_opening_mode,
      single_session_opens_at,
      makeup_point_units,
      default_base_makeup_capacity,
      full_term_registration_opens_at,
      is_open_for_registration,
      is_active
    `)
    .order('name', { ascending: true })

  if (error) throw error
  return data ?? []
}


export async function createAdminClass(input: CreateAdminClassInput): Promise<DanceClass> {
  const { data, error } = await supabase
    .from('classes')
    .insert({
      venue_id: input.venue_id,
      term_id: input.term_id,
      name: input.name.trim(),
      class_code: input.class_code?.trim() || null,
      weekdays: input.weekdays,
      start_time: input.start_time,
      end_time: input.end_time,
      capacity: input.capacity,
      business_mode: input.business_mode,
      full_term_price: input.full_term_price,
      single_session_price: input.single_session_price ?? null,
      single_session_enabled: input.single_session_enabled ?? false,
      single_session_prepay: input.single_session_prepay ?? false,
      single_session_opening_mode: input.single_session_opening_mode ?? 'standard',
      single_session_opens_at: input.single_session_opens_at ?? null,
      makeup_point_units: input.makeup_point_units ?? null,
      default_base_makeup_capacity: input.default_base_makeup_capacity ?? 0,
      full_term_registration_opens_at: input.full_term_registration_opens_at,
      is_open_for_registration: input.is_open_for_registration ?? false,
      is_active: input.is_active ?? true,
    })
    .select(`
      id,
      venue_id,
      term_id,
      name,
      class_code,
      weekdays,
      start_time,
      end_time,
      capacity,
      business_mode,
      full_term_price,
      single_session_price,
      single_session_enabled,
      single_session_prepay,
      single_session_opening_mode,
      single_session_opens_at,
      makeup_point_units,
      default_base_makeup_capacity,
      full_term_registration_opens_at,
      is_open_for_registration,
      is_active
    `)
    .single()

  if (error) throw error
  return data
}




export async function updateAdminClass(
  id: string,
  input: UpdateAdminClassInput,
): Promise<DanceClass> {
  const { data, error } = await supabase
    .from('classes')
    .update({
      venue_id: input.venue_id,
      term_id: input.term_id,
      name: input.name.trim(),
      class_code: input.class_code?.trim() || null,
      weekdays: input.weekdays,
      start_time: input.start_time,
      end_time: input.end_time,
      capacity: input.capacity,
      business_mode: input.business_mode,
      full_term_price: input.full_term_price,
      single_session_price: input.single_session_price ?? null,
      single_session_enabled: input.single_session_enabled ?? false,
      single_session_prepay: input.single_session_prepay ?? false,
      single_session_opening_mode: input.single_session_opening_mode ?? 'standard',
      single_session_opens_at: input.single_session_opens_at ?? null,
      makeup_point_units: input.makeup_point_units ?? null,
      default_base_makeup_capacity: input.default_base_makeup_capacity ?? 0,
      full_term_registration_opens_at: input.full_term_registration_opens_at,
      is_open_for_registration: input.is_open_for_registration,
      is_active: input.is_active,
    })
    .eq('id', id)
    .select(`
      id,
      venue_id,
      term_id,
      name,
      class_code,
      weekdays,
      start_time,
      end_time,
      capacity,
      business_mode,
      full_term_price,
      single_session_price,
      single_session_enabled,
      single_session_prepay,
      single_session_opening_mode,
      single_session_opens_at,
      makeup_point_units,
      default_base_makeup_capacity,
      full_term_registration_opens_at,
      is_open_for_registration,
      is_active
    `)
    .single()

  if (error) throw error
  return data
}

export async function deleteUnregisteredClass(classId: string): Promise<void> {
  const { error } = await supabase.rpc('rpc_admin_delete_unregistered_class', { p_class_id: classId })
  if (!error) return
  if (error.message === 'class_has_registration_history') {
    throw new Error('這個班級已有報名紀錄，無法刪除。')
  }
  if (error.message === 'class_has_related_records') {
    throw new Error('這個班級已有關聯紀錄，無法刪除。')
  }
  if (error.message === 'class_not_found') {
    throw new Error('找不到這個班級，請重新整理。')
  }
  throw new Error('無法刪除班級，請稍後再試。')
}

