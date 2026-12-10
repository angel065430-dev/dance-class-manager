ALTER TABLE public.class_sessions
  ADD COLUMN original_session_date date,
  ADD COLUMN postponement_pending boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT class_sessions_pending_postponement_check CHECK (
    NOT postponement_pending OR (status = 'cancelled' AND original_session_date IS NOT NULL)
  );

CREATE FUNCTION public.rpc_admin_get_session_postponement_impact(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.class_sessions WHERE id = p_session_id) THEN
    RAISE EXCEPTION 'session_not_found' USING ERRCODE = 'P0002';
  END IF;
  RETURN jsonb_build_object(
    'leave_count', (SELECT count(*) FROM (
      SELECT registration_id FROM public.session_capacity_leaves WHERE class_session_id = p_session_id
      UNION
      SELECT registration_id FROM public.leave_point_grants WHERE class_session_id = p_session_id
    ) leaves),
    'makeup_count', (SELECT count(*) FROM (
      SELECT student_id FROM public.session_capacity_makeups WHERE class_session_id = p_session_id
      UNION
      SELECT student_id FROM public.makeup_bookings WHERE class_session_id = p_session_id
    ) makeups),
    'single_count', (SELECT count(*) FROM public.registrations
      WHERE class_session_id = p_session_id AND registration_type = 'single_session')
  );
END;
$$;

CREATE FUNCTION public.trg_check_session_postponement()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_impact jsonb;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  PERFORM 1 FROM public.classes WHERE id = OLD.class_id FOR NO KEY UPDATE NOWAIT;

  IF OLD.original_session_date IS NOT NULL AND NEW.original_session_date IS DISTINCT FROM OLD.original_session_date THEN
    RAISE EXCEPTION 'session_original_date_immutable';
  END IF;
  IF NOT (
    (NOT OLD.postponement_pending AND NEW.postponement_pending AND OLD.status = 'scheduled'
      AND NEW.status = 'cancelled' AND NEW.original_session_date = coalesce(OLD.original_session_date, OLD.session_date)
      AND (NEW.session_date, NEW.start_at, NEW.end_at) = (OLD.session_date, OLD.start_at, OLD.end_at))
    OR
    (OLD.postponement_pending AND NOT NEW.postponement_pending AND NEW.status = 'scheduled'
      AND NEW.session_date > OLD.session_date)
  ) OR NEW.class_id <> OLD.class_id THEN
    RAISE EXCEPTION 'invalid_session_postponement_transition';
  END IF;

  v_impact := public.rpc_admin_get_session_postponement_impact(OLD.id);
  IF (v_impact->>'leave_count')::int + (v_impact->>'makeup_count')::int + (v_impact->>'single_count')::int > 0 THEN
    RAISE EXCEPTION 'session_postponement_has_records';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.trg_check_session_postponement() FROM PUBLIC;
CREATE TRIGGER trg_check_session_postponement
BEFORE UPDATE ON public.class_sessions
FOR EACH ROW WHEN (
  OLD.postponement_pending IS DISTINCT FROM NEW.postponement_pending
  OR OLD.original_session_date IS DISTINCT FROM NEW.original_session_date
  OR (OLD.postponement_pending AND (OLD.status, OLD.class_id, OLD.session_date, OLD.start_at, OLD.end_at)
      IS DISTINCT FROM (NEW.status, NEW.class_id, NEW.session_date, NEW.start_at, NEW.end_at))
)
EXECUTE FUNCTION public.trg_check_session_postponement();

