CREATE FUNCTION public.rpc_admin_get_daily_session_attendance(p_date date)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_summary jsonb;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  WITH sessions AS MATERIALIZED (
    SELECT s.id, s.start_at, public.rpc_admin_get_session_roster(s.id) AS roster
    FROM public.class_sessions s
    WHERE s.session_date = p_date
  )
  SELECT coalesce(jsonb_agg(
    (roster - ARRAY['term_attendees', 'leaves', 'makeup', 'single']) ||
    jsonb_build_object(
      'term_count', jsonb_array_length(roster->'term_attendees'),
      'leave_count', jsonb_array_length(roster->'leaves'),
      'makeup_count', jsonb_array_length(roster->'makeup'),
      'single_count', jsonb_array_length(roster->'single'),
      'on_site_pending_count', (
        SELECT count(*) FROM jsonb_array_elements(roster->'single') AS student
        WHERE student->>'payment_label' = '現場待付款'
      )
    ) ORDER BY start_at, id
  ), '[]'::jsonb) INTO v_summary
  FROM sessions;

  RETURN v_summary;
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_get_daily_session_attendance(date)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_get_daily_session_attendance(date) TO authenticated;
