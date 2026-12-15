ALTER TABLE public.classes
  ADD COLUMN single_session_opening_mode text NOT NULL DEFAULT 'standard',
  ADD COLUMN single_session_opens_at timestamptz,
  ADD CONSTRAINT classes_single_session_opening_check CHECK (
    (single_session_opening_mode IN ('standard', 'immediate') AND single_session_opens_at IS NULL)
    OR (single_session_opening_mode = 'scheduled' AND single_session_opens_at IS NOT NULL)
  );

CREATE FUNCTION public.fn_class_single_session_payment_window(
  p_class public.classes, p_start_at timestamptz, p_checked_at timestamptz
)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$
  SELECT CASE
    WHEN NOT public.fn_session_action_before_cutoff('single_register', p_start_at, p_checked_at) THEN 'closed'
    WHEN (p_class).single_session_opening_mode = 'immediate' THEN 'on_site'
    WHEN (p_class).single_session_opening_mode = 'scheduled' THEN
      CASE WHEN p_checked_at >= (p_class).single_session_opens_at THEN 'on_site' ELSE 'closed' END
    ELSE public.fn_single_session_payment_window(p_start_at, p_checked_at)
  END;
$$;

REVOKE ALL ON FUNCTION public.fn_class_single_session_payment_window(public.classes, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated;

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

  v_payment_window := public.fn_class_single_session_payment_window(v_class, v_session.start_at, clock_timestamp());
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
    AND public.fn_class_single_session_payment_window(c, s.start_at, clock_timestamp()) = 'on_site'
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
