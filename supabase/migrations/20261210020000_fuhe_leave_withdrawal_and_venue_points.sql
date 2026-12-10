-- Point units are half-points. NULL class settings retain the existing duration defaults.
ALTER TABLE public.classes ADD COLUMN makeup_point_units integer
  CHECK (makeup_point_units > 0);
ALTER TABLE public.venues ADD COLUMN leave_point_latest_makeup_date date
  CHECK (isfinite(leave_point_latest_makeup_date));

ALTER TABLE public.leave_point_grants
  DROP CONSTRAINT leave_point_grants_granted_units_check,
  DROP CONSTRAINT leave_point_grants_class_session_id_registration_id_key,
  DROP CONSTRAINT leave_point_grants_class_session_id_registration_id_fkey,
  ADD COLUMN expires_on date,
  ADD COLUMN withdrawn_at timestamptz,
  ADD COLUMN request_key uuid,
  ADD CONSTRAINT leave_point_grants_positive CHECK (granted_units > 0),
  ADD CONSTRAINT leave_point_grants_withdrawn_balance CHECK (withdrawn_at IS NULL OR remaining_units = 0),
  ADD FOREIGN KEY (class_session_id) REFERENCES public.class_sessions(id),
  ADD FOREIGN KEY (registration_id) REFERENCES public.registrations(id);

CREATE UNIQUE INDEX ux_leave_point_grants_active
  ON public.leave_point_grants(class_session_id, registration_id) WHERE withdrawn_at IS NULL;
CREATE UNIQUE INDEX ux_leave_point_grants_request
  ON public.leave_point_grants(student_id, request_key) WHERE request_key IS NOT NULL;
ALTER TABLE public.makeup_bookings DROP CONSTRAINT makeup_bookings_cost_units_check,
  ADD CHECK (cost_units > 0);
CREATE INDEX idx_leave_point_grants_venue_wallet ON public.leave_point_grants(student_id, venue_id, id)
  WHERE withdrawn_at IS NULL AND remaining_units > 0;

