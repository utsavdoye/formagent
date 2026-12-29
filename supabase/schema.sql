-- JiffyThat database schema
-- Paste this whole file into Supabase → SQL Editor → New query → Run.
-- Safe to run more than once.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

-- A workspace is a section the user makes for themselves ("College", "AIESEC",
-- "Client work"). We never create one for them.
create table if not exists public.workspaces (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users (id) on delete cascade,
  name        text not null check (char_length(trim(name)) between 1 and 60),
  created_at  timestamptz not null default now()
);

create table if not exists public.forms (
  id            text primary key,
  user_id       uuid not null references auth.users (id) on delete cascade,
  workspace_id  uuid references public.workspaces (id) on delete set null,
  title         text not null,
  description   text not null default '',
  submit_label  text not null default 'Submit',
  thank_you     text not null default '',
  fields        jsonb not null default '[]'::jsonb,
  is_open       boolean not null default true,
  created_at    timestamptz not null default now()
);

create table if not exists public.responses (
  id            uuid primary key default gen_random_uuid(),
  form_id       text not null references public.forms (id) on delete cascade,
  answers       jsonb not null default '{}'::jsonb,
  submitted_at  timestamptz not null default now()
);

create index if not exists forms_user_idx       on public.forms (user_id, created_at desc);
create index if not exists forms_workspace_idx  on public.forms (workspace_id);
create index if not exists responses_form_idx   on public.responses (form_id, submitted_at);

-- ---------------------------------------------------------------------------
-- Row Level Security
--
-- Everything here is owner-only. The public form page and the submit endpoint
-- do NOT rely on these policies: they run on the server with the service role
-- key and do their own checking. That way the public anon key can never be
-- used to list other people's forms or read anyone's responses.
-- ---------------------------------------------------------------------------

alter table public.workspaces enable row level security;
alter table public.forms      enable row level security;
alter table public.responses  enable row level security;

drop policy if exists "workspaces are private to their owner" on public.workspaces;
create policy "workspaces are private to their owner"
  on public.workspaces
  for all
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

drop policy if exists "forms are private to their owner" on public.forms;
create policy "forms are private to their owner"
  on public.forms
  for all
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

drop policy if exists "only the form owner reads responses" on public.responses;
create policy "only the form owner reads responses"
  on public.responses
  for select
  to authenticated
  using (
    exists (
      select 1 from public.forms f
      where f.id = responses.form_id
        and f.user_id = auth.uid()
    )
  );

drop policy if exists "only the form owner deletes responses" on public.responses;
create policy "only the form owner deletes responses"
  on public.responses
  for delete
  to authenticated
  using (
    exists (
      select 1 from public.forms f
      where f.id = responses.form_id
        and f.user_id = auth.uid()
    )
  );

-- ---------------------------------------------------------------------------
-- Table permissions
--
-- Supabase usually grants these automatically for new tables, but that depends
-- on the "Automatically expose new tables" project setting. Setting them here
-- explicitly means this schema works on any Supabase project, however it was
-- configured. Row Level Security above still decides which ROWS each person
-- sees; these grants only decide who may touch the table at all.
-- ---------------------------------------------------------------------------

grant usage on schema public to authenticated, service_role;

grant select, insert, update, delete on public.workspaces to authenticated;
grant select, insert, update, delete on public.forms      to authenticated;
grant select, insert, update, delete on public.responses  to authenticated;

grant all on public.workspaces to service_role;
grant all on public.forms      to service_role;
grant all on public.responses  to service_role;

-- ---------------------------------------------------------------------------
-- Public access
--
-- A person filling in a form is not logged in. Rather than relying on a secret
-- server key, these two policies let an anonymous visitor do exactly two things
-- and nothing else: read a form that is open, and post an answer to it.
-- They can never read anyone's responses.
-- ---------------------------------------------------------------------------

-- Reading a form is NOT done through a policy any more: a policy would let
-- the public key list every form. See get_public_form() at the end of this file.

drop policy if exists "anyone may answer an open form" on public.responses;
create policy "anyone may answer an open form"
  on public.responses
  for insert
  to anon, authenticated
  with check (
    exists (
      select 1 from public.forms f
      where f.id = responses.form_id
        and f.is_open
    )
  );

grant usage on schema public to anon;
-- Column-level insert grant for answers: see the security section at the end.

