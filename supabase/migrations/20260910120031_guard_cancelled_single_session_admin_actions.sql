CREATE OR REPLACE FUNCTION public.rpc_admin_mark_order_paid(
  p_order_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_status text;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden';
  END IF;

  FOR v_status IN
    SELECT s.status FROM public.registrations r
    JOIN public.class_sessions s ON s.id = r.class_session_id
    WHERE r.order_id = p_order_id AND r.registration_type = 'single_session'
    ORDER BY s.id FOR SHARE OF s
  LOOP
    IF v_status = 'cancelled' THEN
      RAISE EXCEPTION 'single_session_cancelled';
    END IF;
  END LOOP;

  UPDATE public.orders
  SET
    payment_status = 'paid',
    paid_at = now()
  WHERE id = p_order_id
    AND payment_status = 'pending';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found_or_already_paid';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.rpc_admin_confirm_single_session_no_show(p_registration_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin uuid := auth.uid();
  v_registration public.registrations%ROWTYPE;
  v_session public.class_sessions%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_count integer;
BEGIN
  IF v_admin IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_registration FROM public.registrations
  WHERE id = p_registration_id FOR UPDATE;
  IF NOT FOUND OR v_registration.registration_type <> 'single_session' THEN
    RAISE EXCEPTION 'single_session_registration_not_found';
  END IF;
  SELECT * INTO STRICT v_session FROM public.class_sessions
  WHERE id = v_registration.class_session_id FOR SHARE;
  IF v_session.status = 'cancelled' THEN
    RAISE EXCEPTION 'single_session_cancelled';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.single_session_no_shows
    WHERE registration_id = v_registration.id
  ) THEN
    SELECT count(*)::integer INTO v_count
    FROM public.single_session_no_shows
    WHERE student_id = v_registration.student_id;
    RETURN v_count;
  END IF;
  SELECT * INTO STRICT v_order FROM public.orders
  WHERE id = v_registration.order_id FOR UPDATE;
  IF v_registration.status <> 'active'
     OR v_order.payment_method <> 'line_pay_on_site'
     OR v_order.payment_status <> 'pending' THEN
    RAISE EXCEPTION 'single_session_not_active';
  END IF;
  IF clock_timestamp() < v_session.start_at THEN
    RAISE EXCEPTION 'no_show_confirmation_too_early';
  END IF;

  INSERT INTO public.single_session_no_shows(
    registration_id, student_id, confirmed_by
  ) VALUES (v_registration.id, v_registration.student_id, v_admin)
  ON CONFLICT (registration_id) DO NOTHING;

  IF FOUND THEN
    UPDATE public.registrations
    SET status = 'cancelled', cancelled_at = clock_timestamp(),
        cancelled_reason = 'admin_confirmed_no_show'
    WHERE id = v_registration.id AND status = 'active';
    UPDATE public.orders SET status = 'cancelled'
    WHERE id = v_registration.order_id AND payment_status = 'pending';
    INSERT INTO public.audit_logs(actor_id, actor_role, action, entity_type, entity_id, after_data)
    VALUES (v_admin, 'admin', 'single_session_no_show', 'registrations',
            v_registration.id, jsonb_build_object('student_id', v_registration.student_id));
  END IF;

  SELECT count(*)::integer INTO v_count
  FROM public.single_session_no_shows
  WHERE student_id = v_registration.student_id;
  RETURN v_count;
END;
$$;