DROP FUNCTION public.rpc_submit_term_session_leave(uuid);
CREATE FUNCTION public.rpc_submit_term_session_leave(p_session_id uuid, p_request_key uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_session public.class_sessions%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_venue public.venues%ROWTYPE;
  v_registration uuid;
  v_grant public.leave_point_grants%ROWTYPE;
  v_units integer;
  v_now timestamptz;
  v_expiry date;
BEGIN
  v_session := public.fn_lock_fuhe_point_session(p_session_id, v_student);
  IF p_request_key IS NOT NULL THEN
    SELECT * INTO v_grant FROM public.leave_point_grants
    WHERE student_id = v_student AND request_key = p_request_key;
    IF FOUND THEN
      IF v_grant.class_session_id <> p_session_id THEN RAISE EXCEPTION 'idempotency_key_conflict'; END IF;
      IF v_grant.withdrawn_at IS NOT NULL THEN RAISE EXCEPTION 'leave_already_withdrawn'; END IF;
      RETURN jsonb_build_object('grant_id', v_grant.id, 'points', v_grant.granted_units / 2.0);
    END IF;
  END IF;

  SELECT * INTO v_grant FROM public.leave_point_grants
  WHERE class_session_id = p_session_id AND student_id = v_student AND withdrawn_at IS NULL;
  IF FOUND THEN
    IF p_request_key IS NOT NULL THEN
      IF v_grant.request_key IS NOT NULL THEN RAISE EXCEPTION 'leave_already_submitted'; END IF;
      UPDATE public.leave_point_grants SET request_key = p_request_key WHERE id = v_grant.id;
    END IF;
    RETURN jsonb_build_object('grant_id', v_grant.id, 'points', v_grant.granted_units / 2.0);
  END IF;
  IF p_request_key IS NULL AND EXISTS (
    SELECT 1 FROM public.leave_point_grants WHERE student_id = v_student AND class_session_id = p_session_id
  ) THEN RAISE EXCEPTION 'leave_request_key_required'; END IF;

  SELECT * INTO STRICT v_class FROM public.classes WHERE id = v_session.class_id;
  SELECT * INTO STRICT v_venue FROM public.venues WHERE id = v_class.venue_id;
  IF v_session.status <> 'scheduled' OR NOT v_venue.leave_makeup_enabled
     OR v_venue.business_mode <> 'self_operated' THEN RAISE EXCEPTION 'session_not_available'; END IF;
  v_now := clock_timestamp();
  IF NOT public.fn_session_action_before_cutoff('term_leave', v_session.start_at, v_now)
  THEN RAISE EXCEPTION 'term_leave_closed'; END IF;
  SELECT id INTO v_registration FROM public.registrations
  WHERE class_id = v_class.id AND term_id = v_class.term_id AND student_id = v_student
    AND registration_type = 'full_term' AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'active_term_registration_required'; END IF;

  v_units := coalesce(v_class.makeup_point_units, public.fn_fuhe_session_point_units(v_session.start_at, v_session.end_at));
  IF v_units IS NULL THEN RAISE EXCEPTION 'unsupported_session_duration'; END IF;
  IF v_venue.leave_point_latest_makeup_date IS NOT NULL THEN
    v_expiry := least(
      ((v_now AT TIME ZONE 'Asia/Taipei')::date + interval '1 month')::date,
      v_venue.leave_point_latest_makeup_date
    );
  END IF;
  INSERT INTO public.session_capacity_leaves VALUES (p_session_id, v_registration)
    ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN RAISE EXCEPTION 'existing_leave_requires_reconciliation'; END IF;
  INSERT INTO public.leave_point_grants(student_id,venue_id,term_id,class_session_id,registration_id,
      granted_units,remaining_units,expires_on,request_key)
  VALUES(v_student,v_class.venue_id,v_class.term_id,p_session_id,v_registration,v_units,v_units,v_expiry,p_request_key)
  RETURNING * INTO v_grant;
  INSERT INTO public.audit_logs(actor_id,actor_role,action,entity_type,entity_id,after_data)
  VALUES(v_student,'student','term_session_leave','class_sessions',p_session_id,
    jsonb_build_object('registration_id',v_registration,'grant_id',v_grant.id));
  RETURN jsonb_build_object('grant_id', v_grant.id, 'points', v_grant.granted_units / 2.0);
END;
$$;

CREATE FUNCTION public.rpc_withdraw_term_session_leave(p_grant_id bigint)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_grant public.leave_point_grants%ROWTYPE;
  v_session public.class_sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_grant FROM public.leave_point_grants WHERE id=p_grant_id AND student_id=v_student;
  IF NOT FOUND THEN RAISE EXCEPTION 'leave_not_found'; END IF;
  v_session := public.fn_lock_fuhe_point_session(v_grant.class_session_id, v_student);
  SELECT * INTO STRICT v_grant FROM public.leave_point_grants WHERE id=p_grant_id;
  IF v_grant.withdrawn_at IS NOT NULL THEN RETURN; END IF;
  IF v_session.status <> 'scheduled' OR NOT EXISTS(
    SELECT 1 FROM public.registrations WHERE id=v_grant.registration_id AND status='active'
  ) THEN RAISE EXCEPTION 'session_not_available'; END IF;
  IF NOT public.fn_session_action_before_cutoff('term_leave',v_session.start_at,clock_timestamp())
  THEN RAISE EXCEPTION 'term_leave_closed'; END IF;
  IF v_grant.remaining_units <> v_grant.granted_units THEN RAISE EXCEPTION 'leave_points_already_spent'; END IF;

  IF EXISTS (SELECT 1 FROM public.session_capacity_makeups
      WHERE class_session_id=v_session.id AND student_id=v_student)
     OR EXISTS (SELECT 1 FROM public.registrations
      WHERE class_session_id=v_session.id AND student_id=v_student AND status='active') THEN
    RAISE EXCEPTION 'student_already_has_session_seat';
  END IF;
  -- The existing capacity trigger rejects a full session under the same class lock.
  DELETE FROM public.session_capacity_leaves WHERE class_session_id=v_grant.class_session_id
    AND registration_id=v_grant.registration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'leave_capacity_record_missing'; END IF;
  UPDATE public.leave_point_grants SET remaining_units=0,withdrawn_at=clock_timestamp()
  WHERE id=p_grant_id;
  INSERT INTO public.audit_logs(actor_id,actor_role,action,entity_type,entity_id,after_data)
  VALUES(v_student,'student','term_session_leave_withdrawn','class_sessions',v_session.id,
    jsonb_build_object('registration_id',v_grant.registration_id,'grant_id',p_grant_id));
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_submit_term_session_leave(uuid,uuid),
  public.rpc_withdraw_term_session_leave(bigint) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_submit_term_session_leave(uuid,uuid),
  public.rpc_withdraw_term_session_leave(bigint) TO authenticated;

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
      AND (r.class_session_id = p_session_id OR r.registration_type = 'full_term')
  ) THEN RAISE EXCEPTION 'student_already_has_session_seat'; END IF;

  v_cost := coalesce(v_class.makeup_point_units, public.fn_fuhe_session_point_units(v_session.start_at, v_session.end_at));
  v_makeup_day := (v_session.start_at AT TIME ZONE 'Asia/Taipei')::date;
  IF v_cost IS NULL THEN RAISE EXCEPTION 'unsupported_session_duration'; END IF;
  IF (SELECT coalesce(sum(remaining_units), 0) FROM public.leave_point_grants
      WHERE student_id = v_student AND venue_id = v_class.venue_id
        AND withdrawn_at IS NULL AND remaining_units > 0
        AND (expires_on IS NULL OR expires_on >= v_makeup_day)) < v_cost THEN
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

