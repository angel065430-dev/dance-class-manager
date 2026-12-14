CREATE FUNCTION public.rpc_admin_cancel_paid_term_registration(p_registration_id uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_registration public.registrations%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_reason text := btrim(p_reason);
  v_class_id uuid;
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF v_reason IS NULL OR length(v_reason) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'cancellation_reason_required';
  END IF;
  SELECT class_id INTO v_class_id FROM public.registrations WHERE id = p_registration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'registration_not_found'; END IF;
  PERFORM public.fn_lock_session_capacity_class(v_class_id);
  SELECT * INTO STRICT v_registration FROM public.registrations WHERE id = p_registration_id FOR UPDATE;
  IF v_registration.class_id <> v_class_id OR v_registration.registration_type <> 'full_term' THEN
    RAISE EXCEPTION 'unsupported_registration_type';
  END IF;
  IF v_registration.status = 'cancelled'
     AND v_registration.cancelled_reason = 'admin_cancelled_after_payment' THEN RETURN; END IF;
  IF v_registration.status <> 'active' THEN RAISE EXCEPTION 'registration_not_active'; END IF;
  SELECT * INTO STRICT v_order FROM public.orders WHERE id = v_registration.order_id FOR UPDATE;
  IF v_order.payment_status <> 'paid' OR v_order.status <> 'confirmed' THEN
    RAISE EXCEPTION 'paid_term_registration_required';
  END IF;
  PERFORM 1 FROM public.profiles WHERE id = v_registration.student_id FOR NO KEY UPDATE;
  IF EXISTS (SELECT 1 FROM public.leave_point_grants WHERE registration_id = p_registration_id)
    OR EXISTS (SELECT 1 FROM public.session_capacity_leaves WHERE registration_id = p_registration_id)
    OR EXISTS (
      SELECT 1 FROM public.makeup_bookings b JOIN public.class_sessions s ON s.id = b.class_session_id
      WHERE b.student_id = v_registration.student_id AND s.class_id = v_class_id
        AND b.cancelled_at IS NULL
    ) THEN
    RAISE EXCEPTION 'paid_registration_has_leave_or_makeup';
  END IF;
  UPDATE public.registrations
  SET status = 'cancelled', cancelled_at = clock_timestamp(), cancelled_reason = 'admin_cancelled_after_payment'
  WHERE id = p_registration_id;
  INSERT INTO public.audit_logs (actor_id, actor_role, action, entity_type, entity_id, reason, after_data)
  VALUES (auth.uid(), 'admin', 'registration_cancel', 'registrations', p_registration_id, v_reason,
    jsonb_build_object('class_id', v_class_id, 'order_id', v_registration.order_id, 'status', 'cancelled',
      'reason', 'admin_cancelled_after_payment'));
END;
$$;
REVOKE ALL ON FUNCTION public.rpc_admin_cancel_paid_term_registration(uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_cancel_paid_term_registration(uuid,text) TO authenticated;
