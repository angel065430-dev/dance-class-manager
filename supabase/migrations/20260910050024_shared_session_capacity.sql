-- Shared physical capacity for a scheduled class session.
-- The two tables store capacity effects only. Future leave and makeup workflows
-- write these rows in their own transactions after validating eligibility and status.
CREATE TABLE public.session_capacity_leaves (
  class_session_id uuid NOT NULL REFERENCES public.class_sessions (id),
  registration_id uuid NOT NULL REFERENCES public.registrations (id),
  PRIMARY KEY (class_session_id, registration_id)
);

CREATE TABLE public.session_capacity_makeups (
  class_session_id uuid NOT NULL REFERENCES public.class_sessions (id),
  student_id uuid NOT NULL REFERENCES public.profiles (id),
  PRIMARY KEY (class_session_id, student_id)
);

ALTER TABLE public.session_capacity_leaves ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.session_capacity_makeups ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.session_capacity_leaves, public.session_capacity_makeups
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, DELETE ON public.session_capacity_leaves, public.session_capacity_makeups
  TO service_role;

CREATE INDEX idx_registrations_active_single_session
  ON public.registrations (class_session_id)
  WHERE registration_type = 'single_session' AND status = 'active';

-- Keep the raw balance internal so an over-capacity session cannot accept a seat.
CREATE FUNCTION public.fn_session_seat_balance(p_session_id uuid)
RETURNS integer
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN s.status = 'cancelled' THEN 0 ELSE c.capacity
    - (SELECT count(*)::int FROM public.registrations r
       WHERE r.class_id = c.id AND r.registration_type = 'full_term'
         AND r.status = 'active'
         AND NOT EXISTS (
           SELECT 1 FROM public.session_capacity_leaves l
           WHERE l.class_session_id = s.id AND l.registration_id = r.id
         ))
    - (SELECT count(*)::int FROM public.registrations r
       WHERE r.class_session_id = s.id AND r.registration_type = 'single_session'
         AND r.status = 'active')
    - (SELECT count(*)::int FROM public.session_capacity_makeups m
       WHERE m.class_session_id = s.id)
    END
  FROM public.class_sessions s
  JOIN public.classes c ON c.id = s.class_id
  WHERE s.id = p_session_id;
