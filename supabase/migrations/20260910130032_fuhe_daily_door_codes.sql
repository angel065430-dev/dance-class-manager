ALTER TABLE public.venues ADD COLUMN door_codes_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE public.venue_daily_door_codes (
  venue_id uuid NOT NULL REFERENCES public.venues(id),
  taipei_date date NOT NULL,
  door_code text NOT NULL CHECK (length(door_code) BETWEEN 1 AND 64),
  updated_by uuid NOT NULL REFERENCES public.profiles(id),
  updated_at timestamptz NOT NULL,
  PRIMARY KEY (venue_id, taipei_date)
);

ALTER TABLE public.venue_daily_door_codes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.venue_daily_door_codes FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.rpc_admin_set_daily_door_code(p_class_id uuid, p_taipei_date date, p_code text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_venue uuid;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  SELECT v.id INTO v_venue FROM public.classes c
  JOIN public.venues v ON v.id = c.venue_id
  WHERE c.id = p_class_id AND v.door_codes_enabled AND v.business_mode = 'self_operated';
  IF NOT FOUND THEN RAISE EXCEPTION 'door_codes_not_enabled'; END IF;
  IF p_taipei_date IS NULL OR NOT isfinite(p_taipei_date) OR p_code IS NULL
     OR length(btrim(p_code)) NOT BETWEEN 1 AND 64 OR p_code ~ '[[:cntrl:]]' THEN
    RAISE EXCEPTION 'invalid_door_code';
  END IF;

  INSERT INTO public.venue_daily_door_codes(venue_id, taipei_date, door_code, updated_by, updated_at)
  VALUES (v_venue, p_taipei_date, btrim(p_code), auth.uid(), clock_timestamp())
  ON CONFLICT (venue_id, taipei_date) DO UPDATE
  SET door_code = excluded.door_code, updated_by = excluded.updated_by, updated_at = excluded.updated_at;
END;
$$;

CREATE FUNCTION public.rpc_get_my_session_door_code(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $$
DECLARE
  v_student uuid := auth.uid();
  v_now timestamptz := statement_timestamp();
  v_session public.class_sessions%ROWTYPE;
  v_venue uuid;
  v_code text;
BEGIN
  IF v_student IS NULL THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;

  SELECT s.* INTO v_session FROM public.class_sessions s
  JOIN public.classes c ON c.id = s.class_id
  JOIN public.venues v ON v.id = c.venue_id
  WHERE s.id = p_session_id AND s.status = 'scheduled'
    AND v.door_codes_enabled AND v.business_mode = 'self_operated';
  IF NOT FOUND OR v_now < v_session.start_at - interval '2 hours' OR v_now >= v_session.end_at THEN
    RETURN jsonb_build_object('status', 'unavailable');
  END IF;

  IF NOT (
    EXISTS (
      SELECT 1 FROM public.registrations r JOIN public.orders o ON o.id = r.order_id
      WHERE r.student_id = v_student AND r.class_id = v_session.class_id
        AND r.status = 'active' AND o.status = 'confirmed'
        AND (
          (r.registration_type = 'full_term' AND NOT EXISTS (
            SELECT 1 FROM public.session_capacity_leaves l
            WHERE l.registration_id = r.id AND l.class_session_id = v_session.id
          ))
          OR (r.registration_type = 'single_session' AND r.class_session_id = v_session.id
              AND o.payment_method = 'line_pay_on_site')
        )
    )
    OR EXISTS (
      SELECT 1 FROM public.makeup_bookings b
      WHERE b.student_id = v_student AND b.class_session_id = v_session.id AND b.cancelled_at IS NULL
    )
  ) THEN
    RETURN jsonb_build_object('status', 'unavailable');
  END IF;

  SELECT venue_id INTO STRICT v_venue FROM public.classes WHERE id = v_session.class_id;
  SELECT door_code INTO v_code FROM public.venue_daily_door_codes
  WHERE venue_id = v_venue AND taipei_date = (v_now AT TIME ZONE 'Asia/Taipei')::date;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unpublished'); END IF;
  RETURN jsonb_build_object('status', 'available', 'code', v_code, 'expires_at',
    least(v_session.end_at, (((v_now AT TIME ZONE 'Asia/Taipei')::date + 1)::timestamp AT TIME ZONE 'Asia/Taipei')));
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_set_daily_door_code(uuid, date, text),
  public.rpc_get_my_session_door_code(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_set_daily_door_code(uuid, date, text),
  public.rpc_get_my_session_door_code(uuid) TO authenticated;