CREATE OR REPLACE FUNCTION public.rpc_submit_single_session_registration(
  p_session_id uuid,
  p_payment_option text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student_id uuid := auth.uid();
  v_action constant text := 'submit_single_session_registration';
  v_key_value text;
  v_request_hash text;
  v_key public.idempotency_keys%ROWTYPE;
  v_class_id uuid;
  v_session public.class_sessions%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_registration_id uuid;
  v_payment_window text;
  v_result jsonb;
BEGIN
  IF v_student_id IS NULL THEN
    RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
  END IF;

  IF p_session_id IS NULL OR p_payment_option IS NULL
     OR p_payment_option NOT IN ('prepaid', 'bank_transfer', 'cash_on_site', 'line_pay_on_site')
     OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'invalid_single_session_request' USING ERRCODE = '22023';
  END IF;

  v_key_value := 'single_session:' || p_idempotency_key;
  v_request_hash := p_session_id::text || ':' || p_payment_option;

  INSERT INTO public.idempotency_keys (key, user_id, action_type, request_hash, status, expires_at)
  VALUES (v_key_value, v_student_id, v_action, v_request_hash, 'processing', now() + interval '24 hours')
  ON CONFLICT (key) DO NOTHING
  RETURNING * INTO v_key;

  IF NOT FOUND THEN
    SELECT * INTO STRICT v_key FROM public.idempotency_keys
    WHERE key = v_key_value FOR UPDATE;

    IF v_key.user_id <> v_student_id THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    IF v_key.action_type <> v_action OR v_key.request_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'idempotency_key_conflict';
    END IF;
    IF v_key.status = 'completed' THEN
      RETURN v_key.response_snapshot;
    END IF;
    RAISE EXCEPTION 'idempotency_key_unavailable';
  END IF;

  SELECT class_id INTO v_class_id FROM public.class_sessions WHERE id = p_session_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'single_session_not_open';
  END IF;

  PERFORM public.fn_lock_session_capacity_class(v_class_id);
  SELECT * INTO v_session FROM public.class_sessions
  WHERE id = p_session_id AND class_id = v_class_id FOR SHARE;
  IF NOT FOUND OR v_session.status <> 'scheduled' THEN
    RAISE EXCEPTION 'single_session_not_open';
  END IF;

  SELECT * INTO STRICT v_class FROM public.classes WHERE id = v_class_id;
  IF NOT v_class.is_active OR NOT v_class.single_session_enabled
     OR v_class.business_mode <> 'self_operated' OR v_class.single_session_price IS NULL THEN
    RAISE EXCEPTION 'single_session_not_open';
  END IF;
  PERFORM 1 FROM public.venues
  WHERE id = v_class.venue_id AND business_mode = 'self_operated'
    AND is_active AND is_public AND single_session_registration_enabled
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'single_session_not_open';
  END IF;

  v_payment_window := public.fn_single_session_payment_window(v_session.start_at, clock_timestamp());
  IF v_payment_window = 'closed' THEN
    RAISE EXCEPTION 'single_session_registration_closed';
  END IF;
  IF (v_payment_window = 'bank_transfer') <> (p_payment_option IN ('prepaid', 'bank_transfer')) THEN
    RAISE EXCEPTION 'single_session_payment_method_not_available';
  END IF;

  -- Enable transfers only once reporting and automatic expiry/release are atomic.
  IF v_payment_window = 'bank_transfer' THEN
    RAISE EXCEPTION 'single_session_bank_transfer_disabled';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.registrations r
    WHERE r.student_id = v_student_id AND r.status = 'active'
      AND (r.registration_type = 'full_term' AND r.class_id = v_class.id
        OR r.class_session_id = p_session_id)
  ) THEN
    RAISE EXCEPTION 'single_session_already_registered';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.session_capacity_makeups m
    WHERE m.class_session_id = p_session_id AND m.student_id = v_student_id
  ) THEN RAISE EXCEPTION 'student_already_has_session_seat'; END IF;
  IF public.fn_session_seat_balance(p_session_id) <= 0 THEN
    RAISE EXCEPTION 'session_capacity_full';
  END IF;

  INSERT INTO public.orders (
    student_id, venue_id, subtotal_amount, total_amount, payment_method
  ) VALUES (
    v_student_id, v_class.venue_id, v_class.single_session_price, v_class.single_session_price,
    p_payment_option
  ) RETURNING * INTO v_order;

  INSERT INTO public.registrations (
    student_id, class_id, term_id, order_id, class_session_id, registration_type
  ) VALUES (
    v_student_id, v_class_id, v_class.term_id, v_order.id, p_session_id, 'single_session'
  ) RETURNING id INTO v_registration_id;

  v_result := jsonb_build_object(
    'success', true, 'registration_id', v_registration_id, 'class_session_id', p_session_id,
    'order_id', v_order.id, 'total_amount', v_order.total_amount,
    'payment_option', p_payment_option, 'payment_status', v_order.payment_status,
    'payment_due_at', v_order.payment_due_at, 'on_site_payment_label', v_order.on_site_payment_label
  );

  INSERT INTO public.audit_logs (actor_id, actor_role, action, entity_type, entity_id, after_data)
  VALUES (v_student_id, 'student', 'registration_create', 'registrations', v_registration_id, v_result);

  UPDATE public.idempotency_keys SET status = 'completed', response_snapshot = v_result
  WHERE key = v_key_value;

  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_get_open_single_session_options()
