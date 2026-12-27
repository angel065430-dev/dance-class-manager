ALTER TABLE public.makeup_bookings
  ADD COLUMN copay_payment_method text,
  ADD COLUMN copay_payment_reference text,
  ADD CONSTRAINT makeup_copay_report_valid CHECK (
    (copay_payment_method IS NULL AND copay_payment_reference IS NULL)
    OR (requires_copay AND copay_payment_method IS NOT NULL AND (
      (copay_payment_method = 'bank_transfer' AND copay_payment_reference IS NOT NULL
        AND copay_payment_reference ~ '^[0-9]{5}$')
      OR (copay_payment_method = 'line_pay' AND copay_payment_reference IS NULL)
    ))
  );

CREATE FUNCTION public.rpc_report_makeup_copay(p_booking_id uuid, p_method text, p_reference text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_booking public.makeup_bookings%ROWTYPE;
BEGIN
  SELECT * INTO v_booking FROM public.makeup_bookings
  WHERE id = p_booking_id AND student_id = auth.uid() AND requires_copay FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'makeup_booking_not_found'; END IF;
  IF public.fn_makeup_copay_status(v_booking) <> 'unpaid' THEN
    RAISE EXCEPTION 'makeup_copay_not_payable';
  END IF;
  IF p_method IS NULL OR p_method NOT IN ('bank_transfer', 'line_pay')
    OR (p_method = 'bank_transfer' AND (p_reference IS NULL OR p_reference !~ '^[0-9]{5}$'))
    OR (p_method = 'line_pay' AND p_reference IS NOT NULL) THEN
    RAISE EXCEPTION 'invalid_makeup_copay_report';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.class_sessions s
    JOIN public.classes c ON c.id = s.class_id
    JOIN public.venue_payment_settings p ON p.venue_id = c.venue_id AND p.is_active
    WHERE s.id = v_booking.class_session_id
      AND ((p_method = 'bank_transfer' AND nullif(btrim(p.bank_account), '') IS NOT NULL)
        OR (p_method = 'line_pay' AND nullif(btrim(p.line_pay_instructions), '') IS NOT NULL))
  ) THEN RAISE EXCEPTION 'makeup_copay_method_unavailable'; END IF;

  UPDATE public.makeup_bookings SET copay_payment_method = p_method, copay_payment_reference = p_reference
  WHERE id = p_booking_id
    AND (copay_payment_method, copay_payment_reference) IS DISTINCT FROM (p_method, p_reference);
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_report_makeup_copay(uuid, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_report_makeup_copay(uuid, text, text) TO authenticated;

-- Keep the established visibility checks and expose reports only in the existing owner/admin results.
DO $$
DECLARE
  v_definition text;
  v_marker text;
BEGIN
  v_definition := pg_get_functiondef('public.rpc_get_my_fuhe_leave_makeup()'::regprocedure);
  v_marker := '''copay_status'',b.copay_status';
  IF strpos(v_definition, v_marker) = 0 THEN RAISE EXCEPTION 'unexpected_student_makeup_definition'; END IF;
  EXECUTE replace(v_definition, v_marker, v_marker ||
    ',''payment_method'',b.copay_payment_method,''payment_reference'',b.copay_payment_reference');

  v_definition := pg_get_functiondef('public.rpc_admin_list_session_makeup_copays(uuid)'::regprocedure);
  v_marker := '''status'', public.fn_makeup_copay_status(b)';
  IF strpos(v_definition, v_marker) = 0 THEN RAISE EXCEPTION 'unexpected_admin_makeup_definition'; END IF;
  EXECUTE replace(v_definition, v_marker, v_marker ||
    ',''payment_method'',b.copay_payment_method,''payment_reference'',b.copay_payment_reference');
END;
$$;
