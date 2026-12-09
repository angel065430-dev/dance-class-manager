CREATE FUNCTION public.trg_handle_fuhe_session_cancellation()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_booking public.makeup_bookings%ROWTYPE;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  -- Booking takes the class lock before the session lock. A direct UPDATE
  -- already holds the session row, so fail promptly if the class is busy.
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'session_capacity_requires_read_committed';
  END IF;
  PERFORM 1 FROM public.classes WHERE id = OLD.class_id FOR NO KEY UPDATE NOWAIT;

  IF NEW.status = 'cancelled' AND OLD.status <> 'cancelled' THEN
    INSERT INTO public.audit_logs(actor_id, actor_role, action, entity_type, entity_id, reason)
    VALUES (auth.uid(), 'admin', 'session_cancel', 'class_sessions', OLD.id,
            'admin_cancelled_session');

    FOR v_booking IN
      UPDATE public.makeup_bookings SET cancelled_at = clock_timestamp()
      WHERE class_session_id = OLD.id AND cancelled_at IS NULL
      RETURNING *
    LOOP
      DELETE FROM public.session_capacity_makeups
      WHERE class_session_id = OLD.id AND student_id = v_booking.student_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'makeup_capacity_record_missing'; END IF;

      UPDATE public.leave_point_grants g SET remaining_units = g.remaining_units + a.units
      FROM public.makeup_point_allocations a
      WHERE a.booking_id = v_booking.id AND a.grant_id = g.id;

      INSERT INTO public.audit_logs(actor_id, actor_role, action, entity_type, entity_id, reason, after_data)
      VALUES (auth.uid(), 'admin', 'makeup_refund', 'makeup_bookings', v_booking.id,
              'admin_cancelled_session', jsonb_build_object('class_session_id', OLD.id,
              'refunded_units', v_booking.cost_units));
    END LOOP;
  ELSIF EXISTS (
    SELECT 1 FROM public.makeup_bookings
    WHERE class_session_id = OLD.id AND cancelled_at IS NULL
  ) THEN
    RAISE EXCEPTION 'session_has_active_makeup_bookings';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.trg_handle_fuhe_session_cancellation() FROM PUBLIC;
CREATE TRIGGER trg_handle_fuhe_session_cancellation
BEFORE UPDATE OF status, class_id, session_date, start_at, end_at ON public.class_sessions
FOR EACH ROW WHEN (
  (OLD.status IS DISTINCT FROM NEW.status AND NEW.status = 'cancelled')
  OR OLD.class_id IS DISTINCT FROM NEW.class_id
  OR OLD.session_date IS DISTINCT FROM NEW.session_date
  OR OLD.start_at IS DISTINCT FROM NEW.start_at
  OR OLD.end_at IS DISTINCT FROM NEW.end_at
)
EXECUTE FUNCTION public.trg_handle_fuhe_session_cancellation();
