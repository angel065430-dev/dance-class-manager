BEGIN;

CREATE FUNCTION public.rpc_admin_delete_unregistered_class(p_class_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  deleted_class public.classes%ROWTYPE;
BEGIN
  IF public.is_admin() IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  -- Serialize with signup and session-capacity updates before checking history.
  PERFORM public.fn_lock_session_capacity_class(p_class_id);
  SELECT * INTO deleted_class FROM public.classes WHERE id = p_class_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'class_not_found';
  END IF;

  IF EXISTS (SELECT 1 FROM public.registrations WHERE class_id = p_class_id) THEN
    RAISE EXCEPTION 'class_has_registration_history';
  END IF;

  -- Foreign keys protect makeup, leave, and any other retained session records.
  BEGIN
    DELETE FROM public.class_sessions WHERE class_id = p_class_id;
    DELETE FROM public.classes WHERE id = p_class_id;
  EXCEPTION WHEN foreign_key_violation THEN
    RAISE EXCEPTION 'class_has_related_records';
  END;

  INSERT INTO public.audit_logs (actor_id, actor_role, action, entity_type, entity_id, before_data)
  VALUES (auth.uid(), 'admin', 'class_delete', 'classes', p_class_id, to_jsonb(deleted_class));
END;
$$;

REVOKE ALL ON FUNCTION public.rpc_admin_delete_unregistered_class(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.rpc_admin_delete_unregistered_class(uuid) TO authenticated;

COMMIT;
