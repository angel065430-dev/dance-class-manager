DO $$
DECLARE
  v_definition text;
  v_marker text := '  IF p_action = ''receive'' THEN';
BEGIN
  v_definition := pg_get_functiondef('public.rpc_admin_record_makeup_copay(uuid,text)'::regprocedure);
  IF strpos(v_definition, v_marker) = 0 THEN RAISE EXCEPTION 'unexpected_copay_admin_definition'; END IF;
  EXECUTE replace(v_definition, v_marker, v_marker || '
    IF v_booking.cancelled_at IS NOT NULL THEN
      RAISE EXCEPTION ''makeup_copay_cancelled'';
    END IF;');
END;
$$;
