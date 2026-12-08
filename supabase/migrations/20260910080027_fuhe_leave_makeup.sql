-- Venue opt-in for the leave and makeup workflow.
ALTER TABLE public.venues ADD COLUMN leave_makeup_enabled boolean NOT NULL DEFAULT false;

-- Integer units represent half a point. The ID preserves acquisition order.
CREATE TABLE public.leave_point_grants (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  student_id uuid NOT NULL REFERENCES public.profiles (id),
  venue_id uuid NOT NULL REFERENCES public.venues (id),
  term_id uuid NOT NULL REFERENCES public.terms (id),
  class_session_id uuid NOT NULL,
  registration_id uuid NOT NULL,
  granted_units integer NOT NULL CHECK (granted_units IN (2, 3)),
  remaining_units integer NOT NULL CHECK (remaining_units BETWEEN 0 AND granted_units),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (class_session_id, registration_id),
  FOREIGN KEY (class_session_id, registration_id)
    REFERENCES public.session_capacity_leaves (class_session_id, registration_id)
);

CREATE INDEX idx_leave_point_grants_spend ON public.leave_point_grants
  (student_id, venue_id, term_id, id) WHERE remaining_units > 0;

CREATE TABLE public.makeup_bookings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  student_id uuid NOT NULL REFERENCES public.profiles (id),
  class_session_id uuid NOT NULL REFERENCES public.class_sessions (id),
  request_key uuid NOT NULL,
  cost_units integer NOT NULL CHECK (cost_units IN (2, 3)),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  cancel_deadline timestamptz NOT NULL,
  cancelled_at timestamptz,
  UNIQUE (student_id, request_key)
);

CREATE UNIQUE INDEX ux_makeup_bookings_active
  ON public.makeup_bookings (class_session_id, student_id) WHERE cancelled_at IS NULL;

CREATE TABLE public.makeup_point_allocations (
  booking_id uuid NOT NULL REFERENCES public.makeup_bookings (id),
  grant_id bigint NOT NULL REFERENCES public.leave_point_grants (id),
  units integer NOT NULL CHECK (units > 0),
  PRIMARY KEY (booking_id, grant_id)
);

ALTER TABLE public.leave_point_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.makeup_bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.makeup_point_allocations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.leave_point_grants, public.makeup_bookings, public.makeup_point_allocations
  FROM PUBLIC, anon, authenticated, service_role;

-- Both earning and spending use the actual session length and Taiwan weekday.
CREATE FUNCTION public.fn_fuhe_session_point_units(p_start timestamptz, p_end timestamptz)
RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_end - p_start = interval '50 minutes' THEN 2
    WHEN p_end - p_start = interval '80 minutes'
      AND extract(isodow FROM p_start AT TIME ZONE 'Asia/Taipei') = 6 THEN 3
  END;
$$;

-- Every mutation takes the capacity lock before the student's point lock.
-- A profile row exists for every eligible student and requires no wallet setup.
CREATE FUNCTION public.fn_lock_fuhe_point_session(p_session_id uuid, p_student_id uuid)
RETURNS public.class_sessions
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_class_id uuid;
  v_session public.class_sessions%ROWTYPE;