-- ---------------------------------------------------------------------------
-- Closing rules, branding, the live response count, and spam protection
--
-- Added after the first version, so these are all "add if missing" statements.
-- Running this file again on an existing project changes nothing else.
-- ---------------------------------------------------------------------------

alter table public.forms add column if not exists closes_at      timestamptz;
alter table public.forms add column if not exists response_count integer not null default 0;
alter table public.forms add column if not exists accent         text;
alter table public.forms add column if not exists logo_url       text;

-- The "stop after N answers" limit was dropped again: a deadline is the only
-- closing rule now.
alter table public.forms drop constraint if exists forms_max_responses_sane;
alter table public.forms drop column if exists max_responses;

-- A one-way fingerprint of the sender, never their actual address. Used only
-- to stop one person flooding a form, and nothing else reads it.
alter table public.responses add column if not exists ip_hash text;

create index if not exists responses_ip_idx on public.responses (ip_hash, submitted_at desc);

-- A fingerprint of the answers themselves, so "has this exact response already
-- arrived?" is one index lookup. Without it, 500 people submitting at the same
-- moment would each re-read every submission that arrived just before them.
-- Written by the database, not the app, so it can never disagree with the row.
alter table public.responses add column if not exists answers_hash text;

update public.responses
   set answers_hash = md5(answers::text)
 where answers_hash is null;

create or replace function public.set_answers_hash()
returns trigger
language plpgsql
as $$
begin
  new.answers_hash := md5(coalesce(new.answers, '{}'::jsonb)::text);
  return new;
end;
$$;

drop trigger if exists responses_hash on public.responses;
create trigger responses_hash
  before insert or update of answers on public.responses
  for each row execute function public.set_answers_hash();

create index if not exists responses_dupe_idx
  on public.responses (form_id, ip_hash, answers_hash, submitted_at desc);

-- Backfill the counter for forms that already have answers.
update public.forms f
   set response_count = c.n
  from (select form_id, count(*)::int as n from public.responses group by form_id) c
 where c.form_id = f.id
   and f.response_count is distinct from c.n;

-- Every response bumps response_count on the SAME row of public.forms, and the
-- gate below reads that row on every insert. Postgres keeps an old version of a
-- row on each update, so during a burst that one row grows a chain of dead
-- versions and each read walks further down it. Measured over 5,000 submissions
-- arriving together, reading the form row went from 1 page to 30 — a 30x
-- slowdown that built up inside a single registration window.
--
-- fillfactor leaves room on the page so an update can stay in place instead of
-- moving, and the aggressive autovacuum settings let the dead versions be
-- reclaimed during the burst rather than long after it.
alter table public.forms set (fillfactor = 70);
alter table public.forms set (
  autovacuum_vacuum_scale_factor = 0.0,
  autovacuum_vacuum_threshold    = 100,
  autovacuum_analyze_scale_factor = 0.0,
  autovacuum_analyze_threshold   = 200
);

-- Keep the counter true.
create or replace function public.bump_response_count()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    update public.forms set response_count = response_count + 1 where id = new.form_id;
    return new;
  else
    update public.forms set response_count = greatest(response_count - 1, 0) where id = old.form_id;
    return old;
  end if;
end;
$$;

drop trigger if exists responses_count_ins on public.responses;
create trigger responses_count_ins
  after insert on public.responses
  for each row execute function public.bump_response_count();

drop trigger if exists responses_count_del on public.responses;
create trigger responses_count_del
  after delete on public.responses
  for each row execute function public.bump_response_count();

-- The real gate. Enforced by the database, so no amount of poking at the API
-- from outside can push a response into a form that is shut, or flood one.
--
-- The limits are deliberately generous. A whole computer lab sharing one
-- college connection will show up as a single fingerprint, so the per-form
-- ceiling has to survive that; it is set to stop a script, not a classroom.
create or replace function public.check_form_accepting()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  f      public.forms%rowtype;
  fld    jsonb;
  path   text;
