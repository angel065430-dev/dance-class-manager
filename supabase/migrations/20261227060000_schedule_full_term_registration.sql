BEGIN;

ALTER TABLE public.classes
  ADD COLUMN full_term_registration_opens_at timestamptz
  CHECK (isfinite(full_term_registration_opens_at));

DO $$
DECLARE
  preview text := pg_get_functiondef('public.rpc_preview_full_term_price(uuid[])'::regprocedure);
  checkout text := pg_get_functiondef('public.rpc_submit_full_term_registrations(uuid[],text)'::regprocedure);
BEGIN
  IF strpos(preview, 'AND c.is_active AND c.is_open_for_registration') = 0
     OR strpos(checkout, 'c.is_active, c.is_open_for_registration, c.name') = 0
     OR strpos(checkout, 'IF NOT v_class.is_active OR NOT v_class.is_open_for_registration THEN') = 0 THEN
    RAISE EXCEPTION 'Unexpected full-term registration function definitions';
  END IF;

  EXECUTE replace(preview,
    'AND c.is_active AND c.is_open_for_registration',
    'AND c.is_active AND c.is_open_for_registration
      AND (c.full_term_registration_opens_at IS NULL OR c.full_term_registration_opens_at <= statement_timestamp())');
  checkout := replace(checkout,
    'c.is_active, c.is_open_for_registration, c.name',
    'c.is_active, c.is_open_for_registration, c.name, c.full_term_registration_opens_at');
  EXECUTE replace(checkout,
    'IF NOT v_class.is_active OR NOT v_class.is_open_for_registration THEN',
    'IF NOT v_class.is_active OR NOT v_class.is_open_for_registration
        OR v_class.full_term_registration_opens_at > clock_timestamp() THEN');
END $$;

COMMIT;
