import { supabase } from '@/lib/supabaseClient'

export interface DiscountTier {
  minimum: number
  percent: number
}

export interface RegistrationSettings {
  enabled: boolean
  full_term_discount_tiers: DiscountTier[]
}

export async function fetchRegistrationSettings(): Promise<RegistrationSettings> {
  const { data, error } = await supabase
    .from('registration_settings')
    .select('enabled, full_term_discount_tiers')
    .eq('id', 1)
    .single()
  if (error) throw error
  return data
}

export async function updateRegistrationSettings(input: RegistrationSettings): Promise<RegistrationSettings> {
  const { data, error } = await supabase
    .from('registration_settings')
    .update({ ...input, updated_at: new Date().toISOString() })
    .eq('id', 1)
    .select('enabled, full_term_discount_tiers')
    .single()
  if (error) throw error
  return data
}
