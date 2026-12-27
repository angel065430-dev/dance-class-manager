BEGIN;

CREATE FUNCTION public.rpc_preview_full_term_price(p_class_ids uuid[])
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH selected AS (
    SELECT c.id, c.venue_id, c.term_id, c.full_term_price,
      count(*) OVER (PARTITION BY c.term_id)::int AS class_count
    FROM public.classes c
    WHERE c.id = ANY(p_class_ids) AND c.is_active AND c.is_open_for_registration
  ), priced AS (
    SELECT *, public.fn_full_term_discount_factor(class_count) AS factor
    FROM selected
  ), orders AS (
    SELECT venue_id, sum(full_term_price) AS subtotal,
      round(sum(full_term_price * factor), 0) AS total
    FROM priced
    GROUP BY venue_id
  )
  SELECT jsonb_build_object(
    'subtotal', coalesce((SELECT sum(subtotal) FROM orders), 0),
    'total', coalesce((SELECT sum(total) FROM orders), 0),
    'percentages', coalesce((SELECT jsonb_agg(DISTINCT factor * 100 ORDER BY factor * 100) FROM priced), '[]'::jsonb)
  )
  WHERE auth.uid() IS NOT NULL
    AND (SELECT count(*) FROM selected) = cardinality(p_class_ids);
$$;
REVOKE ALL ON FUNCTION public.rpc_preview_full_term_price(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_preview_full_term_price(uuid[]) TO authenticated;

DO $$
DECLARE
  original text := pg_get_functiondef('public.rpc_submit_full_term_registrations(uuid[],text)'::regprocedure);
  revised text;
BEGIN
  revised := replace(original,
    'INSERT INTO public.orders (student_id, venue_id, status, subtotal_amount, total_amount)' || chr(10) ||
    '        VALUES (v_student_id, v_class.venue_id, ''confirmed'', 0, 0)',
    'INSERT INTO public.orders (student_id, venue_id, status, subtotal_amount, total_amount, payment_due_at)' || chr(10) ||
    '        VALUES (v_student_id, v_class.venue_id, ''confirmed'', 0, 0, v_now + interval ''48 hours'')'
  );
  IF revised = original OR strpos(original, 'public.fn_full_term_discount_factor(tc.class_count)') = 0 THEN
    RAISE EXCEPTION 'Expected production term registration pricing';
  END IF;
  EXECUTE revised;
END $$;

COMMIT;
