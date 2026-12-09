-- Run against the isolated Fuhe acceptance database with its two test students.
-- All fixtures and fake secrets are rolled back.
BEGIN;
DO $$
DECLARE
  v_now timestamptz := statement_timestamp();
  v_today date := (v_now AT TIME ZONE 'Asia/Taipei')::date;
  v_venue uuid;
  v_term uuid;
  v_class uuid := gen_random_uuid();
  v_session uuid := gen_random_uuid();
  v_admin uuid;
  v_student uuid;
  v_other uuid;
  v_order uuid;
  v_registration uuid;
  v_dropin uuid;
  v_makeup uuid;
BEGIN
  SELECT id INTO STRICT v_admin FROM auth.users WHERE email = 'fuhe-admin@example.test';
  SELECT id INTO STRICT v_student FROM public.profiles WHERE phone = '+886910028001';
  SELECT id INTO STRICT v_other FROM public.profiles WHERE phone = '+886910028002';
  SELECT id INTO STRICT v_venue FROM public.venues WHERE name = '福和隔離驗收教室';
  SELECT id INTO STRICT v_term FROM public.terms WHERE venue_id = v_venue AND name = '福和驗收期';
  UPDATE public.venues SET door_codes_enabled = true WHERE id = v_venue;
  INSERT INTO public.classes(
    id, venue_id, term_id, name, weekdays, start_time, end_time, capacity, business_mode, full_term_price
  ) VALUES (v_class, v_venue, v_term, '門鎖密碼測試', ARRAY[1], '18:00', '18:50', 4, 'self_operated', 1000);
  INSERT INTO public.class_sessions(id, class_id, session_date, start_at, end_at)
  VALUES (v_session, v_class, v_today, v_now + interval '3 hours', v_now + interval '4 hours');
  INSERT INTO public.orders(student_id, venue_id, subtotal_amount, total_amount)
  VALUES (v_student, v_venue, 1000, 1000) RETURNING id INTO v_order;
  INSERT INTO public.registrations(student_id, class_id, term_id, order_id)
  VALUES (v_student, v_class, v_term, v_order) RETURNING id INTO v_registration;

  IF has_table_privilege('authenticated', 'public.venue_daily_door_codes', 'SELECT')
     OR has_table_privilege('anon', 'public.venue_daily_door_codes', 'SELECT')
     OR has_function_privilege('anon', 'public.rpc_get_my_session_door_code(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Door code privileges are too broad';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  BEGIN
    PERFORM public.rpc_admin_set_daily_door_code(v_class, v_today, 'TEST-denied');
    RAISE EXCEPTION 'Student unexpectedly changed the code';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  PERFORM public.rpc_admin_set_daily_door_code(v_class, v_today - 1, 'TEST-yesterday');
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session)->>'status' <> 'unavailable' THEN
    RAISE EXCEPTION 'Code request should be unavailable before the window';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  UPDATE public.class_sessions SET start_at = v_now + interval '2 hours',
    end_at = v_now + interval '2 hours 50 minutes' WHERE id = v_session;
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session) IS DISTINCT FROM '{"status":"unpublished"}'::jsonb THEN
    RAISE EXCEPTION 'Expected unpublished at opening boundary without a code today';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  PERFORM public.rpc_admin_set_daily_door_code(v_class, v_today, 'TEST-first');
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session)->>'code' IS DISTINCT FROM 'TEST-first' THEN
    RAISE EXCEPTION 'Eligible term student did not receive today''s code';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_other::text, true);
  IF public.rpc_get_my_session_door_code(v_session) IS DISTINCT FROM '{"status":"unavailable"}'::jsonb THEN
    RAISE EXCEPTION 'Unregistered student received information';
  END IF;
  INSERT INTO public.session_capacity_leaves VALUES (v_session, v_registration);
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session) ? 'code' THEN
    RAISE EXCEPTION 'Excused student received the code';
  END IF;
  DELETE FROM public.session_capacity_leaves WHERE registration_id = v_registration;

  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  PERFORM public.rpc_admin_set_daily_door_code(v_class, v_today, 'TEST-updated');
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session)->>'code' IS DISTINCT FROM 'TEST-updated' THEN
    RAISE EXCEPTION 'Updated code was not visible on a fresh read';
  END IF;

  INSERT INTO public.orders(student_id, venue_id, subtotal_amount, total_amount, payment_method)
  VALUES (v_other, v_venue, 300, 300, 'line_pay_on_site') RETURNING id INTO v_order;
  INSERT INTO public.registrations(student_id, class_id, term_id, order_id, class_session_id, registration_type)
  VALUES (v_other, v_class, v_term, v_order, v_session, 'single_session') RETURNING id INTO v_dropin;
  PERFORM set_config('request.jwt.claim.sub', v_other::text, true);
  IF public.rpc_get_my_session_door_code(v_session)->>'code' IS DISTINCT FROM 'TEST-updated' THEN
    RAISE EXCEPTION 'Unpaid on-site single session should qualify';
  END IF;
  UPDATE public.registrations SET status = 'cancelled', cancelled_at = v_now WHERE id = v_dropin;
  IF public.rpc_get_my_session_door_code(v_session) ? 'code' THEN
    RAISE EXCEPTION 'Cancelled single session received the code';
  END IF;

  INSERT INTO public.session_capacity_makeups VALUES (v_session, v_other);
  INSERT INTO public.makeup_bookings(student_id, class_session_id, request_key, cost_units, cancel_deadline)
  VALUES (v_other, v_session, gen_random_uuid(), 2, v_now + interval '30 minutes') RETURNING id INTO v_makeup;
  IF public.rpc_get_my_session_door_code(v_session)->>'code' IS DISTINCT FROM 'TEST-updated' THEN
    RAISE EXCEPTION 'Confirmed makeup should qualify';
  END IF;
  UPDATE public.makeup_bookings SET cancelled_at = v_now WHERE id = v_makeup;
  DELETE FROM public.session_capacity_makeups WHERE class_session_id = v_session AND student_id = v_other;
  IF public.rpc_get_my_session_door_code(v_session) ? 'code' THEN
    RAISE EXCEPTION 'Cancelled makeup received the code';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  UPDATE public.class_sessions SET status = 'cancelled' WHERE id = v_session;
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session) ? 'code' THEN
    RAISE EXCEPTION 'Stopped session returned the code';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_admin::text, true);
  UPDATE public.class_sessions SET status = 'scheduled', start_at = v_now - interval '50 minutes',
    end_at = v_now WHERE id = v_session;
  PERFORM set_config('request.jwt.claim.sub', v_student::text, true);
  IF public.rpc_get_my_session_door_code(v_session) IS DISTINCT FROM '{"status":"unavailable"}'::jsonb THEN
    RAISE EXCEPTION 'Code must be unavailable at class end';
  END IF;
END;
$$;
ROLLBACK;