RETURNS TABLE (
  session_id uuid, class_id uuid, class_name text, class_code text,
  venue_name text, session_date date, start_at timestamptz, end_at timestamptz,
  price numeric, remaining_seats integer, no_show_count integer
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT s.id, c.id, c.name, c.class_code, v.name, s.session_date,
         s.start_at, s.end_at, c.single_session_price,
         public.fn_session_remaining_seats(s.id),
         (SELECT count(*)::integer FROM public.single_session_no_shows n
          WHERE n.student_id = auth.uid())
  FROM public.class_sessions s
  JOIN public.classes c ON c.id = s.class_id
  JOIN public.venues v ON v.id = c.venue_id
  WHERE auth.uid() IS NOT NULL
    AND s.status = 'scheduled' AND c.is_active
    AND c.business_mode = 'self_operated'
    AND c.single_session_enabled AND c.single_session_price IS NOT NULL
    AND v.business_mode = 'self_operated' AND v.is_active AND v.is_public AND v.single_session_registration_enabled
    AND public.fn_single_session_payment_window(s.start_at, clock_timestamp()) = 'on_site'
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
    SELECT b.*,c.venue_id,c.term_id,c.name AS class_name,s.start_at,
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
    SELECT s.id AS session_id,c.venue_id,c.term_id,c.name AS class_name,s.start_at,
      s.start_at-interval '90 minutes' AS cutoff,
      cost.units/2.0 AS points,public.fn_session_remaining_seats(s.id) AS seats,
      (SELECT coalesce(sum(g.remaining_units),0)/2.0 FROM grants g
       WHERE g.venue_id=c.venue_id AND (g.expires_on IS NULL
         OR g.expires_on >= (s.start_at AT TIME ZONE 'Asia/Taipei')::date)) AS eligible_points
    FROM (SELECT DISTINCT venue_id FROM base_scopes) q
    JOIN public.venues v ON v.id=q.venue_id AND v.makeup_booking_enabled
    JOIN public.classes c ON c.venue_id=q.venue_id
    JOIN public.class_sessions s ON s.class_id=c.id
    CROSS JOIN LATERAL (SELECT coalesce(c.makeup_point_units,
       public.fn_fuhe_session_point_units(s.start_at,s.end_at)) AS units) cost
    WHERE s.status='scheduled' AND public.fn_is_class_public(c.id)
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
    'leaves',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.start_at),'[]'::jsonb)
      FROM leaves l WHERE l.venue_id=q.venue_id AND l.term_id=q.term_id),
    'candidates',(SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.start_at),'[]'::jsonb)
      FROM candidates c WHERE c.venue_id=q.venue_id AND c.term_id=q.term_id),
    'bookings',(SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',b.id,'class_session_id',b.class_session_id,'class_name',b.class_name,'start_at',b.start_at,
      'cutoff',b.cutoff,'points',b.cost_units/2.0,'status',CASE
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
