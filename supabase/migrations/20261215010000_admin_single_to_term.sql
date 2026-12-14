CREATE FUNCTION public.rpc_admin_convert_paid_single_to_term(
  p_registration_id uuid, p_balance_received boolean, p_expected_balance numeric
)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_source public.registrations%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_class_id uuid;
  v_order_id uuid;
  v_registration_id uuid;
  v_balance numeric;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF p_balance_received IS NULL THEN RAISE EXCEPTION 'payment_confirmation_required'; END IF;

  SELECT class_id INTO STRICT v_class_id FROM public.registrations WHERE id = p_registration_id;
  PERFORM public.fn_lock_session_capacity_class(v_class_id);
  SELECT * INTO STRICT v_source FROM public.registrations WHERE id = p_registration_id FOR UPDATE;
  IF v_source.status = 'cancelled' AND v_source.cancelled_reason = 'converted_to_full_term' THEN
    RAISE EXCEPTION 'already_converted';
  END IF;
  SELECT * INTO STRICT v_order FROM public.orders WHERE id = v_source.order_id FOR UPDATE;
  SELECT * INTO STRICT v_class FROM public.classes WHERE id = v_class_id;

  IF v_source.registration_type <> 'single_session' OR v_source.status <> 'active'
     OR v_order.payment_status <> 'paid' OR v_order.status <> 'confirmed'
     OR EXISTS (SELECT 1 FROM public.single_session_no_shows WHERE registration_id = v_source.id)
     OR EXISTS (SELECT 1 FROM public.registrations WHERE order_id = v_order.id AND id <> v_source.id)
     OR NOT EXISTS (
       SELECT 1 FROM public.class_sessions
       WHERE id = v_source.class_session_id AND status = 'scheduled'
     ) THEN
    RAISE EXCEPTION 'eligible_paid_single_required';
  END IF;

  IF NOT v_class.is_active OR v_class.full_term_price IS NULL
     OR v_order.total_amount > v_class.full_term_price THEN
    RAISE EXCEPTION 'term_price_unavailable';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.registrations
    WHERE student_id = v_source.student_id AND class_id = v_class_id AND status = 'active'
      AND id <> v_source.id
  ) OR EXISTS (
    SELECT 1 FROM public.makeup_bookings b JOIN public.class_sessions s ON s.id = b.class_session_id
    WHERE b.student_id = v_source.student_id AND s.class_id = v_class_id AND b.cancelled_at IS NULL
  ) THEN
    RAISE EXCEPTION 'conflicting_registration';
  END IF;

  IF (SELECT count(*) FROM public.registrations
      WHERE class_id = v_class_id AND registration_type = 'full_term' AND status = 'active') >= v_class.capacity
     OR EXISTS (
       SELECT 1 FROM public.class_sessions s
       WHERE s.class_id = v_class_id AND s.status = 'scheduled'
         AND (s.start_at >= clock_timestamp() OR s.id = v_source.class_session_id)
         AND public.fn_session_seat_balance(s.id) + (s.id = v_source.class_session_id)::int <= 0
     ) THEN
    RAISE EXCEPTION 'term_capacity_full';
  END IF;

  v_balance := v_class.full_term_price - v_order.total_amount;
  IF v_balance IS DISTINCT FROM p_expected_balance THEN
    RAISE EXCEPTION 'term_balance_changed';
  END IF;
  INSERT INTO public.orders (student_id, venue_id, subtotal_amount, total_amount, payment_status, paid_at)
  VALUES (v_source.student_id, v_class.venue_id, v_balance, v_balance,
    CASE WHEN p_balance_received OR v_balance = 0 THEN 'paid' ELSE 'pending' END,
    CASE WHEN p_balance_received OR v_balance = 0 THEN clock_timestamp() END)
  RETURNING id INTO v_order_id;

  UPDATE public.registrations
  SET status = 'cancelled', cancelled_reason = 'converted_to_full_term', cancelled_at = clock_timestamp()
  WHERE id = v_source.id;

  INSERT INTO public.registrations (student_id, class_id, term_id, order_id, registration_type)
  VALUES (v_source.student_id, v_class_id, v_class.term_id, v_order_id, 'full_term')
  RETURNING id INTO v_registration_id;

  INSERT INTO public.audit_logs (actor_id, actor_role, action, entity_type, entity_id, reason, after_data)
  VALUES (auth.uid(), 'admin', 'registration_convert', 'registrations', v_registration_id, '單堂轉期課',
    jsonb_build_object('source_registration_id', v_source.id, 'source_order_id', v_order.id,
      'term_order_id', v_order_id, 'term_price', v_class.full_term_price,
      'single_payment_credit', v_order.total_amount, 'balance', v_balance,
      'balance_received', p_balance_received OR v_balance = 0));
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_convert_paid_single_to_term(uuid,boolean,numeric)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_convert_paid_single_to_term(uuid,boolean,numeric) TO authenticated;