BEGIN
  IF p_student_id IS NULL THEN
    RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
  END IF;
  SELECT class_id INTO v_class_id FROM public.class_sessions WHERE id = p_session_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_available'; END IF;

  PERFORM public.fn_lock_session_capacity_class(v_class_id);
  SELECT * INTO v_session FROM public.class_sessions
  WHERE id = p_session_id AND class_id = v_class_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_available'; END IF;

  PERFORM 1 FROM public.profiles WHERE id = p_student_id FOR NO KEY UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'student_profile_required'; END IF;
  RETURN v_session;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_fuhe_session_point_units(timestamptz, timestamptz),
  public.fn_lock_fuhe_point_session(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.rpc_submit_term_session_leave(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_session public.class_sessions%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_registration uuid;
  v_grant public.leave_point_grants%ROWTYPE;
  v_units integer;
BEGIN
  v_session := public.fn_lock_fuhe_point_session(p_session_id, v_student);

  SELECT * INTO v_grant FROM public.leave_point_grants
  WHERE class_session_id = p_session_id AND student_id = v_student;
  IF NOT FOUND THEN
    SELECT * INTO STRICT v_class FROM public.classes WHERE id = v_session.class_id;
    IF v_session.status <> 'scheduled' OR NOT EXISTS (
      SELECT 1 FROM public.venues
      WHERE id = v_class.venue_id AND leave_makeup_enabled AND business_mode = 'self_operated'
    ) THEN RAISE EXCEPTION 'session_not_available'; END IF;

    IF NOT public.fn_session_action_before_cutoff('term_leave', v_session.start_at, clock_timestamp()) THEN
      RAISE EXCEPTION 'term_leave_closed';
    END IF;

    SELECT id INTO v_registration FROM public.registrations
    WHERE class_id = v_class.id AND student_id = v_student AND term_id = v_class.term_id
      AND registration_type = 'full_term' AND status = 'active';
    IF NOT FOUND THEN RAISE EXCEPTION 'active_term_registration_required'; END IF;

    v_units := public.fn_fuhe_session_point_units(v_session.start_at, v_session.end_at);
    IF v_units IS NULL THEN RAISE EXCEPTION 'unsupported_session_duration'; END IF;

    INSERT INTO public.session_capacity_leaves VALUES (p_session_id, v_registration)
    ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RAISE EXCEPTION 'existing_leave_requires_reconciliation'; END IF;
    INSERT INTO public.leave_point_grants
      (student_id, venue_id, term_id, class_session_id, registration_id, granted_units, remaining_units)
    VALUES (v_student, v_class.venue_id, v_class.term_id, p_session_id, v_registration, v_units, v_units)
    RETURNING * INTO v_grant;

    INSERT INTO public.audit_logs (actor_id, actor_role, action, entity_type, entity_id, after_data)
    VALUES (v_student, 'student', 'term_session_leave', 'class_sessions', p_session_id,
      jsonb_build_object('registration_id', v_registration, 'grant_id', v_grant.id));
  END IF;

  RETURN jsonb_build_object('grant_id', v_grant.id, 'points', v_grant.granted_units / 2.0);
END;
$$;

CREATE FUNCTION public.rpc_reserve_session_makeup(p_session_id uuid, p_request_key uuid)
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
    WHERE id = v_class.venue_id AND leave_makeup_enabled AND business_mode = 'self_operated'
  ) THEN RAISE EXCEPTION 'session_not_available'; END IF;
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

CREATE FUNCTION public.rpc_cancel_session_makeup(p_booking_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_booking public.makeup_bookings%ROWTYPE;
  v_session public.class_sessions%ROWTYPE;
  v_now timestamptz;
BEGIN
  SELECT * INTO v_booking FROM public.makeup_bookings
  WHERE id = p_booking_id AND student_id = v_student;
  IF NOT FOUND THEN RAISE EXCEPTION 'makeup_booking_not_found'; END IF;

  v_session := public.fn_lock_fuhe_point_session(v_booking.class_session_id, v_student);
  SELECT * INTO STRICT v_booking FROM public.makeup_bookings WHERE id = p_booking_id;
  IF v_booking.cancelled_at IS NOT NULL THEN RETURN; END IF;

  v_now := clock_timestamp();
  IF v_now >= v_booking.cancel_deadline OR NOT
    public.fn_session_action_before_cutoff('makeup_cancel', v_session.start_at, v_now) THEN
    RAISE EXCEPTION 'makeup_cancellation_closed';
  END IF;

  DELETE FROM public.session_capacity_makeups
  WHERE class_session_id = v_booking.class_session_id AND student_id = v_student;
  IF NOT FOUND THEN RAISE EXCEPTION 'makeup_capacity_record_missing'; END IF;

  UPDATE public.leave_point_grants g SET remaining_units = g.remaining_units + a.units
  FROM public.makeup_point_allocations a
  WHERE a.booking_id = p_booking_id AND a.grant_id = g.id;
  UPDATE public.makeup_bookings SET cancelled_at = v_now WHERE id = p_booking_id;
END;
$$;

-- The point deductions remain in force after cutoff regardless of attendance.
CREATE FUNCTION public.rpc_get_session_makeup_status(p_booking_id uuid)
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE
    WHEN b.cancelled_at IS NOT NULL THEN 'cancelled'
    WHEN statement_timestamp() >= least(b.cancel_deadline, s.start_at - interval '90 minutes') THEN 'used'
    ELSE 'reserved'
  END
  FROM public.makeup_bookings b JOIN public.class_sessions s ON s.id = b.class_session_id
  WHERE b.id = p_booking_id AND b.student_id = auth.uid();
$$;

REVOKE ALL ON FUNCTION public.rpc_submit_term_session_leave(uuid),
  public.rpc_reserve_session_makeup(uuid, uuid), public.rpc_cancel_session_makeup(uuid),
  public.rpc_get_session_makeup_status(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_submit_term_session_leave(uuid),
  public.rpc_reserve_session_makeup(uuid, uuid), public.rpc_cancel_session_makeup(uuid),
  public.rpc_get_session_makeup_status(uuid) TO authenticated;
