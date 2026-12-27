ALTER TABLE public.makeup_bookings
  ADD COLUMN requires_copay boolean NOT NULL DEFAULT false,
  ADD COLUMN copay_received_at timestamptz,
  ADD COLUMN copay_refunded_at timestamptz,
  ADD CONSTRAINT makeup_copay_payment_state CHECK (
    (requires_copay OR copay_received_at IS NULL)
    AND (copay_refunded_at IS NULL OR (copay_received_at IS NOT NULL AND cancelled_at IS NOT NULL))
  );

CREATE FUNCTION public.fn_makeup_copay_status(p_booking public.makeup_bookings)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$
  SELECT CASE
    WHEN (p_booking).copay_refunded_at IS NOT NULL THEN 'refunded'
    WHEN (p_booking).cancelled_at IS NOT NULL AND (p_booking).copay_received_at IS NOT NULL THEN 'refund_due'
    WHEN (p_booking).cancelled_at IS NOT NULL THEN 'cancelled'
    WHEN (p_booking).copay_received_at IS NOT NULL THEN 'paid'
    ELSE 'unpaid'
  END;
$$;
REVOKE ALL ON FUNCTION public.fn_makeup_copay_status(public.makeup_bookings) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.fn_is_single_day_single_class(p_class public.classes)
RETURNS boolean
LANGUAGE sql STABLE SET search_path = ''
AS $$
  SELECT NOT (p_class).is_open_for_registration AND EXISTS (
    SELECT 1 FROM public.terms t WHERE t.id = (p_class).term_id
      AND t.start_date = t.end_date
  );
$$;

REVOKE ALL ON FUNCTION public.fn_is_single_day_single_class(public.classes)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.fn_reserve_session_makeup(p_session_id uuid, p_request_key uuid, p_copay boolean)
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
  v_eligible_units integer;
  v_makeup_day date;
  v_unallocated integer;
  v_take integer;
BEGIN
  IF p_request_key IS NULL THEN RAISE EXCEPTION 'makeup_request_key_required'; END IF;
  v_session := public.fn_lock_fuhe_point_session(p_session_id, v_student);

  SELECT * INTO v_booking FROM public.makeup_bookings
  WHERE student_id = v_student AND request_key = p_request_key;
  IF FOUND THEN
    IF v_booking.class_session_id <> p_session_id THEN RAISE EXCEPTION 'idempotency_key_conflict'; END IF;
    IF p_copay IS DISTINCT FROM v_booking.requires_copay THEN
      RAISE EXCEPTION 'idempotency_key_conflict';
    END IF;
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
  IF public.fn_is_single_day_single_class(v_class) THEN
    RAISE EXCEPTION 'makeup_booking_disabled';
  END IF;
  IF NOT public.fn_session_action_before_cutoff('makeup_reserve', v_session.start_at, clock_timestamp()) THEN
    RAISE EXCEPTION 'makeup_reservation_closed';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.registrations r
    WHERE r.student_id = v_student AND r.class_id = v_class.id AND r.status = 'active'
      AND (r.class_session_id = p_session_id OR r.registration_type = 'full_term')
  ) THEN RAISE EXCEPTION 'student_already_has_session_seat'; END IF;

  v_cost := coalesce(v_class.makeup_point_units, public.fn_fuhe_session_point_units(v_session.start_at, v_session.end_at));
  v_makeup_day := (v_session.start_at AT TIME ZONE 'Asia/Taipei')::date;
  IF v_cost IS NULL THEN RAISE EXCEPTION 'unsupported_session_duration'; END IF;
  -- A teacher cancelling another session can restore units without taking the profile lock.
  PERFORM 1 FROM public.leave_point_grants
  WHERE student_id = v_student AND venue_id = v_class.venue_id AND withdrawn_at IS NULL
    AND (expires_on IS NULL OR expires_on >= v_makeup_day)
  ORDER BY id FOR UPDATE;
  SELECT coalesce(sum(remaining_units), 0) INTO v_eligible_units
  FROM public.leave_point_grants
  WHERE student_id = v_student AND venue_id = v_class.venue_id
    AND withdrawn_at IS NULL AND remaining_units > 0
    AND (expires_on IS NULL OR expires_on >= v_makeup_day);
  IF p_copay THEN
    IF v_eligible_units <> v_cost - 1 OR v_eligible_units <= 0 OR NOT EXISTS (
      SELECT 1 FROM public.venues WHERE id = v_class.venue_id AND name = '福和路教室'
    ) THEN RAISE EXCEPTION 'makeup_copay_not_available'; END IF;
    v_cost := v_cost - 1;
  ELSIF v_eligible_units < v_cost THEN
    RAISE EXCEPTION 'insufficient_makeup_points';
  END IF;

  -- The existing capacity trigger checks the last seat under the same class lock.
  INSERT INTO public.session_capacity_makeups VALUES (p_session_id, v_student);
  INSERT INTO public.makeup_bookings (student_id, class_session_id, request_key, cost_units, cancel_deadline, requires_copay)
  VALUES (v_student, p_session_id, p_request_key, v_cost, v_session.start_at - interval '90 minutes', p_copay)
  RETURNING * INTO v_booking;

  v_unallocated := v_cost;
  FOR v_grant IN
    SELECT id, remaining_units FROM public.leave_point_grants
    WHERE student_id = v_student AND venue_id = v_class.venue_id
      AND withdrawn_at IS NULL AND remaining_units > 0
        AND (expires_on IS NULL OR expires_on >= v_makeup_day) ORDER BY id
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


