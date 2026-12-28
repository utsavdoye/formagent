-- JiffyThat security update — December 2026
-- Paste this whole file into Supabase → SQL Editor → New query → Run.
-- Safe to run more than once. schema.sql already contains all of this for a
-- fresh project; this file is the same changes on their own, for a project
-- that is already running.
--
-- What it fixes:
--   1. Anyone holding the public key (it ships inside the website, so: anyone)
--      could LIST every open form — titles, every question, owner ids. A form
--      link was meant to be the only way in. Now one form can be read only by
--      its exact id, through a function that returns the safe columns only.
--   2. Answers sent straight to the database (skipping the website) were not
--      checked at all: any size, any keys, and a made-up submitted_at. The
--      database now checks size and shape itself and stamps the time.
--   3. A signed-up account could fill the database with huge forms. Forms now
--      have size limits and a per-account cap.
--   4. Uploads accepted any file type, including web pages and SVGs, and the
--      form-files bucket had no ceiling per form.
--   5. The AI endpoints had no per-account limit, so one account could burn
--      the whole day's Groq quota. A small usage table now counts calls.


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

-- Owners read answers, not fingerprints. ip_hash exists only for the database's
-- own duplicate check; a form owner has no reason to see it, and with a weak
-- salt it could be guessed back into an address.
revoke select on public.responses from authenticated;
grant select (id, form_id, answers, submitted_at) on public.responses to authenticated;

drop policy if exists "anyone may answer an open form" on public.responses;
create policy "anyone may answer an open form"
  on public.responses
  for insert
  to anon, authenticated
  with check (public.form_accepts(form_id));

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


-- ---------------------------------------------------------------------------
-- Check it worked. The last query should return four rows, all "ok".
-- ---------------------------------------------------------------------------

select 'anon cannot list forms' as check,
       case when has_table_privilege('anon', 'public.forms', 'select') then 'PROBLEM' else 'ok' end as result
union all
select 'anon can insert only 3 answer columns',
       case when has_column_privilege('anon', 'public.responses', 'submitted_at', 'insert') then 'PROBLEM' else 'ok' end
union all
select 'owners cannot read sender fingerprints',
       case when has_column_privilege('authenticated', 'public.responses', 'ip_hash', 'select') then 'PROBLEM' else 'ok' end
union all
select 'public form reader exists',
       case when to_regprocedure('public.get_public_form(text)') is not null then 'ok' else 'PROBLEM' end;
