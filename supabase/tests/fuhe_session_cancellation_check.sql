-- Run in the same transaction after loading the shared capacity fixture.
DO $$
DECLARE
  v_student constant uuid := '10000000-0000-0000-0000-000000000001';
  v_admin constant uuid := '10000000-0000-0000-0000-000000000004';
  v_source constant uuid := '50000000-0000-0000-0000-000000000001';
  v_target constant uuid := '50000000-0000-0000-0000-000000000002';
  v_registration public.registrations%ROWTYPE;
  v_booking uuid;
  v_grant bigint;
BEGIN
  SELECT * INTO STRICT v_registration FROM public.registrations WHERE student_id = v_student;
  INSERT INTO auth.users(id, email) VALUES (v_admin, 'cancel-admin@example.test');
  INSERT INTO public.user_roles(user_id, role) VALUES (v_admin, 'admin');
  INSERT INTO public.session_capacity_leaves VALUES (v_source, v_registration.id);
  INSERT INTO public.leave_point_grants(
    student_id, venue_id, term_id, class_session_id, registration_id, granted_units, remaining_units
  )
  SELECT v_student, venue_id, term_id, v_source, v_registration.id, 2, 0
  FROM public.classes WHERE id = v_registration.class_id
  RETURNING id INTO v_grant;
  INSERT INTO public.session_capacity_makeups VALUES (v_target, v_student);
  INSERT INTO public.makeup_bookings(student_id, class_session_id, request_key, cost_units, cancel_deadline)
  VALUES (v_student, v_target, gen_random_uuid(), 2, now() - interval '1 minute')
  RETURNING id INTO v_booking;
  INSERT INTO public.makeup_point_allocations VALUES (v_booking, v_grant, 2);

  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  BEGIN
    UPDATE public.class_sessions SET end_at = end_at + interval '1 hour' WHERE id = v_target;
    RAISE EXCEPTION 'reschedule should have been rejected';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'session_has_active_makeup_bookings' THEN RAISE; END IF;
  END;

  UPDATE public.class_sessions SET status = 'cancelled' WHERE id = v_target;
  UPDATE public.class_sessions SET status = 'cancelled' WHERE id = v_target;
  IF (SELECT cancelled_at FROM public.makeup_bookings WHERE id = v_booking) IS NULL
     OR EXISTS (SELECT 1 FROM public.session_capacity_makeups WHERE class_session_id = v_target)
     OR (SELECT remaining_units FROM public.leave_point_grants WHERE id = v_grant) <> 2
     OR (SELECT count(*) FROM public.audit_logs
         WHERE entity_id = v_booking AND action = 'makeup_refund'
           AND actor_id = v_admin AND reason = 'admin_cancelled_session') <> 1 THEN
    RAISE EXCEPTION 'Expected one audited refund to the original grant and a released seat';
  END IF;
END;
$$;
