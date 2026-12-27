-- Only newly inserted bookings receive a deadline. Existing bookings remain available for verification.
ALTER TABLE public.makeup_bookings
  ADD COLUMN copay_report_due_at timestamptz,
  ADD COLUMN copay_expired boolean NOT NULL DEFAULT false;

CREATE INDEX makeup_copays_due_idx ON public.makeup_bookings (copay_report_due_at)
WHERE cancelled_at IS NULL AND copay_payment_method IS NULL AND copay_received_at IS NULL;

CREATE FUNCTION public.fn_set_makeup_copay_deadline()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  IF NEW.requires_copay THEN
    NEW.copay_report_due_at := least(NEW.created_at + interval '24 hours', NEW.cancel_deadline);
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER set_makeup_copay_deadline
BEFORE INSERT ON public.makeup_bookings
FOR EACH ROW EXECUTE FUNCTION public.fn_set_makeup_copay_deadline();

CREATE FUNCTION public.fn_expire_unreported_makeup_copays()
RETURNS void LANGUAGE plpgsql SET search_path = ''
AS $$
DECLARE
  v_candidate record;
BEGIN
  FOR v_candidate IN
    SELECT b.id, b.student_id, b.class_session_id
    FROM public.makeup_bookings b JOIN public.class_sessions s ON s.id = b.class_session_id
    WHERE b.copay_report_due_at <= statement_timestamp() AND b.cancelled_at IS NULL
      AND b.copay_payment_method IS NULL AND b.copay_received_at IS NULL
    ORDER BY s.class_id, b.student_id, b.id
  LOOP
    -- Same class/session/student lock order as reservation and student cancellation.
    PERFORM public.fn_lock_fuhe_point_session(v_candidate.class_session_id, v_candidate.student_id);
    UPDATE public.makeup_bookings SET cancelled_at = clock_timestamp(), copay_expired = true
    WHERE id = v_candidate.id AND cancelled_at IS NULL
      AND copay_payment_method IS NULL AND copay_received_at IS NULL
      AND copay_report_due_at <= clock_timestamp();
    IF NOT FOUND THEN CONTINUE; END IF;

    DELETE FROM public.session_capacity_makeups
    WHERE class_session_id = v_candidate.class_session_id AND student_id = v_candidate.student_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'makeup_capacity_record_missing'; END IF;

    UPDATE public.leave_point_grants g SET remaining_units = g.remaining_units + a.units
    FROM public.makeup_point_allocations a WHERE a.booking_id = v_candidate.id AND a.grant_id = g.id;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_set_makeup_copay_deadline(),
  public.fn_expire_unreported_makeup_copays() FROM PUBLIC, anon, authenticated, service_role;

DO $$
DECLARE
  v_definition text;
  v_marker text;
BEGIN
  v_definition := pg_get_functiondef('public.rpc_report_makeup_copay(uuid,text,text)'::regprocedure);
  v_marker := '  IF p_method IS NULL';
  IF strpos(v_definition, v_marker) = 0 THEN RAISE EXCEPTION 'unexpected_copay_report_definition'; END IF;
  EXECUTE replace(v_definition, v_marker,
    '  IF v_booking.copay_payment_method IS NULL AND v_booking.copay_report_due_at <= clock_timestamp() THEN
    RAISE EXCEPTION ''makeup_copay_report_closed'';
  END IF;
' || v_marker);

  v_definition := pg_get_functiondef('public.rpc_get_my_fuhe_leave_makeup()'::regprocedure);
  v_marker := '''copay_status'',b.copay_status';
  IF strpos(v_definition, v_marker) = 0 THEN RAISE EXCEPTION 'unexpected_student_makeup_definition'; END IF;
  EXECUTE replace(v_definition, v_marker, v_marker ||
    ',''copay_report_due_at'',b.copay_report_due_at,''copay_expired'',b.copay_expired');
END;
$$;

CREATE FUNCTION public.rpc_admin_list_makeup_copays()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', b.id, 'name', coalesce(nullif(btrim(p.name), ''), '姓名未設定'),
      'status', public.fn_makeup_copay_status(b), 'payment_method', b.copay_payment_method,
      'payment_reference', b.copay_payment_reference, 'copay_report_due_at', b.copay_report_due_at,
      'copay_expired', b.copay_expired, 'class_name', c.name, 'start_at', s.start_at
    ) ORDER BY (b.cancelled_at IS NULL AND b.copay_received_at IS NULL) DESC, s.start_at DESC, b.id), '[]'::jsonb)
    FROM public.makeup_bookings b
    JOIN public.profiles p ON p.id = b.student_id
    JOIN public.class_sessions s ON s.id = b.class_session_id
    JOIN public.classes c ON c.id = s.class_id
    WHERE b.requires_copay
  );
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_list_makeup_copays() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_list_makeup_copays() TO authenticated;

SELECT cron.schedule('expire-unreported-makeup-copays', '* * * * *',
  'SELECT public.fn_expire_unreported_makeup_copays()');
