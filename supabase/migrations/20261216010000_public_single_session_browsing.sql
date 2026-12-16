CREATE OR REPLACE FUNCTION public.rpc_get_open_single_session_options()
RETURNS TABLE (
  session_id uuid, class_id uuid, class_name text, class_code text,
  venue_name text, session_date date, start_at timestamptz, end_at timestamptz,
  price numeric, remaining_seats integer, no_show_count integer, prepay boolean, prepay_line_only boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT s.id, c.id, c.name, c.class_code, v.name, s.session_date,
         s.start_at, s.end_at, c.single_session_price,
         public.fn_session_remaining_seats(s.id),
         CASE WHEN auth.uid() IS NULL THEN 0 ELSE
           (SELECT count(*)::integer FROM public.single_session_no_shows n
            WHERE n.student_id = auth.uid()) END,
         c.single_session_prepay, opening.payment_window = 'line_pay'
  FROM public.class_sessions s
  JOIN public.classes c ON c.id = s.class_id
  JOIN public.venues v ON v.id = c.venue_id
  CROSS JOIN LATERAL (SELECT public.fn_class_single_session_payment_window(c, s.start_at, statement_timestamp()) AS payment_window) opening
  WHERE s.status = 'scheduled' AND c.is_active
    AND c.business_mode = 'self_operated'
    AND c.single_session_enabled AND c.single_session_price IS NOT NULL
    AND v.business_mode = 'self_operated' AND v.is_active AND v.is_public AND v.single_session_registration_enabled
    AND (opening.payment_window = 'on_site' OR
      (c.single_session_prepay AND opening.payment_window IN ('bank_transfer', 'line_pay')))
    AND public.fn_session_remaining_seats(s.id) > 0
    AND NOT EXISTS (
      SELECT 1 FROM public.registrations r
      WHERE r.student_id = auth.uid() AND r.status = 'active'
        AND (r.class_session_id = s.id OR (r.registration_type = 'full_term' AND r.class_id = c.id))
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.session_capacity_makeups m
      WHERE m.class_session_id = s.id AND m.student_id = auth.uid()
    )
  ORDER BY s.start_at;
$$;

REVOKE ALL ON FUNCTION public.rpc_get_open_single_session_options() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_get_open_single_session_options() TO anon, authenticated;