begin
  select * into f from public.forms where id = new.form_id;

  if not found then
    raise exception 'form_not_found';
  end if;
  if not f.is_open then
    raise exception 'form_closed';
  end if;
  if f.closes_at is not null and now() >= f.closes_at then
    raise exception 'form_past_deadline';
  end if;

  -- The time is the database's, never the sender's. Otherwise a hand-made
  -- request could backdate itself into last week's chart.
  new.submitted_at := now();

  -- The website checks every answer before sending, but the public key can
  -- reach this table directly. So the database checks the shape too:
  -- an object, only keys that are real question ids, nothing enormous.
  -- (The website allows 5,000 characters per answer and 60 questions.)
  if new.answers is null or jsonb_typeof(new.answers) <> 'object' then
    raise exception 'bad_answers';
  end if;
  if length(new.answers::text) > 300000 then
    raise exception 'answers_too_big';
  end if;
  if exists (
    select 1 from jsonb_each(new.answers) kv
     where length(kv.value::text) > 12000
  ) then
    raise exception 'answers_too_big';
  end if;
  if exists (
    select 1 from jsonb_object_keys(new.answers) k
     where not exists (
       select 1 from jsonb_array_elements(coalesce(f.fields, '[]'::jsonb)) e
        where e->>'id' = k
     )
  ) then
    raise exception 'bad_answers';
  end if;

  -- Same sender, byte-identical answers, inside a minute: a double send or a
  -- script. See schema.sql for why this is the only flood check.
  if new.ip_hash is not null
     and exists (
       select 1 from jsonb_each_text(new.answers) as kv(k, v)
        where length(v) >= 8
     )
     and exists (
       select 1 from public.responses r
        where r.form_id = new.form_id
          and r.ip_hash = new.ip_hash
          and r.answers_hash = md5(new.answers::text)
          and r.submitted_at > now() - interval '1 minute'
     )
  then
    raise exception 'already_sent';
  end if;

  -- An upload answer must name a file that really landed in this form's folder.
  for fld in select * from jsonb_array_elements(coalesce(f.fields, '[]'::jsonb))
  loop
    if fld->>'type' = 'file' then
      path := nullif(trim(new.answers->>(fld->>'id')), '');
      if path is not null then
        if split_part(path, '/', 1) <> new.form_id then
          raise exception 'file_not_uploaded';
        end if;
        if not exists (
          select 1 from storage.objects
           where bucket_id = 'form-files'
             and name = path
        ) then
          raise exception 'file_not_uploaded';
        end if;
      end if;
    end if;
  end loop;

  return new;
end;
$$;

drop trigger if exists responses_gate on public.responses;
create trigger responses_gate
  before insert on public.responses
  for each row execute function public.check_form_accepting();


-- ---------------------------------------------------------------------------
-- File storage
--
-- Two buckets:
--   form-files  private. Whatever people attach when filling in a form. An
--               anonymous visitor may drop a file into an open form's folder
--               and nothing else. Only the form's owner can read them back.
--   form-logos  public. The small image an owner puts at the top of their own
--               form, so it has to be readable by anyone opening the link.
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit)
values ('form-files', 'form-files', false, 10485760)
on conflict (id) do update set public = false, file_size_limit = 10485760;

insert into storage.buckets (id, name, public, file_size_limit)
values ('form-logos', 'form-logos', true, 2097152)
on conflict (id) do update set public = true, file_size_limit = 2097152;

-- --- form-files -------------------------------------------------------------

-- "attach a file to an open form" is defined in the security section below.

drop policy if exists "only the form owner reads its files" on storage.objects;
create policy "only the form owner reads its files"
  on storage.objects
  for select
  to authenticated
  using (
    bucket_id = 'form-files'
    and exists (
      select 1 from public.forms f
      where f.id = (storage.foldername(name))[1]
        and f.user_id = auth.uid()
    )
  );

drop policy if exists "only the form owner deletes its files" on storage.objects;
create policy "only the form owner deletes its files"
  on storage.objects
  for delete
  to authenticated
  using (
    bucket_id = 'form-files'
    and exists (
      select 1 from public.forms f
      where f.id = (storage.foldername(name))[1]
        and f.user_id = auth.uid()
    )
  );

-- --- form-logos -------------------------------------------------------------
-- Each person owns the folder named after their own user id.

drop policy if exists "anyone may see a form logo" on storage.objects;
create policy "anyone may see a form logo"
  on storage.objects
  for select
  to anon, authenticated
  using (bucket_id = 'form-logos');

