-- Leave and point issuance continue to use leave_makeup_enabled.
-- New makeup reservations require a separate, default-off opt-in.
ALTER TABLE public.venues ADD COLUMN makeup_booking_enabled boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.rpc_reserve_session_makeup(p_session_id uuid, p_request_key uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_session public.class_sessions%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_booking public.makeup_bookings%ROWTYPE;
  v_grant record;
  v_cost integer;
  v_unallocated integer;
  v_take integer;
BEGIN
  IF p_request_key IS NULL THEN RAISE EXCEPTION 'makeup_request_key_required'; END IF;
  v_session := public.fn_lock_fuhe_point_session(p_session_id, v_student);

  SELECT * INTO v_booking FROM public.makeup_bookings
  WHERE student_id = v_student AND request_key = p_request_key;
  IF FOUND THEN
    IF v_booking.class_session_id <> p_session_id THEN RAISE EXCEPTION 'idempotency_key_conflict'; END IF;
    RETURN v_booking.id;
  END IF;

  SELECT * INTO STRICT v_class FROM public.classes WHERE id = v_session.class_id;
  IF v_session.status <> 'scheduled' OR NOT public.fn_is_class_public(v_class.id) OR NOT EXISTS (
    SELECT 1 FROM public.venues
    WHERE id = v_class.venue_id AND business_mode = 'self_operated'
  ) THEN RAISE EXCEPTION 'session_not_available'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.venues WHERE id = v_class.venue_id AND makeup_booking_enabled
  ) THEN RAISE EXCEPTION 'makeup_booking_disabled'; END IF;
  IF NOT public.fn_session_action_before_cutoff('makeup_reserve', v_session.start_at, clock_timestamp()) THEN
    RAISE EXCEPTION 'makeup_reservation_closed';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.registrations r
    WHERE r.student_id = v_student AND r.class_id = v_class.id AND r.status = 'active'
      AND (r.class_session_id = p_session_id OR (
        r.registration_type = 'full_term' AND NOT EXISTS (
          SELECT 1 FROM public.session_capacity_leaves l
          WHERE l.class_session_id = p_session_id AND l.registration_id = r.id
        )
      ))
  ) THEN RAISE EXCEPTION 'student_already_has_session_seat'; END IF;

  v_cost := public.fn_fuhe_session_point_units(v_session.start_at, v_session.end_at);
  IF v_cost IS NULL THEN RAISE EXCEPTION 'unsupported_session_duration'; END IF;
  IF (SELECT coalesce(sum(remaining_units), 0) FROM public.leave_point_grants
      WHERE student_id = v_student AND venue_id = v_class.venue_id AND term_id = v_class.term_id
        AND remaining_units > 0) < v_cost THEN
    RAISE EXCEPTION 'insufficient_makeup_points';
  END IF;

  -- The existing capacity trigger checks the last seat under the same class lock.
  INSERT INTO public.session_capacity_makeups VALUES (p_session_id, v_student);
  INSERT INTO public.makeup_bookings (student_id, class_session_id, request_key, cost_units, cancel_deadline)
  VALUES (v_student, p_session_id, p_request_key, v_cost, v_session.start_at - interval '90 minutes')
  RETURNING * INTO v_booking;

  v_unallocated := v_cost;
  FOR v_grant IN
    SELECT id, remaining_units FROM public.leave_point_grants
    WHERE student_id = v_student AND venue_id = v_class.venue_id AND term_id = v_class.term_id
      AND remaining_units > 0 ORDER BY id
  LOOP
    v_take := least(v_unallocated, v_grant.remaining_units);
    UPDATE public.leave_point_grants SET remaining_units = remaining_units - v_take WHERE id = v_grant.id;
    INSERT INTO public.makeup_point_allocations VALUES (v_booking.id, v_grant.id, v_take);
    v_unallocated := v_unallocated - v_take;
    EXIT WHEN v_unallocated = 0;
  END LOOP;

  RETURN v_booking.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_get_my_fuhe_leave_makeup()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH mine AS (
    SELECT id, class_id, term_id
    FROM public.registrations
    WHERE student_id = auth.uid() AND registration_type = 'full_term' AND status = 'active'
  ), grants AS (
    SELECT * FROM public.leave_point_grants WHERE student_id = auth.uid()
  ), bookings AS (
    SELECT b.*, c.venue_id, c.term_id, c.name AS class_name, s.start_at,
      least(b.cancel_deadline, s.start_at - interval '90 minutes') AS cutoff
    FROM public.makeup_bookings b
    JOIN public.class_sessions s ON s.id = b.class_session_id
    JOIN public.classes c ON c.id = s.class_id
    WHERE b.student_id = auth.uid()
  ), scopes AS (
    SELECT c.venue_id, m.term_id FROM mine m JOIN public.classes c ON c.id = m.class_id
    UNION SELECT venue_id, term_id FROM grants
    UNION SELECT venue_id, term_id FROM bookings
  ), leaves AS (
    SELECT s.id AS session_id, c.venue_id, m.term_id, c.name AS class_name, s.start_at,
      s.start_at - interval '2 hours' AS cutoff,
      g.granted_units / 2.0 AS granted_points,
      s.status = 'scheduled' AND g.id IS NULL
        AND public.fn_fuhe_session_point_units(s.start_at, s.end_at) IS NOT NULL
        AND public.fn_session_action_before_cutoff('term_leave', s.start_at, statement_timestamp())
        AS can_leave
    FROM mine m JOIN public.classes c ON c.id = m.class_id
    JOIN public.class_sessions s ON s.class_id = c.id
    LEFT JOIN grants g ON g.class_session_id = s.id
    JOIN public.venues v ON v.id = c.venue_id
    WHERE v.leave_makeup_enabled AND (s.start_at > statement_timestamp() OR g.id IS NOT NULL)
  ), candidates AS (
    SELECT s.id AS session_id, c.venue_id, c.term_id, c.name AS class_name, s.start_at,
      s.start_at - interval '90 minutes' AS cutoff,
      public.fn_fuhe_session_point_units(s.start_at, s.end_at) / 2.0 AS points,
      greatest(0, public.fn_session_seat_balance(s.id)) AS seats
    FROM scopes q JOIN public.venues v ON v.id = q.venue_id AND v.makeup_booking_enabled
    JOIN public.classes c ON c.venue_id = q.venue_id AND c.term_id = q.term_id
    JOIN public.class_sessions s ON s.class_id = c.id
    WHERE s.status = 'scheduled'
      AND public.fn_is_class_public(c.id)
      AND public.fn_session_action_before_cutoff('makeup_reserve', s.start_at, statement_timestamp())
      AND public.fn_fuhe_session_point_units(s.start_at, s.end_at) IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM bookings b WHERE b.class_session_id = s.id AND b.cancelled_at IS NULL)
      AND NOT EXISTS (
        SELECT 1 FROM public.registrations r
        WHERE r.student_id = auth.uid() AND r.class_id = c.id AND r.status = 'active'
          AND (r.class_session_id = s.id OR (r.registration_type = 'full_term' AND NOT EXISTS (
            SELECT 1 FROM public.session_capacity_leaves l
            WHERE l.registration_id = r.id AND l.class_session_id = s.id
          )))
      )
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'venue_id', q.venue_id, 'term_id', q.term_id, 'venue_name', v.name, 'term_name', t.name,
    'makeup_booking_enabled', v.makeup_booking_enabled,
    'available_points', (SELECT coalesce(sum(remaining_units), 0) / 2.0 FROM grants g
      WHERE g.venue_id = q.venue_id AND g.term_id = q.term_id),
    'leaves', (SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.start_at), '[]'::jsonb) FROM leaves l
      WHERE l.venue_id = q.venue_id AND l.term_id = q.term_id),
    'candidates', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.start_at), '[]'::jsonb) FROM candidates c
      WHERE c.venue_id = q.venue_id AND c.term_id = q.term_id),
    'bookings', (SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', b.id, 'class_session_id', b.class_session_id, 'class_name', b.class_name, 'start_at', b.start_at, 'cutoff', b.cutoff,
      'points', b.cost_units / 2.0, 'status', CASE
        WHEN b.cancelled_at IS NOT NULL THEN 'cancelled'
        WHEN statement_timestamp() >= b.cutoff THEN 'used' ELSE 'reserved' END
    ) ORDER BY b.start_at DESC), '[]'::jsonb) FROM bookings b
      WHERE b.venue_id = q.venue_id AND b.term_id = q.term_id)
  ) ORDER BY v.name, t.name), '[]'::jsonb)
  FROM scopes q JOIN public.venues v ON v.id = q.venue_id
  JOIN public.terms t ON t.id = q.term_id
  WHERE auth.uid() IS NOT NULL AND v.business_mode = 'self_operated'
    AND (v.leave_makeup_enabled OR v.makeup_booking_enabled OR EXISTS (
      SELECT 1 FROM bookings b WHERE b.venue_id = q.venue_id AND b.term_id = q.term_id
    ));
$$;
