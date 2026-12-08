-- Compare explicit instants so callers can check after locking and tests can
-- exercise equality without substituting a clock in the booking RPC.
CREATE FUNCTION public.fn_session_action_before_cutoff(
  p_action text, p_start_at timestamptz, p_checked_at timestamptz
)
RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT coalesce(p_checked_at < p_start_at - CASE p_action
    WHEN 'term_leave' THEN interval '2 hours'
    WHEN 'single_register' THEN interval '2 hours'
    WHEN 'single_on_site_cancel' THEN interval '2 hours'
    WHEN 'makeup_reserve' THEN interval '90 minutes'
    WHEN 'makeup_cancel' THEN interval '90 minutes'
  END, false);
$$;
CREATE FUNCTION public.fn_single_session_payment_window(
  p_start_at timestamptz, p_checked_at timestamptz
)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN NOT public.fn_session_action_before_cutoff('single_register', p_start_at, p_checked_at)
      THEN 'closed'
    WHEN p_checked_at <= p_start_at - interval '18 hours' THEN 'bank_transfer'
    ELSE 'on_site'
  END;
$$;
REVOKE ALL ON FUNCTION public.fn_session_action_before_cutoff(text, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.fn_single_session_payment_window(timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

ALTER TABLE public.orders
  DROP CONSTRAINT orders_payment_method_check,
  ADD CONSTRAINT orders_payment_method_check
    CHECK (payment_method IN ('bank_transfer', 'line_pay', 'cash_on_site', 'line_pay_on_site')),
  DROP CONSTRAINT orders_cash_on_site_payment_check,
  ADD CONSTRAINT orders_on_site_payment_check
    CHECK (payment_method NOT IN ('cash_on_site', 'line_pay_on_site')
           OR (payment_reference IS NULL AND payment_due_at IS NULL)),
  DROP COLUMN on_site_payment_label,
  ADD COLUMN on_site_payment_label text GENERATED ALWAYS AS (
    CASE WHEN payment_method IN ('cash_on_site', 'line_pay_on_site') THEN
      CASE payment_status WHEN 'paid' THEN '已付款' ELSE '現場待付款' END
    END
  ) STORED;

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
  IF NOT v_class.is_active OR NOT v_class.is_open_for_registration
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
    WHERE r.student_id = v_student_id AND r.class_session_id = p_session_id
      AND r.registration_type = 'single_session' AND r.status = 'active'
  ) THEN
    RAISE EXCEPTION 'single_session_already_registered';
  END IF;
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
CREATE OR REPLACE FUNCTION public.rpc_submit_payment_reference(
  p_order_id uuid,
  p_payment_method text,
  p_payment_reference text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student_id uuid;
  v_payment_status text;
  v_payment_method text;
  v_payment_due_at timestamptz;
BEGIN
  SELECT student_id, payment_status, payment_method, payment_due_at
  INTO v_student_id, v_payment_status, v_payment_method, v_payment_due_at
  FROM public.orders
  WHERE id = p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_student_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'forbidden';
  END IF;

  IF v_payment_status <> 'pending' THEN
    RAISE EXCEPTION 'payment_already_confirmed';
  END IF;

  IF v_payment_method = 'cash_on_site' THEN
    RAISE EXCEPTION 'on_site_cash_requires_admin_confirmation';
  END IF;
  IF v_payment_method = 'line_pay_on_site' THEN
    RAISE EXCEPTION 'on_site_line_pay_requires_admin_confirmation';
  END IF;
  IF v_payment_due_at IS NOT NULL AND clock_timestamp() >= v_payment_due_at THEN
    RAISE EXCEPTION 'payment_deadline_passed';
  END IF;

  IF p_payment_method IS NULL OR p_payment_method NOT IN ('bank_transfer', 'line_pay') THEN
    RAISE EXCEPTION 'invalid_payment_method';
  END IF;

  IF p_payment_method = 'bank_transfer' THEN
    IF p_payment_reference IS NULL
       OR p_payment_reference !~ '^[0-9]{5}$' THEN
      RAISE EXCEPTION 'invalid_payment_reference';
    END IF;
  END IF;

  UPDATE public.orders
  SET
    payment_method = p_payment_method,
    payment_reference =
      CASE
        WHEN p_payment_method = 'bank_transfer'
          THEN p_payment_reference
        ELSE NULL
      END
  WHERE id = p_order_id;
END;
$$;
