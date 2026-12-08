-- Run on a disposable local database with all migrations applied.
\set ON_ERROR_STOP on
BEGIN;

-- Fixture (also usable as seed data for a multi-connection test).
INSERT INTO auth.users (id, phone) VALUES
 ('10000000-0000-0000-0000-000000000001', '+886910024001'),
 ('10000000-0000-0000-0000-000000000002', '+886910024002'),
 ('10000000-0000-0000-0000-000000000003', '+886910024003');
INSERT INTO public.venues (id, name, address, business_mode, is_active, is_public)
 VALUES ('20000000-0000-0000-0000-000000000001', '福和測試教室', '測試地址', 'self_operated', true, true);
INSERT INTO public.terms (id, venue_id, name, start_date, end_date)
 VALUES ('30000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001',
         '測試期別', current_date, current_date + 8);
INSERT INTO public.classes
 (id, venue_id, term_id, name, weekdays, start_time, end_time, capacity,
  business_mode, full_term_price, is_active, is_open_for_registration)
 VALUES ('40000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001',
         '30000000-0000-0000-0000-000000000001', '測試班級', ARRAY[1], '19:00', '20:00',
         2, 'self_operated', 1000, true, true);
INSERT INTO public.class_sessions (id, class_id, session_date, start_at, end_at, status, base_makeup_capacity)
 SELECT ('50000000-0000-0000-0000-00000000000' || n)::uuid,
        '40000000-0000-0000-0000-000000000001', current_date + n,
        now() + n * interval '1 day', now() + n * interval '1 day' + interval '1 hour',
        CASE WHEN n = 3 THEN 'cancelled' ELSE 'scheduled' END, 9
 FROM generate_series(1, 3) AS n;
SELECT set_config('request.jwt.claim.sub', '10000000-0000-0000-0000-000000000001', true);
SELECT public.rpc_submit_full_term_registrations(
 ARRAY['40000000-0000-0000-0000-000000000001'::uuid], 'shared-capacity-fixture');
-- End fixture.

DO $$
DECLARE
  v_class constant uuid := '40000000-0000-0000-0000-000000000001';
  v_session constant uuid := '50000000-0000-0000-0000-000000000001';
  v_second constant uuid := '50000000-0000-0000-0000-000000000002';
  v_cancelled constant uuid := '50000000-0000-0000-0000-000000000003';
  v_single_student constant uuid := '10000000-0000-0000-0000-000000000002';
  v_makeup_student constant uuid := '10000000-0000-0000-0000-000000000003';
  v_term_registration public.registrations%ROWTYPE;
  v_single_order uuid;
  v_result jsonb;
BEGIN
  SELECT * INTO STRICT v_term_registration FROM public.registrations WHERE class_id = v_class;
  IF public.fn_session_remaining_seats(v_session) IS DISTINCT FROM 1
     OR public.fn_session_remaining_seats(v_cancelled) IS DISTINCT FROM 0
     OR public.fn_session_remaining_seats(gen_random_uuid()) IS NOT NULL THEN
    RAISE EXCEPTION 'Unexpected initial, cancelled or missing session capacity';
  END IF;

  INSERT INTO public.session_capacity_leaves VALUES (v_session, v_term_registration.id);
  IF public.fn_session_remaining_seats(v_session) IS DISTINCT FROM 2
     OR public.fn_session_remaining_seats(v_second) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'Leave must release only its own session';
  END IF;

  INSERT INTO public.orders (student_id, venue_id, subtotal_amount, total_amount)
  VALUES (v_single_student, '20000000-0000-0000-0000-000000000001', 0, 0)
  RETURNING id INTO v_single_order;
  INSERT INTO public.registrations (student_id, class_id, term_id, order_id, class_session_id, registration_type)
  VALUES (v_single_student, v_class, v_term_registration.term_id, v_single_order, v_session, 'single_session');
  INSERT INTO public.session_capacity_makeups VALUES (v_session, v_makeup_student);

  IF public.fn_session_remaining_seats(v_session) IS DISTINCT FROM 0
     OR public.fn_class_remaining_seats(v_class) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'Single session and makeup must share capacity while term display stays compatible';
  END IF;
  BEGIN
    DELETE FROM public.session_capacity_leaves WHERE class_session_id = v_session;
    RAISE EXCEPTION 'Leave withdrawal should have failed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'session_capacity_full' THEN RAISE; END IF;
  END;

  PERFORM set_config('request.jwt.claim.sub', v_makeup_student::text, true);
  v_result := public.rpc_submit_full_term_registrations(ARRAY[v_class], 'shared-capacity-full');
  IF v_result->>'success' IS DISTINCT FROM 'false'
     OR v_result#>>'{failures,0,reason}' IS DISTINCT FROM 'full' THEN
    RAISE EXCEPTION 'Full-term signup must respect an occupied session: %', v_result;
  END IF;

  DELETE FROM public.session_capacity_makeups WHERE class_session_id = v_session;
  DELETE FROM public.session_capacity_leaves WHERE class_session_id = v_session;
  PERFORM set_config('request.jwt.claim.sub', v_term_registration.student_id::text, true);
  v_result := public.rpc_cancel_my_pending_registration(v_term_registration.id);
  IF v_result->>'success' IS DISTINCT FROM 'true'
     OR public.fn_session_remaining_seats(v_session) IS DISTINCT FROM 1
     OR public.fn_session_remaining_seats(v_second) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'Pending term cancellation must release all affected sessions: %', v_result;
  END IF;
END;
$$;

ROLLBACK;
