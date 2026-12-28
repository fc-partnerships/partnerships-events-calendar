-- Partnerships Events Calendar: profiles only for people who really signed in, and photo clean-up (Test Build Version 1.13.2).
-- Run after 20261223000013_same_moment_fixes.sql. It can be run again safely.
--
-- 1. A profile is created when a person signs in for the first time (FR-03). Before, asking for a sign-in link was enough,
--    so a made-up address showed up on the Teams page, and a pre-assignment could be used up before its owner signed in.
-- 2. The sign-in email of an account can no longer be changed to an address outside First Circle (NFR-08).
-- 3. If a photo is uploaded but its record cannot be saved, the person who uploaded it can remove the leftover file.

begin;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_pre public.pre_assignments;
begin
  if new.email is null or lower(new.email) not like '%@firstcircle.com' then
    raise exception 'Sign in with your First Circle Google account.';
  end if;
  -- Not confirmed yet: only a link was requested. The profile follows when the person opens it, or signs in with Google.
  if new.email_confirmed_at is null then return new; end if;
  if exists (select 1 from public.profiles where user_id = new.id) then return new; end if;

  select * into v_pre from public.pre_assignments where email = lower(new.email);
  insert into public.profiles (user_id, email, full_name, role, team_id)
  values (new.id, lower(new.email),
          left(coalesce(v_pre.full_name, new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name'), 100),
          coalesce(v_pre.role, 'viewer'), v_pre.team_id);
  if v_pre.pre_assignment_id is not null then
    delete from public.pre_assignments where pre_assignment_id = v_pre.pre_assignment_id;
  end if;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert or update of email, email_confirmed_at on auth.users
  for each row execute function public.handle_new_user();

-- Remove viewer profiles of people who only asked for a link and never signed in. A profile that an admin gave a role or a
-- name stays. If the person signs in later, they get a profile then.
delete from public.profiles p using auth.users u
 where u.id = p.user_id and u.email_confirmed_at is null and u.last_sign_in_at is null
   and p.role = 'viewer' and p.full_name is null;

-- True when a photo file belongs to a saved photo.
create or replace function public.photo_has_record(p_path text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.event_photos where storage_path = p_path)
$$;
revoke all on function public.photo_has_record(text) from public;
grant execute on function public.photo_has_record(text) to authenticated;

-- Only the uploader, and only a file without a record: saved photos can still be deleted by admins only.
drop policy if exists event_photos_clean_up on storage.objects;
create policy event_photos_clean_up on storage.objects for delete to authenticated
  using (bucket_id = 'event-photos' and owner_id = auth.uid()::text and not public.photo_has_record(name));

commit;

-- Check: expect four rows that all say true.
select 'profiles only after a real sign-in' as fix, exists (select 1 from pg_trigger where tgname = 'on_auth_user_created'
  and tgrelid = 'auth.users'::regclass and pg_get_triggerdef(oid) like '%UPDATE OF email, email_confirmed_at%') as installed
union all select 'no profile without a sign-in', not exists (select 1 from public.profiles p join auth.users u on u.id = p.user_id
  where u.email_confirmed_at is null and u.last_sign_in_at is null and p.role = 'viewer' and p.full_name is null)
union all select 'every sign-in is a First Circle address', not exists (select 1 from auth.users where lower(email) not like '%@firstcircle.com')
union all select 'leftover photo files can be removed', exists (select 1 from pg_policies where schemaname = 'storage' and policyname = 'event_photos_clean_up');
