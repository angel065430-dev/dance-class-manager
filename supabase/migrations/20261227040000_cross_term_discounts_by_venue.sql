BEGIN;
DO $$
DECLARE
  preview text := pg_get_functiondef('public.rpc_preview_full_term_price(uuid[])'::regprocedure);
  checkout text := pg_get_functiondef('public.rpc_submit_full_term_registrations(uuid[],text)'::regprocedure);
  recalc text := pg_get_functiondef('public.fn_recalculate_order_amount(uuid)'::regprocedure);
BEGIN
  IF strpos(preview, 'PARTITION BY c.term_id') = 0
     OR strpos(checkout, 'SELECT c.term_id, COUNT(DISTINCT c.id)::int AS class_count') = 0
     OR strpos(checkout, 'GROUP BY c.term_id') = 0
     OR strpos(checkout, 'JOIN selected_term_counts tc ON tc.term_id = c.term_id') = 0
     OR strpos(recalc, 'SELECT r.term_id, COUNT(*)::int AS class_count') = 0
     OR strpos(recalc, 'GROUP BY r.term_id') = 0
     OR strpos(recalc, 'JOIN active_term_counts tc ON tc.term_id = r.term_id') = 0 THEN
    RAISE EXCEPTION 'Unexpected term discount function definitions';
  END IF;
  EXECUTE replace(preview, 'PARTITION BY c.term_id', 'PARTITION BY c.venue_id');
  checkout := replace(checkout, 'SELECT c.term_id, COUNT(DISTINCT c.id)::int AS class_count', 'SELECT c.venue_id, COUNT(DISTINCT c.id)::int AS class_count');
  checkout := replace(checkout, 'GROUP BY c.term_id', 'GROUP BY c.venue_id');
  checkout := replace(checkout, 'JOIN selected_term_counts tc ON tc.term_id = c.term_id', 'JOIN selected_term_counts tc ON tc.venue_id = c.venue_id');
  EXECUTE replace(checkout, 'selected_term_counts', 'selected_venue_counts');
  recalc := replace(recalc, 'SELECT r.term_id, COUNT(*)::int AS class_count', 'SELECT r.order_id, COUNT(*)::int AS class_count');
  recalc := replace(recalc, 'GROUP BY r.term_id', 'GROUP BY r.order_id');
  recalc := replace(recalc, 'JOIN active_term_counts tc ON tc.term_id = r.term_id', 'JOIN active_term_counts tc ON tc.order_id = r.order_id');
  EXECUTE replace(recalc, 'active_term_counts', 'active_order_counts');
END $$;
COMMIT;