drop policy if exists "own your logo folder" on storage.objects;
create policy "own your logo folder"
  on storage.objects
  for insert
  to authenticated
  with check (
    bucket_id = 'form-logos'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "replace your own logo" on storage.objects;
create policy "replace your own logo"
  on storage.objects
  for update
  to authenticated
  using (
    bucket_id = 'form-logos'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "remove your own logo" on storage.objects;
create policy "remove your own logo"
  on storage.objects
  for delete
  to authenticated
  using (
    bucket_id = 'form-logos'
    and (storage.foldername(name))[1] = auth.uid()::text
  );


-- ===========================================================================
-- Security (added December 2026). Same as supabase/2026-12-security.sql.
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 1. Forms can no longer be listed by the public key
-- ---------------------------------------------------------------------------

drop policy if exists "anyone may read an open form" on public.forms;
revoke select on public.forms from anon;

-- Is this form taking answers right now? Used by the insert rules below.
-- security definer, so the rule can look at the form even though the visitor
-- can no longer read the forms table.
create or replace function public.form_accepts(p_id text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  return exists (
    select 1 from public.forms f
     where f.id = p_id
       and f.is_open
       and (f.closes_at is null or now() < f.closes_at)
  );
end;
$$;

-- The one way a stranger reads a form: by its exact id, safe columns only.
-- Never returns user_id, workspace_id or the response count.
create or replace function public.get_public_form(p_id text)
returns table (
  id text, title text, description text, submit_label text, thank_you text,
  fields jsonb, is_open boolean, closes_at timestamptz, accent text, logo_url text
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  return query
    select f.id, f.title, f.description, f.submit_label, f.thank_you,
           f.fields, f.is_open, f.closes_at, f.accent, f.logo_url
      from public.forms f
     where f.id = p_id;
end;
$$;

revoke all on function public.form_accepts(text)    from public;
revoke all on function public.get_public_form(text) from public;
grant execute on function public.form_accepts(text)    to anon, authenticated;
grant execute on function public.get_public_form(text) to anon, authenticated;


-- ---------------------------------------------------------------------------
-- 2. Answers: who may write which columns, and what the database checks
-- ---------------------------------------------------------------------------

-- A visitor may set exactly three columns. The table-wide grant that used to
-- sit next to this one made the column list meaningless.
revoke insert on public.responses from anon, authenticated;
grant insert (form_id, answers, ip_hash) on public.responses to anon, authenticated;
revoke update on public.responses from anon, authenticated;

-- Owners keep table-wide SELECT on their answers (RLS still limits them to
-- their own forms). A column-only grant was tried to hide ip_hash and broke the
-- dashboard: PostgREST's embedded "responses(count)" needs table-level SELECT.
-- Set RESPONSE_SALT in Vercel so ip_hash can't be guessed back to an address.
grant select on public.responses to authenticated;

drop policy if exists "anyone may answer an open form" on public.responses;
create policy "anyone may answer an open form"
  on public.responses
  for insert
  to anon, authenticated
  with check (public.form_accepts(form_id));



-- ---------------------------------------------------------------------------
-- 3. Size limits on forms and sections, and a per-account cap
-- ---------------------------------------------------------------------------
-- "not valid" means old rows are not re-checked (so this can never fail on
-- existing data); every new or edited row is. The limits sit well above what
-- the website itself allows.

alter table public.forms drop constraint if exists forms_size_sane;
alter table public.forms add constraint forms_size_sane check (
  char_length(id) between 4 and 40
  and char_length(title) <= 200
  and char_length(description) <= 2000
  and char_length(submit_label) <= 60
  and char_length(thank_you) <= 1000
  and length(fields::text) <= 300000
  and coalesce(char_length(accent), 0) <= 7
  and coalesce(char_length(logo_url), 0) <= 500
) not valid;

create or replace function public.check_owner_quota()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_table_name = 'forms' then
    if (select count(*) from public.forms where user_id = new.user_id) >= 500 then
      raise exception 'too_many_forms';
    end if;
  elsif tg_table_name = 'workspaces' then
    if (select count(*) from public.workspaces where user_id = new.user_id) >= 100 then
      raise exception 'too_many_sections';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists forms_quota on public.forms;
create trigger forms_quota
  before insert on public.forms
  for each row execute function public.check_owner_quota();

drop trigger if exists workspaces_quota on public.workspaces;
create trigger workspaces_quota
  before insert on public.workspaces
  for each row execute function public.check_owner_quota();


-- ---------------------------------------------------------------------------
-- 4. Uploads: safe file types, and a ceiling per form
-- ---------------------------------------------------------------------------
-- No web pages, no SVGs, no scripts. application/octet-stream stays allowed
-- because some phones send documents without a type; a file with that type is
-- always downloaded, never opened as a page.

update storage.buckets
   set allowed_mime_types = array[
     'application/pdf',
     'image/png', 'image/jpeg', 'image/webp', 'image/gif', 'image/heic', 'image/heif',
     'application/msword',
     'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
     'application/vnd.ms-powerpoint',
     'application/vnd.openxmlformats-officedocument.presentationml.presentation',
     'application/vnd.ms-excel',
     'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
     'text/plain', 'text/csv',
     'application/zip', 'application/x-zip-compressed',
     'audio/mpeg', 'audio/mp4', 'audio/webm', 'audio/ogg', 'audio/wav', 'audio/x-m4a',
     'application/octet-stream'
   ]
 where id = 'form-files';

update storage.buckets
   set allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp', 'image/gif']
 where id = 'form-logos';

-- Room for another upload in this form's folder? Generous for real use: two
-- tries per file question per answer, plus 200 spare so a whole class can
-- upload before anyone presses Send. It stops one person pouring gigabytes
-- into a single form.
create or replace function public.form_file_room(p_id text)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  per_answer int;
  answers    int;
  used       int;
begin
  select greatest(1, (select count(*) from jsonb_array_elements(coalesce(f.fields, '[]'::jsonb)) e
                       where e->>'type' = 'file')),
         f.response_count
    into per_answer, answers
    from public.forms f
   where f.id = p_id;

  if not found then
    return false;
  end if;

  select count(*) into used
    from storage.objects o
   where o.bucket_id = 'form-files'
     and (storage.foldername(o.name))[1] = p_id;

  return used < 200 + 2 * per_answer * answers;
end;
$$;

revoke all on function public.form_file_room(text) from public;
grant execute on function public.form_file_room(text) to anon, authenticated;

drop policy if exists "attach a file to an open form" on storage.objects;
create policy "attach a file to an open form"
  on storage.objects
  for insert
  to anon, authenticated
  with check (
    bucket_id = 'form-files'
    and public.form_accepts((storage.foldername(name))[1])
    and public.form_file_room((storage.foldername(name))[1])
  );


-- ---------------------------------------------------------------------------
-- 5. AI usage limits per account
-- ---------------------------------------------------------------------------
-- Nobody reads or writes this table directly. The website calls
-- take_ai_quota('generate' | 'transcribe') as the signed-in person, and gets
-- back true (go ahead) or false (slow down).

create table if not exists public.ai_usage (
  user_id  uuid not null references auth.users (id) on delete cascade,
  kind     text not null check (kind in ('generate', 'transcribe')),
  at       timestamptz not null default now()
);
create index if not exists ai_usage_user_idx on public.ai_usage (user_id, kind, at desc);

alter table public.ai_usage enable row level security;
revoke all on public.ai_usage from anon, authenticated;
grant all on public.ai_usage to service_role;

create or replace function public.take_ai_quota(p_kind text)
returns boolean
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  uid        uuid := auth.uid();
  per_hour   int;
  per_day    int;
  last_hour  int;
  last_day   int;
begin
  if uid is null or p_kind not in ('generate', 'transcribe') then
    return false;
  end if;

  -- A teacher building forms for a whole term does maybe ten a day. These
  -- leave lots of room for that and none for a script.
  if p_kind = 'generate' then per_hour := 40;  per_day := 200;
  else                        per_hour := 80;  per_day := 400;
  end if;

  select count(*) filter (where at > now() - interval '1 hour'),
         count(*)
    into last_hour, last_day
    from public.ai_usage
   where user_id = uid and kind = p_kind and at > now() - interval '1 day';

  if last_hour >= per_hour or last_day >= per_day then
    return false;
  end if;

  insert into public.ai_usage (user_id, kind) values (uid, p_kind);
  delete from public.ai_usage where user_id = uid and at < now() - interval '2 days';
  return true;
end;
$$;

revoke all on function public.take_ai_quota(text) from public;
grant execute on function public.take_ai_quota(text) to authenticated;


