-- Complete the first on-site LINE Pay release without changing the already
-- verified shared-capacity and booking-window implementations.
CREATE TABLE public.single_session_no_shows (
  registration_id uuid PRIMARY KEY REFERENCES public.registrations(id) ON DELETE RESTRICT,
  student_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  confirmed_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  confirmed_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX idx_single_session_no_shows_student
  ON public.single_session_no_shows(student_id);

ALTER TABLE public.single_session_no_shows ENABLE ROW LEVEL SECURITY;
CREATE POLICY single_session_no_shows_select_own_or_admin
  ON public.single_session_no_shows FOR SELECT TO authenticated
  USING (student_id = auth.uid() OR public.is_admin());
REVOKE ALL ON public.single_session_no_shows FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.single_session_no_shows TO authenticated;

CREATE FUNCTION public.trg_reject_blocked_on_site_registration()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.registration_type = 'single_session' AND NEW.status = 'active'
     AND EXISTS (
       SELECT 1 FROM public.orders o
       WHERE o.id = NEW.order_id AND o.payment_method IS NOT NULL
         AND o.payment_method <> 'line_pay_on_site'
     ) THEN
    RAISE EXCEPTION 'single_session_payment_method_not_available';
  END IF;
  IF NEW.registration_type = 'single_session'
     AND NEW.status = 'active'
     AND EXISTS (
       SELECT 1 FROM public.orders o
       WHERE o.id = NEW.order_id AND o.payment_method = 'line_pay_on_site'
     )
     AND (
       SELECT count(*) FROM public.single_session_no_shows n
       WHERE n.student_id = NEW.student_id
     ) >= 2 THEN
    RAISE EXCEPTION 'on_site_payment_blocked_after_two_no_shows';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.trg_reject_blocked_on_site_registration() FROM PUBLIC;
CREATE TRIGGER trg_reject_blocked_on_site_registration
  BEFORE INSERT ON public.registrations
  FOR EACH ROW EXECUTE FUNCTION public.trg_reject_blocked_on_site_registration();

CREATE FUNCTION public.rpc_cancel_my_single_session_registration(p_registration_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_registration public.registrations%ROWTYPE;
  v_session public.class_sessions%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_now timestamptz := clock_timestamp();
BEGIN
  IF v_student IS NULL THEN
    RAISE EXCEPTION 'authentication_required' USING ERRCODE = '28000';
  END IF;

  SELECT * INTO v_registration FROM public.registrations
  WHERE id = p_registration_id;
  IF NOT FOUND OR v_registration.student_id <> v_student
     OR v_registration.registration_type <> 'single_session' THEN
    RAISE EXCEPTION 'single_session_registration_not_found';
  END IF;

  PERFORM public.fn_lock_session_capacity_class(v_registration.class_id);
  SELECT * INTO STRICT v_registration FROM public.registrations
  WHERE id = p_registration_id FOR UPDATE;
  SELECT * INTO STRICT v_session FROM public.class_sessions
  WHERE id = v_registration.class_session_id FOR SHARE;
  SELECT * INTO STRICT v_order FROM public.orders
  WHERE id = v_registration.order_id FOR UPDATE;

  IF v_registration.status <> 'active' THEN
    RAISE EXCEPTION 'single_session_already_cancelled';
  END IF;
  IF v_order.payment_method <> 'line_pay_on_site' OR v_order.payment_status <> 'pending' THEN
    RAISE EXCEPTION 'single_session_self_cancel_not_allowed';
  END IF;
  IF NOT public.fn_session_action_before_cutoff(
    'single_on_site_cancel', v_session.start_at, v_now
  ) THEN
    RAISE EXCEPTION 'single_session_cancellation_closed';
  END IF;

  UPDATE public.registrations
  SET status = 'cancelled', cancelled_at = v_now,
      cancelled_reason = 'student_cancelled_on_site_before_cutoff'
  WHERE id = p_registration_id;
  UPDATE public.orders SET status = 'cancelled'
  WHERE id = v_registration.order_id;

  INSERT INTO public.audit_logs(actor_id, actor_role, action, entity_type, entity_id, after_data)
  VALUES (v_student, 'student', 'single_session_cancel', 'registrations',
          p_registration_id, jsonb_build_object('cancelled_at', v_now));
END;
$$;

CREATE FUNCTION public.rpc_admin_confirm_single_session_no_show(p_registration_id uuid)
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
  SELECT * INTO STRICT v_session FROM public.class_sessions
  WHERE id = v_registration.class_session_id;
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

CREATE FUNCTION public.rpc_get_open_single_session_options()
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
    AND c.single_session_price IS NOT NULL
    AND v.is_active AND v.is_public AND v.single_session_registration_enabled
    AND public.fn_single_session_payment_window(s.start_at, clock_timestamp()) = 'on_site'
    AND NOT EXISTS (
      SELECT 1 FROM public.registrations r
      WHERE r.student_id = auth.uid() AND r.class_session_id = s.id
        AND r.registration_type = 'single_session' AND r.status = 'active'
    )
  ORDER BY s.start_at;
$$;

REVOKE ALL ON FUNCTION public.rpc_cancel_my_single_session_registration(uuid),
  public.rpc_admin_confirm_single_session_no_show(uuid),
  public.rpc_get_open_single_session_options()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_cancel_my_single_session_registration(uuid),
  public.rpc_admin_confirm_single_session_no_show(uuid),
  public.rpc_get_open_single_session_options()
  TO authenticated;
