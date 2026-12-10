CREATE OR REPLACE FUNCTION public.fn_session_action_before_cutoff(
  p_action text, p_start_at timestamptz, p_checked_at timestamptz
)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT coalesce(p_checked_at < p_start_at - CASE p_action
    WHEN 'term_leave' THEN interval '2 hours'
    WHEN 'single_register' THEN interval '90 minutes'
    WHEN 'single_on_site_cancel' THEN interval '90 minutes'
    WHEN 'makeup_reserve' THEN interval '90 minutes'
    WHEN 'makeup_cancel' THEN interval '90 minutes'
  END, false);
$$;
CREATE OR REPLACE FUNCTION public.fn_single_session_payment_window(
  p_start_at timestamptz, p_checked_at timestamptz
)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN NOT public.fn_session_action_before_cutoff('single_register', p_start_at, p_checked_at)
      THEN 'closed'
    WHEN p_checked_at < p_start_at - interval '36 hours' THEN 'bank_transfer'
    ELSE 'on_site'
  END;
$$;
