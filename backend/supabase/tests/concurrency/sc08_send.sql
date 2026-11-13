-- One chat send in its own session (reuses the SC-06 race event). :who is the sender's email,
-- :cid the client_message_id; parallel sessions with the same :cid are retries of one message.
\o /dev/null
select set_config('request.jwt.claim.sub', (select id::text from auth.users where email = :'who'), false);
\o
select coalesce(public.api_event_message_send((select event_id from race), 'race ' || :'cid', :'cid'::uuid)->'data'->>'id', 'error');