CREATE FUNCTION public.rpc_admin_postpone_session(
  p_session_id uuid, p_updated_at timestamptz, p_date date DEFAULT NULL,
  p_start time DEFAULT NULL, p_end time DEFAULT NULL
)
RETURNS public.class_sessions
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_class_id uuid;
  v_session public.class_sessions%ROWTYPE;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT class_id INTO v_class_id FROM public.class_sessions WHERE id = p_session_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'session_not_found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.fn_lock_session_capacity_class(v_class_id);
  SELECT * INTO v_session FROM public.class_sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND OR v_session.class_id <> v_class_id OR v_session.updated_at IS DISTINCT FROM p_updated_at THEN
    RAISE EXCEPTION 'session_changed';
  END IF;

  IF p_date IS NULL AND p_start IS NULL AND p_end IS NULL THEN
    UPDATE public.class_sessions SET
      status = 'cancelled', postponement_pending = true,
      original_session_date = coalesce(original_session_date, session_date)
    WHERE id = p_session_id RETURNING * INTO v_session;
  ELSE
    IF NOT v_session.postponement_pending OR p_date IS NULL OR p_date <= v_session.session_date
      OR NOT isfinite(p_date) OR p_start IS NULL OR p_end IS NULL OR p_end <= p_start
      OR (p_date + p_start) AT TIME ZONE 'Asia/Taipei' <= clock_timestamp() THEN
      RAISE EXCEPTION 'invalid_postponement_date_or_time';
    END IF;
    IF EXISTS (SELECT 1 FROM public.class_sessions
      WHERE class_id = v_class_id AND id <> p_session_id
        AND (session_date = p_date OR original_session_date = p_date)) THEN
      RAISE EXCEPTION 'session_postponement_date_occupied';
    END IF;
    UPDATE public.class_sessions SET
      session_date = p_date, start_at = (p_date + p_start) AT TIME ZONE 'Asia/Taipei',
      end_at = (p_date + p_end) AT TIME ZONE 'Asia/Taipei',
      status = 'scheduled', postponement_pending = false
    WHERE id = p_session_id RETURNING * INTO v_session;
  END IF;
  RETURN v_session;
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_get_session_postponement_impact(uuid),
  public.rpc_admin_postpone_session(uuid,timestamptz,date,time,time) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_get_session_postponement_impact(uuid),
  public.rpc_admin_postpone_session(uuid,timestamptz,date,time,time) TO authenticated;

CREATE OR REPLACE FUNCTION public.rpc_generate_class_sessions(
  p_class_id uuid
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_class public.classes%ROWTYPE;
  v_term public.terms%ROWTYPE;
  v_date date;
  v_count integer := 0;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'admin_required';
  END IF;

  SELECT *
  INTO v_class
  FROM public.classes
  WHERE id = p_class_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'class_not_found';
  END IF;

  SELECT *
  INTO v_term
  FROM public.terms
  WHERE id = v_class.term_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'term_not_found';
  END IF;

  PERFORM public.fn_lock_session_capacity_class(p_class_id);

  FOR v_date IN
    SELECT d::date
    FROM generate_series(
      v_term.start_date::timestamp,
      v_term.end_date::timestamp,
      interval '1 day'
    ) AS d
    WHERE EXTRACT(DOW FROM d)::integer = ANY(v_class.weekdays)
    ORDER BY d
  LOOP
    -- An existing session owns both its current date and its original schedule slot.
    IF EXISTS (
      SELECT 1 FROM public.class_sessions
      WHERE class_id = p_class_id AND original_session_date IS NOT NULL
        AND (session_date = v_date OR original_session_date = v_date)
    ) THEN
      CONTINUE;
    END IF;
    INSERT INTO public.class_sessions (
      class_id,
      session_date,
      start_at,
      end_at,
      status,
      base_makeup_capacity
    )
    VALUES (
      v_class.id,
      v_date,
      (v_date + v_class.start_time) AT TIME ZONE 'Asia/Taipei',
      (v_date + v_class.end_time) AT TIME ZONE 'Asia/Taipei',
      'scheduled',
      v_class.default_base_makeup_capacity
    )
    ON CONFLICT (class_id, session_date)
    DO UPDATE SET
      start_at = EXCLUDED.start_at,
      end_at = EXCLUDED.end_at,
      base_makeup_capacity = EXCLUDED.base_makeup_capacity;

    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$$;
