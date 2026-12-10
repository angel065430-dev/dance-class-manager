-- Add display metadata without changing reservation or point accounting.
CREATE OR REPLACE FUNCTION public.rpc_get_my_fuhe_leave_makeup()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $$
  WITH mine AS (
    SELECT id,class_id,term_id FROM public.registrations
    WHERE student_id=auth.uid() AND registration_type='full_term' AND status='active'
  ), grants AS (
    SELECT * FROM public.leave_point_grants WHERE student_id=auth.uid() AND withdrawn_at IS NULL
  ), bookings AS (
    SELECT b.*,c.venue_id,c.term_id,c.name AS class_name,s.start_at,
      least(b.cancel_deadline,s.start_at - interval '90 minutes') AS cutoff
    FROM public.makeup_bookings b JOIN public.class_sessions s ON s.id=b.class_session_id
    JOIN public.classes c ON c.id=s.class_id WHERE b.student_id=auth.uid()
  ), base_scopes AS (
    SELECT c.venue_id,m.term_id FROM mine m JOIN public.classes c ON c.id=m.class_id
    UNION SELECT venue_id,term_id FROM grants
    UNION SELECT venue_id,term_id FROM bookings
  ), leaves AS (
    SELECT s.id AS session_id,c.venue_id,m.term_id,c.name AS class_name,s.start_at,
      s.start_at-interval '2 hours' AS cutoff,
      g.id AS grant_id,g.expires_on,g.granted_units/2.0 AS granted_points,
      s.status='scheduled' AND g.id IS NULL
        AND coalesce(c.makeup_point_units,public.fn_fuhe_session_point_units(s.start_at,s.end_at)) IS NOT NULL
        AND public.fn_session_action_before_cutoff('term_leave',s.start_at,statement_timestamp()) AS can_leave,
      s.status='scheduled' AND g.id IS NOT NULL AND g.remaining_units=g.granted_units
        AND public.fn_session_action_before_cutoff('term_leave',s.start_at,statement_timestamp())
        AND public.fn_session_remaining_seats(s.id)>0
        AND NOT EXISTS(SELECT 1 FROM bookings b WHERE b.class_session_id=s.id AND b.cancelled_at IS NULL)
        AND NOT EXISTS(SELECT 1 FROM public.registrations r
          WHERE r.student_id=auth.uid() AND r.class_session_id=s.id AND r.status='active') AS can_withdraw
    FROM mine m JOIN public.classes c ON c.id=m.class_id
    JOIN public.venues v ON v.id=c.venue_id AND v.leave_makeup_enabled
    JOIN public.class_sessions s ON s.class_id=c.id
    LEFT JOIN grants g ON g.class_session_id=s.id AND g.registration_id=m.id
    WHERE s.start_at>statement_timestamp() OR g.id IS NOT NULL
  ), candidates AS (
    SELECT s.id AS session_id,c.id AS class_id,c.class_code,c.venue_id,c.term_id,c.name AS class_name,s.start_at,
      s.start_at-interval '90 minutes' AS cutoff,
      cost.units/2.0 AS points,public.fn_session_remaining_seats(s.id) AS seats,
      (SELECT coalesce(sum(g.remaining_units),0)/2.0 FROM grants g
       WHERE g.venue_id=c.venue_id AND (g.expires_on IS NULL
         OR g.expires_on >= (s.start_at AT TIME ZONE 'Asia/Taipei')::date)) AS eligible_points
    FROM (SELECT DISTINCT venue_id FROM base_scopes) q
    JOIN public.venues v ON v.id=q.venue_id AND v.makeup_booking_enabled
    JOIN public.classes c ON c.venue_id=q.venue_id
    JOIN public.class_sessions s ON s.class_id=c.id
    CROSS JOIN LATERAL (SELECT coalesce(c.makeup_point_units,
       public.fn_fuhe_session_point_units(s.start_at,s.end_at)) AS units) cost
    WHERE s.status='scheduled' AND public.fn_is_class_public(c.id)
      AND public.fn_session_action_before_cutoff('makeup_reserve',s.start_at,statement_timestamp())
      AND cost.units IS NOT NULL AND public.fn_session_remaining_seats(s.id)>0
      AND NOT EXISTS(SELECT 1 FROM bookings b WHERE b.class_session_id=s.id AND b.cancelled_at IS NULL)
      AND NOT EXISTS(SELECT 1 FROM public.registrations r WHERE r.student_id=auth.uid() AND r.status='active'
        AND (r.class_session_id=s.id OR (r.class_id=c.id AND r.registration_type='full_term')))
  ), scopes AS (
    SELECT venue_id,term_id FROM base_scopes
    UNION SELECT venue_id,term_id FROM candidates
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'venue_id',q.venue_id,'term_id',q.term_id,'venue_name',v.name,'term_name',t.name,
    'makeup_booking_enabled',v.makeup_booking_enabled,
    'available_points',(SELECT coalesce(sum(g.remaining_units),0)/2.0 FROM grants g
      WHERE g.venue_id=q.venue_id AND (g.expires_on IS NULL
        OR g.expires_on >= (statement_timestamp() AT TIME ZONE 'Asia/Taipei')::date)),
    'point_expiries',(SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.expires_on),'[]'::jsonb)
      FROM (
        SELECT g.expires_on,sum(g.remaining_units)/2.0 AS points FROM grants g
        WHERE g.venue_id=q.venue_id AND g.remaining_units>0
          AND (g.expires_on IS NULL OR g.expires_on >= (statement_timestamp() AT TIME ZONE 'Asia/Taipei')::date)
        GROUP BY g.expires_on
      ) e),
    'leaves',(SELECT coalesce(jsonb_agg(to_jsonb(l) ORDER BY l.start_at),'[]'::jsonb)
      FROM leaves l WHERE l.venue_id=q.venue_id AND l.term_id=q.term_id),
    'candidates',(SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.start_at),'[]'::jsonb)
      FROM candidates c WHERE c.venue_id=q.venue_id AND c.term_id=q.term_id),
    'bookings',(SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',b.id,'class_session_id',b.class_session_id,'class_name',b.class_name,'start_at',b.start_at,
      'cutoff',b.cutoff,'points',b.cost_units/2.0,'status',CASE
        WHEN b.cancelled_at IS NOT NULL THEN 'cancelled'
        WHEN statement_timestamp() >= b.cutoff THEN 'used' ELSE 'reserved' END
    ) ORDER BY b.start_at DESC),'[]'::jsonb) FROM bookings b
      WHERE b.venue_id=q.venue_id AND b.term_id=q.term_id)
  ) ORDER BY v.name,t.name),'[]'::jsonb)
  FROM scopes q JOIN public.venues v ON v.id=q.venue_id JOIN public.terms t ON t.id=q.term_id
  WHERE auth.uid() IS NOT NULL AND v.business_mode='self_operated'
    AND (v.leave_makeup_enabled OR v.makeup_booking_enabled OR EXISTS (
      SELECT 1 FROM bookings b WHERE b.venue_id=q.venue_id AND b.term_id=q.term_id
    ));
$$;
