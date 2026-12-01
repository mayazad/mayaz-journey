-- ============================================================
-- 002 — Harden Row Level Security
--
-- Problem fixed: every write policy checked auth.role() = 'authenticated',
-- so ANY signed-in user (including someone who signs up through the public
-- Auth API with the anon key) could edit or delete site content and read
-- contact messages. The contact table also accepted direct inserts from
-- anyone, bypassing /api/contact.
--
-- After this migration only users listed in public.admins can write.
--
-- BEFORE RUNNING:
--   1. Supabase Dashboard -> Authentication -> Sign In / Providers:
--      turn OFF "Allow new users to sign up".
--   2. Run this to see every account that exists:
--        select id, email, created_at, last_sign_in_at from auth.users order by created_at;
--      Delete any account that is not yours (Authentication -> Users).
--   3. Replace YOUR_ADMIN_EMAIL below with the email you log in to /admin with.
--
-- Run the whole file in Dashboard -> SQL Editor. It runs in one transaction.
-- ============================================================

begin;

-- ------------------------------------------------------------
-- Admin allow-list
-- ------------------------------------------------------------
create table if not exists public.admins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

alter table public.admins enable row level security;
-- No policies on admins: nobody can read or change it through the API.
-- Only is_admin() (security definer) and the SQL editor can see it.

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.admins where user_id = (select auth.uid())
  );
$$;

revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to anon, authenticated;

insert into public.admins (user_id)
select id from auth.users where email = 'YOUR_ADMIN_EMAIL'
on conflict do nothing;

-- Stop here if the email did not match an account, instead of locking you out.
do $$
begin
  if not exists (select 1 from public.admins) then
    raise exception 'No admin added: replace YOUR_ADMIN_EMAIL with your login email and run again.';
  end if;
end $$;

-- ------------------------------------------------------------
-- Content tables: public read stays, writes become admin-only
-- ------------------------------------------------------------
drop policy if exists "Admin write profile" on public.profile;
drop policy if exists "Admin write projects" on public.projects;
drop policy if exists "Admin write social_links" on public.social_links;

create policy "Admin write profile" on public.profile
  for all to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

create policy "Admin write projects" on public.projects
  for all to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

create policy "Admin write social_links" on public.social_links
  for all to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

-- ------------------------------------------------------------
-- Contact messages: no public insert (the /api/contact route inserts
-- with the service role key, which bypasses RLS). Admin can read,
-- mark as read and delete (delete had no policy, so it silently failed).
-- ------------------------------------------------------------
drop policy if exists "Public insert contact" on public.contact_messages;
drop policy if exists "Admin read contact" on public.contact_messages;
drop policy if exists "Admin update contact" on public.contact_messages;
drop policy if exists "Admin delete contact" on public.contact_messages;

create policy "Admin read contact" on public.contact_messages
  for select to authenticated
  using ((select public.is_admin()));

create policy "Admin update contact" on public.contact_messages
  for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));

create policy "Admin delete contact" on public.contact_messages
  for delete to authenticated
  using ((select public.is_admin()));

-- ------------------------------------------------------------
-- Storage: drop any policy on storage.objects that grants access to
-- signed-in users (the weak "authenticated" policies), then recreate
-- admin-only writes for the three portfolio buckets. Public buckets
-- still serve files by public URL without a select policy.
-- ------------------------------------------------------------
do $$
declare
  r record;
begin
  for r in
    select policyname
    from pg_policies
    where schemaname = 'storage'
      and tablename = 'objects'
      and (
        'authenticated' = any (roles)
        or coalesce(qual, '') ilike '%authenticated%'
        or coalesce(with_check, '') ilike '%authenticated%'
      )
  loop
    execute format('drop policy %I on storage.objects', r.policyname);
    raise notice 'Dropped storage policy: %', r.policyname;
  end loop;
end $$;

create policy "Admin insert portfolio files" on storage.objects
  for insert to authenticated
  with check (
    bucket_id in ('profile-photos', 'resumes', 'project-images')
    and (select public.is_admin())
  );

create policy "Admin update portfolio files" on storage.objects
  for update to authenticated
  using (
    bucket_id in ('profile-photos', 'resumes', 'project-images')
    and (select public.is_admin())
  )
  with check (
    bucket_id in ('profile-photos', 'resumes', 'project-images')
    and (select public.is_admin())
  );

create policy "Admin delete portfolio files" on storage.objects
  for delete to authenticated
  using (
    bucket_id in ('profile-photos', 'resumes', 'project-images')
    and (select public.is_admin())
  );

-- Upserts (replacing a file) need the admin to see existing objects.
create policy "Admin read portfolio files" on storage.objects
  for select to authenticated
  using (
    bucket_id in ('profile-photos', 'resumes', 'project-images')
    and (select public.is_admin())
  );

commit;

-- ============================================================
-- CHECK AFTER RUNNING (should list only the policies above plus the
-- three "Public read ..." policies):
--   select schemaname, tablename, policyname, roles, cmd
--   from pg_policies
--   where schemaname in ('public', 'storage')
--   order by schemaname, tablename, policyname;
-- ============================================================
