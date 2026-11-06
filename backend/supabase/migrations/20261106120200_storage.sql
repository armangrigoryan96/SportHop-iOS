-- SC-01 storage. Profile photos are private: there are no policies on storage.objects, so clients
-- can't list, read or write files directly. Upload intents and signed URLs that expire within five
-- minutes come from server functions in SC-03. WebP is the server's normalized output format.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('profile-photos', 'profile-photos', false, 10485760,
  array['image/jpeg', 'image/png', 'image/heic', 'image/webp']);
