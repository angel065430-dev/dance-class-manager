CREATE FUNCTION public.rpc_admin_get_session_roster(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_roster jsonb;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  WITH session_info AS (
    SELECT s.id, s.class_id, s.session_date, s.start_at, s.end_at, s.status,
           c.class_code, c.name AS class_name, c.capacity
    FROM public.class_sessions s
    JOIN public.classes c ON c.id = s.class_id
    WHERE s.id = p_session_id
  ), roster AS (
    SELECT r.student_id,
           CASE WHEN l.registration_id IS NULL THEN 'term_attendees' ELSE 'leaves' END AS category,
           NULL::text AS payment_label
    FROM session_info s
    JOIN public.registrations r ON r.class_id = s.class_id
      AND r.registration_type = 'full_term' AND r.status = 'active'
    LEFT JOIN public.session_capacity_leaves l ON l.class_session_id = s.id
      AND l.registration_id = r.id

    UNION ALL

    SELECT b.student_id, 'makeup', NULL::text
    FROM session_info s
    JOIN public.makeup_bookings b ON b.class_session_id = s.id AND b.cancelled_at IS NULL

    UNION ALL

    SELECT r.student_id, 'single',
           CASE WHEN o.payment_status = 'paid' THEN '已付款' ELSE '現場待付款' END
    FROM session_info s
    JOIN public.registrations r ON r.class_session_id = s.id AND r.class_id = s.class_id
      AND r.registration_type = 'single_session' AND r.status = 'active'
    JOIN public.orders o ON o.id = r.order_id
  ), named_roster AS (
    SELECT r.*, coalesce(nullif(btrim(p.name), ''), '姓名未設定') AS name
    FROM roster r
    JOIN public.profiles p ON p.id = r.student_id
  ), groups AS (
    SELECT category,
           jsonb_agg(jsonb_strip_nulls(jsonb_build_object('name', name, 'payment_label', payment_label))
                     ORDER BY name, student_id) AS students
    FROM named_roster
    GROUP BY category
  )
  SELECT jsonb_build_object(
    'session_id', s.id, 'class_code', s.class_code, 'class_name', s.class_name,
    'session_date', s.session_date, 'start_at', s.start_at, 'end_at', s.end_at, 'status', s.status,
    'capacity', s.capacity, 'remaining_seats', public.fn_session_remaining_seats(s.id),
    'expected_attendees', CASE WHEN s.status = 'cancelled' THEN 0 ELSE
      (SELECT count(DISTINCT student_id) FROM roster WHERE category <> 'leaves') END,
    'term_attendees', coalesce((SELECT students FROM groups WHERE category = 'term_attendees'), '[]'::jsonb),
    'leaves', coalesce((SELECT students FROM groups WHERE category = 'leaves'), '[]'::jsonb),
    'makeup', coalesce((SELECT students FROM groups WHERE category = 'makeup'), '[]'::jsonb),
    'single', coalesce((SELECT students FROM groups WHERE category = 'single'), '[]'::jsonb)
  ) INTO v_roster
  FROM session_info s;

  IF v_roster IS NULL THEN
    RAISE EXCEPTION 'session_not_found' USING ERRCODE = 'P0002';
  END IF;
  RETURN v_roster;
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_get_session_roster(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_get_session_roster(uuid) TO authenticated;