REVOKE ALL ON FUNCTION public.fn_reserve_session_makeup(uuid, uuid, boolean) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.rpc_reserve_session_makeup(p_session_id uuid, p_request_key uuid)
RETURNS uuid LANGUAGE sql SECURITY DEFINER SET search_path = ''
AS $$ SELECT public.fn_reserve_session_makeup(p_session_id, p_request_key, false); $$;

CREATE FUNCTION public.rpc_reserve_session_makeup_with_copay(p_session_id uuid, p_request_key uuid)
RETURNS uuid LANGUAGE sql SECURITY DEFINER SET search_path = ''
AS $$ SELECT public.fn_reserve_session_makeup(p_session_id, p_request_key, true); $$;

REVOKE ALL ON FUNCTION public.rpc_reserve_session_makeup_with_copay(uuid, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_reserve_session_makeup_with_copay(uuid, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.rpc_get_my_fuhe_leave_makeup()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $$
  WITH mine AS (
    SELECT id,class_id,term_id FROM public.registrations
    WHERE student_id=auth.uid() AND registration_type='full_term' AND status='active'
  ), grants AS (
    SELECT * FROM public.leave_point_grants WHERE student_id=auth.uid() AND withdrawn_at IS NULL
  ), bookings AS (
    SELECT b.*,CASE WHEN b.requires_copay THEN public.fn_makeup_copay_status(b) END AS copay_status,
      c.venue_id,c.term_id,c.name AS class_name,s.start_at,
      least(b.cancel_deadline,s.start_at - interval '90 minutes') AS cutoff
    FROM public.makeup_bookings b JOIN public.class_sessions s ON s.id=b.class_session_id
    JOIN public.classes c ON c.id=s.class_id WHERE b.student_id=auth.uid()
  ), base_scopes AS (
    SELECT c.venue_id,m.term_id FROM mine m JOIN public.classes c ON c.id=m.class_id
    UNION SELECT venue_id,term_id FROM grants
    UNION SELECT venue_id,term_id FROM bookings
  ), leaves AS (
    SELECT s.id AS session_id,c.venue_id,m.term_id,c.name AS class_name,s.start_at,
      s.start_at-interval '2 hours' AS cutoff,
      g.id AS grant_id,g.expires_on,g.granted_units/2.0 AS granted_points,
      s.status='scheduled' AND g.id IS NULL
        AND coalesce(c.makeup_point_units,public.fn_fuhe_session_point_units(s.start_at,s.end_at)) IS NOT NULL
        AND public.fn_session_action_before_cutoff('term_leave',s.start_at,statement_timestamp()) AS can_leave,
      s.status='scheduled' AND g.id IS NOT NULL AND g.remaining_units=g.granted_units
        AND public.fn_session_action_before_cutoff('term_leave',s.start_at,statement_timestamp())
        AND public.fn_session_remaining_seats(s.id)>0
        AND NOT EXISTS(SELECT 1 FROM bookings b WHERE b.class_session_id=s.id AND b.cancelled_at IS NULL)
        AND NOT EXISTS(SELECT 1 FROM public.registrations r
          WHERE r.student_id=auth.uid() AND r.class_session_id=s.id AND r.status='active') AS can_withdraw
    FROM mine m JOIN public.classes c ON c.id=m.class_id
    JOIN public.venues v ON v.id=c.venue_id AND v.leave_makeup_enabled
    JOIN public.class_sessions s ON s.class_id=c.id
    LEFT JOIN grants g ON g.class_session_id=s.id AND g.registration_id=m.id
    WHERE s.start_at>statement_timestamp() OR g.id IS NOT NULL
  ), candidates AS (
    SELECT s.id AS session_id,c.id AS class_id,c.class_code,c.venue_id,c.term_id,c.name AS class_name,s.start_at,
      s.start_at-interval '90 minutes' AS cutoff,
      cost.units/2.0 AS points,public.fn_session_remaining_seats(s.id) AS seats,
      (SELECT coalesce(sum(g.remaining_units),0)/2.0 FROM grants g
       WHERE g.venue_id=c.venue_id AND (g.expires_on IS NULL
         OR g.expires_on >= (s.start_at AT TIME ZONE 'Asia/Taipei')::date)) AS eligible_points,
      v.name = '福和路教室' AS venue_allows_copay
    FROM (SELECT DISTINCT venue_id FROM base_scopes) q
    JOIN public.venues v ON v.id=q.venue_id AND v.makeup_booking_enabled
    JOIN public.classes c ON c.venue_id=q.venue_id
    JOIN public.class_sessions s ON s.class_id=c.id
    CROSS JOIN LATERAL (SELECT coalesce(c.makeup_point_units,
       public.fn_fuhe_session_point_units(s.start_at,s.end_at)) AS units) cost
    WHERE s.status='scheduled' AND public.fn_is_class_public(c.id)
      AND NOT public.fn_is_single_day_single_class(c)
      AND public.fn_session_action_before_cutoff('makeup_reserve',s.start_at,statement_timestamp())
      AND cost.units IS NOT NULL AND public.fn_session_remaining_seats(s.id)>0
      AND NOT EXISTS(SELECT 1 FROM bookings b WHERE b.class_session_id=s.id AND b.cancelled_at IS NULL)
      AND NOT EXISTS(SELECT 1 FROM public.registrations r WHERE r.student_id=auth.uid() AND r.status='active'
        AND (r.class_session_id=s.id OR (r.class_id=c.id AND r.registration_type='full_term')))
  ), scopes AS (
    SELECT venue_id,term_id FROM base_scopes
    UNION SELECT venue_id,term_id FROM candidates
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'venue_id',q.venue_id,'term_id',q.term_id,'venue_name',v.name,'term_name',t.name,
    'makeup_booking_enabled',v.makeup_booking_enabled,
    'available_points',(SELECT coalesce(sum(g.remaining_units),0)/2.0 FROM grants g
      WHERE g.venue_id=q.venue_id AND (g.expires_on IS NULL
        OR g.expires_on >= (statement_timestamp() AT TIME ZONE 'Asia/Taipei')::date)),
    'point_expiries',(SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.expires_on),'[]'::jsonb)
      FROM (
        SELECT g.expires_on,sum(g.remaining_units)/2.0 AS points FROM grants g
        WHERE g.venue_id=q.venue_id AND g.remaining_units>0
          AND (g.expires_on IS NULL OR g.expires_on >= (statement_timestamp() AT TIME ZONE 'Asia/Taipei')::date)
        GROUP BY g.expires_on
      ) e),
    'leaves',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.start_at),'[]'::jsonb)
      FROM leaves l WHERE l.venue_id=q.venue_id AND l.term_id=q.term_id),
    'candidates',(SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.start_at),'[]'::jsonb)
      FROM candidates c WHERE c.venue_id=q.venue_id AND c.term_id=q.term_id),
    'bookings',(SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',b.id,'class_session_id',b.class_session_id,'class_name',b.class_name,'start_at',b.start_at,
      'cutoff',b.cutoff,'points',b.cost_units/2.0,
      'copay_status',b.copay_status,
      'status',CASE
        WHEN b.cancelled_at IS NOT NULL THEN 'cancelled'
        WHEN statement_timestamp() >= b.cutoff THEN 'used' ELSE 'reserved' END
    ) ORDER BY b.start_at DESC),'[]'::jsonb) FROM bookings b
      WHERE b.venue_id=q.venue_id AND b.term_id=q.term_id)
  ) ORDER BY v.name,t.name),'[]'::jsonb)
  FROM scopes q JOIN public.venues v ON v.id=q.venue_id JOIN public.terms t ON t.id=q.term_id
  WHERE auth.uid() IS NOT NULL AND v.business_mode='self_operated'
    AND (v.leave_makeup_enabled OR v.makeup_booking_enabled OR EXISTS (
      SELECT 1 FROM bookings b WHERE b.venue_id=q.venue_id AND b.term_id=q.term_id
    ));
