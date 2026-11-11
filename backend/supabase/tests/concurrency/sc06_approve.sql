-- One approval as the host, in its own session. :target is the requester's email.
select set_config('request.jwt.claim.sub', (select id::text from auth.users where email = 'race0@sc06.test'), false);
select coalesce(public.api_event_decision((select event_id from race),
  (select id from auth.users where email = :'target'), 'accept', null)->'error'->>'code', 'accepted');
