-- Reverts 20261118120000_photo_review.sql. Afterwards re-run photo_commit_upload from
-- 20261109130000_photos.sql, me_json from 20261105120300_api_functions.sql and api_admin_me from
-- 20261117120000_moderation.sql. Photos left pending or rejected keep that status; approve them
-- with `update public.profile_photos set review_status = 'approved' where review_status = 'pending';`
-- if uploads should go back to being approved at once.
drop function if exists public.api_admin_photo_review(uuid, text, uuid, text);
drop function if exists public.api_admin_photos(text);