$$;
REVOKE ALL ON FUNCTION public.fn_session_seat_balance(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.fn_session_remaining_seats(p_session_id uuid)
RETURNS integer
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT greatest(0, public.fn_session_seat_balance(s.id))
  FROM public.class_sessions s
  WHERE s.id = p_session_id
    AND (public.fn_is_class_public(s.class_id) OR public.is_admin());
$$;
REVOKE ALL ON FUNCTION public.fn_session_remaining_seats(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.fn_session_remaining_seats(uuid) TO anon, authenticated;

-- All capacity writers serialize on the same class row as full-term signup.
-- Lock classes in UUID order for multi-class operations, before reading capacity.
CREATE FUNCTION public.fn_lock_session_capacity_class(p_class_id uuid)
RETURNS void
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  -- A transaction-wide old snapshot could miss another writer after waiting.
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'session_capacity_requires_read_committed';
  END IF;

  PERFORM 1 FROM public.classes WHERE id = p_class_id FOR NO KEY UPDATE;
END;
$$;
REVOKE ALL ON FUNCTION public.fn_lock_session_capacity_class(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.trg_session_capacity_effect()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_session_id uuid;
  v_class_id uuid;
  v_session public.class_sessions%ROWTYPE;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION 'session_capacity_effect_is_immutable';
  END IF;

  v_session_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.class_session_id ELSE NEW.class_session_id END;
  SELECT class_id INTO STRICT v_class_id FROM public.class_sessions WHERE id = v_session_id;
  PERFORM public.fn_lock_session_capacity_class(v_class_id);
  SELECT * INTO STRICT v_session FROM public.class_sessions WHERE id = v_session_id AND class_id = v_class_id FOR SHARE;

  IF TG_TABLE_NAME = 'session_capacity_leaves' THEN
    IF TG_OP = 'INSERT' THEN
      IF v_session.status <> 'scheduled' OR NOT EXISTS (
        SELECT 1 FROM public.registrations r
        WHERE r.id = NEW.registration_id AND r.class_id = v_session.class_id
          AND r.registration_type = 'full_term' AND r.status = 'active'
      ) THEN
        RAISE EXCEPTION 'session_capacity_invalid_leave';
      END IF;
    ELSIF v_session.status = 'scheduled' AND EXISTS (
      SELECT 1 FROM public.registrations r
      WHERE r.id = OLD.registration_id AND r.class_id = v_session.class_id
        AND r.registration_type = 'full_term' AND r.status = 'active'
    ) AND public.fn_session_seat_balance(v_session_id) <= 0 THEN
      RAISE EXCEPTION 'session_capacity_full';
    END IF;
  ELSIF TG_OP = 'INSERT' AND public.fn_session_seat_balance(v_session_id) <= 0 THEN
    RAISE EXCEPTION 'session_capacity_full';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.trg_session_capacity_effect() FROM PUBLIC;

CREATE TRIGGER trg_session_capacity_leaves_effect
  BEFORE INSERT OR UPDATE OR DELETE ON public.session_capacity_leaves
  FOR EACH ROW EXECUTE FUNCTION public.trg_session_capacity_effect();
CREATE TRIGGER trg_session_capacity_makeups_effect
  BEFORE INSERT OR UPDATE OR DELETE ON public.session_capacity_makeups
  FOR EACH ROW EXECUTE FUNCTION public.trg_session_capacity_effect();

CREATE FUNCTION public.trg_single_session_capacity()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF (NEW.class_id, NEW.class_session_id, NEW.registration_type)
       IS DISTINCT FROM (OLD.class_id, OLD.class_session_id, OLD.registration_type) THEN
      RAISE EXCEPTION 'registration_capacity_identity_is_immutable';
    END IF;
    IF NEW.status = OLD.status THEN
      RETURN NEW;
    END IF;
  END IF;

  PERFORM public.fn_lock_session_capacity_class(
    CASE WHEN TG_OP = 'DELETE' THEN OLD.class_id ELSE NEW.class_id END);

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;

  IF NEW.registration_type = 'single_session' AND NEW.status = 'active' THEN
    PERFORM 1 FROM public.class_sessions
    WHERE id = NEW.class_session_id AND class_id = NEW.class_id FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'session_capacity_class_mismatch';
    END IF;
    IF public.fn_session_seat_balance(NEW.class_session_id) <= 0 THEN
      RAISE EXCEPTION 'session_capacity_full';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.trg_single_session_capacity() FROM PUBLIC;

CREATE TRIGGER trg_registrations_session_capacity
  BEFORE INSERT OR UPDATE OF status, class_id, class_session_id, registration_type OR DELETE
  ON public.registrations
  FOR EACH ROW EXECUTE FUNCTION public.trg_single_session_capacity();



CREATE OR REPLACE FUNCTION public.rpc_submit_full_term_registrations(
  p_class_ids uuid[],
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student_id      uuid := auth.uid();
  v_key_status      text;
  v_key_user_id     uuid;
  v_key_snapshot    jsonb;
  v_class_id        uuid;
  v_class           record;
  v_existing_count  int;
  v_used_count      int;
  v_failures        jsonb := '[]'::jsonb;
  v_venue_order_ids jsonb := '{}'::jsonb;
  v_order_ids_arr   uuid[] := ARRAY[]::uuid[];
  v_created_ids     uuid[] := ARRAY[]::uuid[];
  v_order_id        uuid;
  v_new_reg_id      uuid;
  v_result          jsonb;
  v_now             timestamptz := now();
  v_venue_key       text;
BEGIN
  IF v_student_id IS NULL THEN
    RAISE EXCEPTION '必須登入才能報名' USING ERRCODE = '28000';
  END IF;

  IF p_class_ids IS NULL OR array_length(p_class_ids, 1) IS NULL THEN
    RAISE EXCEPTION '請至少選擇一堂課' USING ERRCODE = '22023';
  END IF;

  IF p_idempotency_key IS NULL OR length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION '缺少 idempotency key' USING ERRCODE = '22023';
  END IF;

  -- ---- 1. Idempotency：查詢或建立 key 列（正確處理併發競態） ----
  LOOP
    SELECT status, user_id, response_snapshot
      INTO v_key_status, v_key_user_id, v_key_snapshot
    FROM public.idempotency_keys
    WHERE key = p_idempotency_key
    FOR UPDATE;

    IF FOUND THEN
      IF v_key_user_id <> v_student_id THEN
        RAISE EXCEPTION 'idempotency key 不屬於目前使用者' USING ERRCODE = '42501';
      END IF;

      IF v_key_status = 'completed' THEN
        RETURN v_key_snapshot;
      ELSIF v_key_status = 'processing' THEN
        RAISE EXCEPTION '上一次相同的送出仍在處理中，請稍後再試' USING ERRCODE = '55P03';
      ELSE
        -- 'failed'（例如上一次系統性錯誤）：允許重新嘗試
        UPDATE public.idempotency_keys SET status = 'processing' WHERE key = p_idempotency_key;
        EXIT;
      END IF;
    ELSE
      BEGIN
        INSERT INTO public.idempotency_keys (key, user_id, action_type, status, expires_at)
        VALUES (p_idempotency_key, v_student_id, 'submit_full_term_registrations', 'processing', v_now + interval '24 hours');
        EXIT;
      EXCEPTION WHEN unique_violation THEN
        -- 另一個併發請求搶先用同一把全新 key 建立了這筆列，回到迴圈開頭
        -- 重新 SELECT ... FOR UPDATE（這次一定找得到，並會被鎖住直到對方完成）。
        CONTINUE;
      END;
    END IF;
  END LOOP;

  -- ---- 2. 核心邏輯（包在子區塊內，任何未預期錯誤都會把 key 標記為 failed 再往外拋） ----
  BEGIN
    -- 驗證階段：依 class_id 排序鎖定，固定順序避免 deadlock
    FOR v_class_id IN
      SELECT DISTINCT c_id FROM unnest(p_class_ids) AS c_id ORDER BY c_id
    LOOP
      SELECT c.id, c.venue_id, c.term_id, c.capacity, c.full_term_price,
             c.is_active, c.is_open_for_registration, c.name
        INTO v_class
      FROM public.classes c
      WHERE c.id = v_class_id
      FOR NO KEY UPDATE;

      IF NOT FOUND THEN
        v_failures := v_failures || jsonb_build_object('class_id', v_class_id, 'reason', 'not_found');
        CONTINUE;
      END IF;

      IF NOT v_class.is_active OR NOT v_class.is_open_for_registration THEN
        v_failures := v_failures || jsonb_build_object(
          'class_id', v_class_id, 'class_name', v_class.name, 'reason', 'not_open');
        CONTINUE;
      END IF;

      SELECT COUNT(*) INTO v_existing_count
      FROM public.registrations r
      WHERE r.student_id = v_student_id AND r.class_id = v_class_id
        AND r.registration_type = 'full_term' AND r.status = 'active';

      IF v_existing_count > 0 THEN
        v_failures := v_failures || jsonb_build_object(
          'class_id', v_class_id, 'class_name', v_class.name, 'reason', 'already_registered');
        CONTINUE;
      END IF;

      SELECT COUNT(*) INTO v_used_count
      FROM public.registrations r
      WHERE r.class_id = v_class_id
        AND r.registration_type = 'full_term' AND r.status = 'active';

      -- Past sessions do not constrain a new full-term enrolment.
      IF v_used_count >= v_class.capacity OR EXISTS (
        SELECT 1 FROM public.class_sessions s
        WHERE s.class_id = v_class_id AND s.status = 'scheduled'
          AND s.start_at >= v_now
          AND public.fn_session_seat_balance(s.id) <= 0
      ) THEN
        v_failures := v_failures || jsonb_build_object(
          'class_id', v_class_id, 'class_name', v_class.name, 'reason', 'full');
        CONTINUE;
      END IF;
    END LOOP;

    IF jsonb_array_length(v_failures) > 0 THEN
      -- All-or-nothing：有任何一堂失敗就整批不建立，直接回傳失敗清單。
      v_result := jsonb_build_object(
        'success', false,
        'failures', v_failures,
        'order_ids', '[]'::jsonb,
        'registration_ids', '[]'::jsonb
      );

      UPDATE public.idempotency_keys
      SET status = 'completed', response_snapshot = v_result
      WHERE key = p_idempotency_key;

      RETURN v_result;
    END IF;

    -- 全部通過驗證：依 venue_id 分組建立 orders，寫入 registrations 與 audit_logs
    FOR v_class_id IN
      SELECT DISTINCT c_id FROM unnest(p_class_ids) AS c_id ORDER BY c_id
    LOOP
      SELECT c.id, c.venue_id, c.term_id, c.full_term_price, c.name
        INTO v_class
      FROM public.classes c
      WHERE c.id = v_class_id;

      v_venue_key := v_class.venue_id::text;

      IF v_venue_order_ids ? v_venue_key THEN
        v_order_id := (v_venue_order_ids ->> v_venue_key)::uuid;
      ELSE
        INSERT INTO public.orders (student_id, venue_id, status, subtotal_amount, total_amount)
        VALUES (v_student_id, v_class.venue_id, 'confirmed', 0, 0)
        RETURNING id INTO v_order_id;

        v_venue_order_ids := v_venue_order_ids || jsonb_build_object(v_venue_key, v_order_id::text);
        v_order_ids_arr := v_order_ids_arr || v_order_id;
      END IF;

      INSERT INTO public.registrations (student_id, class_id, term_id, order_id, registration_type, status)
      VALUES (v_student_id, v_class_id, v_class.term_id, v_order_id, 'full_term', 'active')
      RETURNING id INTO v_new_reg_id;

      v_created_ids := v_created_ids || v_new_reg_id;

      INSERT INTO public.audit_logs (actor_id, actor_role, action, entity_type, entity_id, after_data)
      VALUES (
        v_student_id, 'student', 'registration_create', 'registrations', v_new_reg_id,
        jsonb_build_object(
          'class_id', v_class_id, 'class_name', v_class.name,
          'order_id', v_order_id, 'registration_type', 'full_term', 'status', 'active'
        )
      );
    END LOOP;

    -- 依實際建立的 orders 回填價格快照（伺服器端計算，不信任前端金額）。
    -- 同一次提交中，同一期別達到設定的最低堂數時，該期別所有期課套用多堂優惠。
    UPDATE public.orders o
    SET subtotal_amount = t.subtotal, total_amount = t.total
    FROM (
      WITH selected_term_counts AS (
        SELECT c.term_id, COUNT(DISTINCT c.id)::int AS class_count
        FROM public.classes c
        WHERE c.id = ANY (p_class_ids)
        GROUP BY c.term_id
      ), settings AS (
        SELECT enabled, min_full_term_classes, full_term_discount_percent
        FROM public.registration_settings
        WHERE id = 1
      )
      SELECT
        r.order_id,
        COALESCE(SUM(c.full_term_price), 0) AS subtotal,
        ROUND(COALESCE(SUM(
          c.full_term_price * CASE
            WHEN s.enabled AND tc.class_count >= s.min_full_term_classes
              THEN s.full_term_discount_percent / 100.0
            ELSE 1
          END
        ), 0), 0) AS total
      FROM public.registrations r
      JOIN public.classes c ON c.id = r.class_id
      JOIN selected_term_counts tc ON tc.term_id = c.term_id
      CROSS JOIN settings s
      WHERE r.order_id = ANY (v_order_ids_arr)
      GROUP BY r.order_id
    ) t
    WHERE o.id = t.order_id;

    SELECT jsonb_agg(jsonb_build_object('class_id', c.id, 'class_name', c.name, 'registration_id', r.id))
      INTO v_result
    FROM public.registrations r
    JOIN public.classes c ON c.id = r.class_id
    WHERE r.id = ANY (v_created_ids);

    v_result := jsonb_build_object(
      'success', true,
      'failures', '[]'::jsonb,
      'order_ids', to_jsonb(v_order_ids_arr),
      'registration_ids', to_jsonb(v_created_ids),
      'classes', COALESCE(v_result, '[]'::jsonb)
    );

    UPDATE public.idempotency_keys
    SET status = 'completed', response_snapshot = v_result
    WHERE key = p_idempotency_key;

    RETURN v_result;
  EXCEPTION WHEN OTHERS THEN
    UPDATE public.idempotency_keys SET status = 'failed' WHERE key = p_idempotency_key;
    RAISE;
  END;
END;
$$;
CREATE OR REPLACE FUNCTION public.rpc_cancel_my_pending_registration(
  p_registration_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student_id uuid := auth.uid();
  v_registration public.registrations%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_total numeric(10,2);
  v_order_status text;
BEGIN
  IF v_student_id IS NULL THEN
    RAISE EXCEPTION '必須登入才能取消報名' USING ERRCODE = '28000';
  END IF;

  -- Lock the class before locking the registration and order.
  PERFORM public.fn_lock_session_capacity_class(
    (SELECT class_id FROM public.registrations WHERE id = p_registration_id));

  SELECT *
  INTO v_registration
  FROM public.registrations
  WHERE id = p_registration_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'registration_not_found';
  END IF;

  IF v_registration.student_id <> v_student_id THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  SELECT *
  INTO v_order
  FROM public.orders
  WHERE id = v_registration.order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_registration.status <> 'active' THEN
    RAISE EXCEPTION 'registration_not_active';
  END IF;

  IF v_registration.registration_type <> 'full_term' THEN
    RAISE EXCEPTION 'unsupported_registration_type';
  END IF;

  IF v_order.payment_status <> 'pending' OR v_order.status <> 'confirmed' THEN
    RAISE EXCEPTION 'cannot_cancel_after_payment';
  END IF;

  -- Once a student has told the system they paid (bank reference or LINE Pay), do not let
  -- them self-cancel while the teacher may be reconciling the payment. Admin can still act.
  IF v_order.payment_method IS NOT NULL OR v_order.payment_reference IS NOT NULL THEN
    RAISE EXCEPTION 'payment_info_already_submitted';
  END IF;

  UPDATE public.registrations
  SET status = 'cancelled',
      cancelled_at = now(),
      cancelled_reason = 'student_cancelled_before_payment'
  WHERE id = p_registration_id;

  INSERT INTO public.audit_logs (
    actor_id, actor_role, action, entity_type, entity_id, after_data
  ) VALUES (
    v_student_id,
    'student',
    'registration_cancel',
    'registrations',
    p_registration_id,
    jsonb_build_object(
      'order_id', v_registration.order_id,
      'class_id', v_registration.class_id,
      'status', 'cancelled',
      'reason', 'student_cancelled_before_payment'
    )
  );

  PERFORM public.fn_recalculate_order_amount(v_registration.order_id);

  SELECT total_amount, status
  INTO v_total, v_order_status
  FROM public.orders
  WHERE id = v_registration.order_id;

  RETURN jsonb_build_object(
    'success', true,
    'registration_id', p_registration_id,
    'order_id', v_registration.order_id,
    'order_status', v_order_status,
    'total_amount', v_total
  );
END;
$$;
CREATE OR REPLACE FUNCTION public.rpc_admin_cancel_pending_registration(
  p_registration_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin_id uuid := auth.uid();
  v_registration public.registrations%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_total numeric(10,2);
  v_order_status text;
BEGIN
  IF v_admin_id IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  -- Lock the class before locking the registration and order.
  PERFORM public.fn_lock_session_capacity_class(
    (SELECT class_id FROM public.registrations WHERE id = p_registration_id));

  SELECT *
  INTO v_registration
  FROM public.registrations
  WHERE id = p_registration_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'registration_not_found';
  END IF;

  SELECT *
  INTO v_order
  FROM public.orders
  WHERE id = v_registration.order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'order_not_found';
  END IF;

  IF v_registration.status <> 'active' THEN
    RAISE EXCEPTION 'registration_not_active';
  END IF;

  IF v_registration.registration_type <> 'full_term' THEN
    RAISE EXCEPTION 'unsupported_registration_type';
  END IF;

  IF v_order.payment_status <> 'pending' OR v_order.status <> 'confirmed' THEN
    RAISE EXCEPTION 'cannot_cancel_after_payment';
  END IF;

  UPDATE public.registrations
  SET status = 'cancelled',
      cancelled_at = now(),
      cancelled_reason = 'admin_cancelled_before_payment'
  WHERE id = p_registration_id;

  INSERT INTO public.audit_logs (
    actor_id, actor_role, action, entity_type, entity_id, after_data
  ) VALUES (
    v_admin_id,
    'admin',
    'registration_cancel',
    'registrations',
    p_registration_id,
    jsonb_build_object(
      'student_id', v_registration.student_id,
      'order_id', v_registration.order_id,
      'class_id', v_registration.class_id,
      'status', 'cancelled',
      'reason', 'admin_cancelled_before_payment'
    )
  );

  PERFORM public.fn_recalculate_order_amount(v_registration.order_id);

  SELECT total_amount, status
  INTO v_total, v_order_status
  FROM public.orders
  WHERE id = v_registration.order_id;

  RETURN jsonb_build_object(
    'success', true,
    'registration_id', p_registration_id,
    'order_id', v_registration.order_id,
    'order_status', v_order_status,
    'total_amount', v_total
  );
END;
$$;