$$;

CREATE FUNCTION public.rpc_admin_list_session_makeup_copays(p_session_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', b.id, 'name', coalesce(nullif(btrim(p.name), ''), '姓名未設定'),
      'status', public.fn_makeup_copay_status(b)
    ) ORDER BY p.name, b.id), '[]'::jsonb)
    FROM public.makeup_bookings b JOIN public.profiles p ON p.id = b.student_id
    WHERE b.class_session_id = p_session_id AND b.requires_copay
  );
END;
$$;

CREATE FUNCTION public.rpc_admin_record_makeup_copay(p_booking_id uuid, p_action text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_booking public.makeup_bookings%ROWTYPE;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT * INTO v_booking FROM public.makeup_bookings
  WHERE id = p_booking_id AND requires_copay FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'makeup_booking_not_found'; END IF;

  IF p_action = 'receive' THEN
    IF v_booking.copay_received_at IS NOT NULL THEN RETURN; END IF;
    UPDATE public.makeup_bookings SET copay_received_at = clock_timestamp() WHERE id = p_booking_id;
  ELSIF p_action = 'refund' THEN
    IF v_booking.copay_refunded_at IS NOT NULL THEN RETURN; END IF;
    IF public.fn_makeup_copay_status(v_booking) <> 'refund_due' THEN
      RAISE EXCEPTION 'makeup_copay_refund_not_due';
    END IF;
    UPDATE public.makeup_bookings SET copay_refunded_at = clock_timestamp() WHERE id = p_booking_id;
  ELSE
    RAISE EXCEPTION 'invalid_makeup_copay_action';
  END IF;

  INSERT INTO public.audit_logs(actor_id, actor_role, action, entity_type, entity_id, reason, after_data)
  VALUES (auth.uid(), 'admin', 'makeup_copay_' || p_action, 'makeup_bookings', p_booking_id,
      'admin_recorded_makeup_copay', jsonb_build_object('amount', 150));
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_list_session_makeup_copays(uuid),
  public.rpc_admin_record_makeup_copay(uuid, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_list_session_makeup_copays(uuid),
  public.rpc_admin_record_makeup_copay(uuid, text) TO authenticated;
