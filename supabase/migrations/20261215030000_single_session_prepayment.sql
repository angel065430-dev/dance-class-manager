ALTER TABLE public.classes ADD COLUMN single_session_prepay boolean NOT NULL DEFAULT false;
ALTER TABLE public.orders ADD COLUMN single_prepay_line_only boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.fn_class_single_session_payment_window(
  p_class public.classes, p_start_at timestamptz, p_checked_at timestamptz
)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$
  SELECT CASE
    WHEN NOT public.fn_session_action_before_cutoff('single_register', p_start_at, p_checked_at) THEN 'closed'
    WHEN (p_class).single_session_prepay THEN
      CASE WHEN (p_class).single_session_opening_mode = 'immediate'
        OR ((p_class).single_session_opening_mode = 'scheduled'
          AND p_checked_at >= (p_class).single_session_opens_at)
        OR ((p_class).single_session_opening_mode = 'standard'
          AND p_checked_at >= p_start_at - interval '36 hours')
      THEN CASE WHEN p_checked_at <= p_start_at - interval '24 hours' THEN 'bank_transfer' ELSE 'line_pay' END
      ELSE 'closed' END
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
  v_checked_at timestamptz;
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

  v_checked_at := clock_timestamp();
  v_payment_window := public.fn_class_single_session_payment_window(
    v_class, v_session.start_at, v_checked_at
  );
  IF v_payment_window = 'closed' THEN
    RAISE EXCEPTION 'single_session_registration_closed';
  END IF;
  IF (v_payment_window IN ('bank_transfer', 'line_pay')) <> (p_payment_option IN ('prepaid', 'bank_transfer')) THEN
    RAISE EXCEPTION 'single_session_payment_method_not_available';
  END IF;

  -- Enable transfers only once reporting and automatic expiry/release are atomic.
  IF v_payment_window = 'bank_transfer' AND NOT v_class.single_session_prepay THEN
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
    student_id, venue_id, subtotal_amount, total_amount, payment_method, payment_due_at, single_prepay_line_only
  ) VALUES (
    v_student_id, v_class.venue_id, v_class.single_session_price, v_class.single_session_price,
    CASE WHEN NOT v_class.single_session_prepay THEN p_payment_option END,
    CASE WHEN v_class.single_session_prepay THEN v_checked_at +
      CASE WHEN v_payment_window = 'line_pay' THEN interval '60 minutes' ELSE interval '24 hours' END END,
    v_payment_window = 'line_pay'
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

DROP FUNCTION public.rpc_get_open_single_session_options();
CREATE FUNCTION public.rpc_get_open_single_session_options()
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
         (SELECT count(*)::integer FROM public.single_session_no_shows n
          WHERE n.student_id = auth.uid()), c.single_session_prepay, opening.payment_window = 'line_pay'
  FROM public.class_sessions s
  JOIN public.classes c ON c.id = s.class_id
  JOIN public.venues v ON v.id = c.venue_id
  CROSS JOIN LATERAL (SELECT public.fn_class_single_session_payment_window(c, s.start_at, statement_timestamp()) AS payment_window) opening
  WHERE auth.uid() IS NOT NULL
    AND s.status = 'scheduled' AND c.is_active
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
GRANT EXECUTE ON FUNCTION public.rpc_get_open_single_session_options() TO authenticated;

-- Do not confirm an unreported payment after its reserved seat has expired.
CREATE FUNCTION public.trg_guard_expired_single_payment()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp
AS $$
BEGIN
  IF OLD.single_prepay_line_only AND NEW.payment_method IS DISTINCT FROM OLD.payment_method
     AND NEW.payment_method IS DISTINCT FROM 'line_pay' THEN
    RAISE EXCEPTION 'single_session_line_pay_required';
  END IF;
  IF OLD.payment_due_at IS NOT NULL AND OLD.payment_method IS NULL
     AND OLD.payment_due_at <= clock_timestamp() AND NEW.payment_status = 'paid'
     AND EXISTS (SELECT 1 FROM public.registrations
       WHERE order_id = OLD.id AND registration_type = 'single_session') THEN
    RAISE EXCEPTION 'payment_deadline_passed';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_guard_expired_single_payment BEFORE UPDATE OF payment_status, payment_method ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.trg_guard_expired_single_payment();

CREATE FUNCTION public.fn_expire_unreported_single_payments()
RETURNS void LANGUAGE plpgsql SET search_path = public, pg_temp
AS $$
DECLARE
  v_candidate record;
BEGIN
  FOR v_candidate IN
    SELECT r.id, r.class_id, r.order_id
    FROM public.registrations r JOIN public.orders o ON o.id = r.order_id
    WHERE r.status = 'active' AND r.registration_type = 'single_session'
      AND o.status = 'confirmed' AND o.payment_status = 'pending'
      AND o.payment_method IS NULL AND o.payment_due_at <= clock_timestamp()
    ORDER BY r.class_id, r.id
  LOOP
    PERFORM public.fn_lock_session_capacity_class(v_candidate.class_id);
    PERFORM 1 FROM public.registrations WHERE id = v_candidate.id AND status = 'active' FOR UPDATE;
    IF NOT FOUND THEN CONTINUE; END IF;

    UPDATE public.orders SET status = 'cancelled'
    WHERE id = v_candidate.order_id AND status = 'confirmed' AND payment_status = 'pending'
      AND payment_method IS NULL AND payment_due_at <= clock_timestamp();
    IF NOT FOUND THEN CONTINUE; END IF;

    UPDATE public.registrations SET status = 'cancelled', cancelled_at = clock_timestamp(),
      cancelled_reason = 'single_payment_expired'
    WHERE id = v_candidate.id;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_expire_unreported_single_payments()
  FROM PUBLIC, anon, authenticated, service_role;

CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule('expire-unreported-single-payments', '* * * * *',
  'SELECT public.fn_expire_unreported_single_payments()');
