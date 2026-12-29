-- Partnerships Events Calendar: web app and Partnerships Ops sync (change request CR-12; Test Build Version 1.17.0).
-- Run after 20261229000018_fee_and_spend_approval.sql. Safe to run again.
--
-- Every 5 minutes a Google Apps Script (apps-script-ops) reads the events (ops_export), compares them with the last copy of
-- Partnerships Ops in a private Google Sheet, and saves the result here (ops_apply). A scheduled Claude task moves the values
-- between the Sheet and Partnerships Ops. The rules are in the script; this file keeps what both sides last agreed on, what
-- waits for an admin, and the log (FR-80 to FR-86, UC 22).
--
-- After running this file, create the token once with:   select public.new_ops_token();
-- Paste it only into the Script Properties of apps-script-ops. Only its fingerprint is kept, in Vault.

-- New kinds of values. Added outside the transaction below so they can be used straight away.
alter type public.audit_entity add value if not exists 'ops_sync';
alter type public.event_origin add value if not exists 'ops';

begin;

-- =============================================================== 1. tables
do $$ begin
  if to_regtype('public.find_source') is null then create type public.find_source as enum ('calendar', 'ops'); end if;
  if to_regtype('public.ops_change_kind') is null then
    create type public.ops_change_kind as enum ('same_event', 'name', 'dates', 'region', 'status', 'team', 'missing');
  end if;
  if to_regtype('public.ops_change_status') is null then create type public.ops_change_status as enum ('waiting', 'accepted', 'kept'); end if;
end $$;

-- Finds (D12) can also come from Partnerships Ops. Those have an Ops ID instead of a Google Calendar entry (FR-83).
alter table public.event_finds add column if not exists source public.find_source not null default 'calendar';
alter table public.event_finds add column if not exists ops_id varchar(10);
alter table public.event_finds alter column gcal_calendar drop not null;
alter table public.event_finds alter column gcal_event_id drop not null;
alter table public.event_finds alter column gcal_updated_at drop not null;
alter table public.event_finds drop constraint if exists find_source_ok;
alter table public.event_finds add constraint find_source_ok check (
  (source = 'calendar' and gcal_calendar is not null and gcal_event_id is not null and gcal_updated_at is not null and ops_id is null)
  or (source = 'ops' and ops_id is not null and gcal_calendar is null and gcal_event_id is null));
create unique index if not exists event_finds_ops_idx on public.event_finds (ops_id) where ops_id is not null;

-- D14: which Ops event an event is, and the details both sides last agreed on.
create table if not exists public.ops_links (
  event_id    uuid primary key references public.events (event_id) on delete cascade,
  ops_id      varchar(10) unique check (ops_id ~ '^E[0-9]{1,6}$'),
  web_values  jsonb not null default '{}' check (jsonb_typeof(web_values) = 'object'),
  ops_values  jsonb not null default '{}' check (jsonb_typeof(ops_values) = 'object'),
  linked_by   uuid references public.profiles (user_id) on delete set null,
  linked_at   timestamptz not null default now(),
  synced_at   timestamptz
);
comment on table public.ops_links is 'CR-12: the same event in Partnerships Ops, and the details both sides last agreed on.';

-- D15: changes from Partnerships Ops that need an admin (FR-84, FR-85).
create table if not exists public.ops_changes (
  change_id   uuid primary key default gen_random_uuid(),
  event_id    uuid not null references public.events (event_id) on delete cascade,
  kind        public.ops_change_kind not null,
  ops_id      varchar(10) not null,
  web_value   varchar(200),
  ops_value   varchar(300),
  status      public.ops_change_status not null default 'waiting',
  found_at    timestamptz not null default now(),
  decided_by  uuid references public.profiles (user_id) on delete set null,
  decided_at  timestamptz,
  updated_at  timestamptz not null default now()
);
comment on table public.ops_changes is 'CR-12: changes from Partnerships Ops that an admin accepts or declines.';
create unique index if not exists ops_changes_waiting_idx on public.ops_changes (event_id, kind) where status = 'waiting';
create index if not exists ops_changes_event_idx on public.ops_changes (event_id, ops_id);
drop trigger if exists ops_changes_updated_at on public.ops_changes;
create trigger ops_changes_updated_at before update on public.ops_changes for each row execute function public.set_updated_at();

-- Only admins read them, not while they preview another role. Nobody writes to them except through the functions below.
alter table public.ops_links enable row level security;
alter table public.ops_changes enable row level security;
drop policy if exists ops_links_admin_read on public.ops_links;
create policy ops_links_admin_read on public.ops_links for select to authenticated using (public.is_admin());
drop policy if exists ops_changes_admin_read on public.ops_changes;
create policy ops_changes_admin_read on public.ops_changes for select to authenticated using (public.is_admin());
revoke all on public.ops_links, public.ops_changes from anon, authenticated;
grant select on public.ops_links, public.ops_changes to authenticated;

-- =============================================================== 2. token (NFR-07)
create or replace function public.new_ops_token() returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_token text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  v_hash  text := encode(sha256(convert_to(v_token, 'UTF8')), 'hex');
  v_id    uuid;
begin
  select id into v_id from vault.secrets where name = 'ops_sync_token_hash';
  if v_id is null then
    perform vault.create_secret(v_hash, 'ops_sync_token_hash', 'Fingerprint of the Partnerships Ops sync token (CR-12)');
  else
    perform vault.update_secret(v_id, v_hash);
  end if;
  return v_token;
end $$;
revoke all on function public.new_ops_token() from public, anon, authenticated;

create or replace function public.ops_check(p_token text) returns void
language plpgsql stable security definer set search_path = '' as $$
begin
  if p_token is null or length(p_token) < 32 or not exists (
       select 1 from vault.decrypted_secrets
        where name = 'ops_sync_token_hash'
          and decrypted_secret = encode(sha256(convert_to(p_token, 'UTF8')), 'hex')) then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
end $$;
revoke all on function public.ops_check(text) from public, anon, authenticated;

-- What the web app says about the team: the team's name, Partnerships, or empty. The same words go to Ops (FR-80).
create or replace function public.ops_team(p_event_id uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case when e.status = 'cancelled' then 'Skipped: cancelled' when e.assigned_team_id is not null then t.name
              when e.partnerships_only or e.partnerships_attending then 'Partnerships' else '' end
    from public.events e left join public.teams t on t.team_id = e.assigned_team_id where e.event_id = p_event_id
$$;
revoke all on function public.ops_team(uuid) from public, anon, authenticated;

-- Changes whenever the link changes. The sync sends it back, so it never overwrites what an admin decided a moment ago.
create or replace function public.ops_sig(p_event_id uuid) returns text
language sql stable security definer set search_path = '' as $$
  select md5(coalesce(ops_id, '') || '|' || web_values::text || '|' || ops_values::text) from public.ops_links where event_id = p_event_id
$$;
revoke all on function public.ops_sig(uuid) from public, anon, authenticated;

-- =============================================================== 3. feed for the Apps Script (8.1)
-- Every upcoming event, without test events. "send" is true for those that belong in Ops: they have a team or Partnerships
-- goes. The others are only used to recognise an event that is already in Ops. No asks, amounts, notes or people (NFR-45).
create or replace function public.ops_export(p_token text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.ops_check(p_token);
  return jsonb_build_object(
    'today', public.manila_today(),
    'teams', (select coalesce(jsonb_agg(name order by length(name) desc, name), '[]') from public.teams),
    'events', (select coalesce(jsonb_agg(jsonb_build_object(
          'event_id', e.event_id, 'title', e.title, 'start', e.start_date, 'end', coalesce(e.end_date, e.start_date),
          'region', e.region, 'type', e.event_type, 'cancelled', e.status = 'cancelled', 'team', public.ops_team(e.event_id),
          'assign_by', e.assign_by,
          'send', e.status = 'open' and (e.assigned_team_id is not null or e.partnerships_only or e.partnerships_attending),
          'invites', exists (select 1 from public.event_invites i where i.event_id = e.event_id and i.status in ('queued', 'sent', 'removing')),
          'link', case when l.event_id is not null then jsonb_build_object('ops_id', l.ops_id, 'web', l.web_values, 'ops', l.ops_values,
            'sig', public.ops_sig(l.event_id)) end)
          order by e.start_date, e.created_at), '[]')
        from public.events e left join public.ops_links l using (event_id)
       where not e.is_test and coalesce(e.end_date, e.start_date) >= public.manila_today()),
    'linked', (select coalesce(jsonb_agg(ops_id), '[]') from public.ops_links where ops_id is not null),
    'not_same', (select coalesce(jsonb_agg(distinct event_id::text || '|' || ops_id), '[]') from public.ops_changes where kind = 'same_event' and status = 'kept'),
    'waiting', (select coalesce(jsonb_agg(jsonb_build_object('event_id', event_id, 'kind', kind, 'ops_id', ops_id, 'ops_value', ops_value)), '[]')
                  from public.ops_changes where status = 'waiting'),
    'finds', (select coalesce(jsonb_agg(jsonb_build_object('ops_id', ops_id, 'status', status, 'title', title, 'start', start_date,
                  'end', coalesce(end_date, start_date), 'region', region, 'type', event_type)), '[]')
                from public.event_finds where source = 'ops'));
end $$;
revoke all on function public.ops_export(text) from public, authenticated;
grant execute on function public.ops_export(text) to anon;

-- =============================================================== 4. results from the Apps Script (8.5)
-- p: seen    [{event_id, sig}]                             the links as the script read them, one for each event below
--    links   [{event_id, ops_id, web: {}, ops: {}}]           details both sides now agree on
--    changes [{event_id, field, was, value, ops_value}]          simple changes made in Ops, saved only if the event still says "was"
--    asks    [{event_id, ops_id, kind, web_value, ops_value}]    changes that wait for an admin
--    clear   [{event_id, kind}]                                 waiting changes that no longer exist
--    finds, finds_gone, log, run
create or replace function public.ops_apply(p_token text, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r jsonb; v_event public.events; v_now text; v_f text; v_v text; v_a date; v_b date; v_ok boolean;
  v_skip uuid[] := '{}'; n_changes int := 0; n_asks int := 0; n_finds int := 0; n_errors int := 0; n_late int := 0;
begin
  perform public.ops_check(p_token);
  perform set_config('app.via', 'Partnerships Ops', true);

  -- Lock the events first, always in the same order. Leave out those deleted or decided on since the script read them:
  -- the next run compares them again.
  for r in select * from jsonb_array_elements(coalesce(p -> 'seen', '[]')) order by value ->> 'event_id' loop
    perform 1 from public.events where event_id = (r ->> 'event_id')::uuid for update;
    if not found or public.ops_sig((r ->> 'event_id')::uuid) is distinct from r ->> 'sig' then v_skip := v_skip || (r ->> 'event_id')::uuid; n_late := n_late + 1; end if;
  end loop;

  for r in select * from jsonb_array_elements(coalesce(p -> 'links', '[]')) loop
    continue when (r ->> 'event_id')::uuid = any (v_skip) or not exists (select 1 from public.events where event_id = (r ->> 'event_id')::uuid);
    if r ->> 'ops_id' is not null and exists (select 1 from public.ops_links where ops_id = r ->> 'ops_id' and event_id <> (r ->> 'event_id')::uuid) then continue; end if;
    insert into public.ops_links as l (event_id, ops_id, web_values, ops_values, synced_at)
    values ((r ->> 'event_id')::uuid, r ->> 'ops_id', coalesce(r -> 'web', '{}'), coalesce(r -> 'ops', '{}'), now())
    on conflict (event_id) do update set ops_id = coalesce(l.ops_id, excluded.ops_id),
      web_values = (case when l.ops_id is null and excluded.ops_id is not null then '{}' else l.web_values end) || excluded.web_values,
      ops_values = l.ops_values || excluded.ops_values, synced_at = now();
  end loop;

  for r in select * from jsonb_array_elements(coalesce(p -> 'changes', '[]')) loop
    continue when (r ->> 'event_id')::uuid = any (v_skip);
    select * into v_event from public.events where event_id = (r ->> 'event_id')::uuid for update;
    continue when v_event.event_id is null or not exists (select 1 from public.ops_links where event_id = v_event.event_id and ops_id is not null);
    v_f := r ->> 'field'; v_v := r ->> 'value';
    v_now := case v_f when 'name' then v_event.title when 'dates' then v_event.start_date || '|' || coalesce(v_event.end_date, v_event.start_date)
                      when 'region' then v_event.region::text when 'type' then v_event.event_type::text end;
    -- Changed in the web app a moment ago: leave it, the next run compares again and the web app wins (FR-82).
    if v_now is null or v_now is distinct from r ->> 'was' then n_late := n_late + 1; continue; end if;
    begin
      if v_f = 'name' then update public.events set title = v_v where event_id = v_event.event_id;
      elsif v_f = 'dates' then
        v_a := split_part(v_v, '|', 1)::date; v_b := split_part(v_v, '|', 2)::date;
        update public.events set start_date = v_a, end_date = case when v_b > v_a then v_b end where event_id = v_event.event_id;
      elsif v_f = 'region' then update public.events set region = v_v::public.region where event_id = v_event.event_id;
      else update public.events set event_type = v_v::public.event_type where event_id = v_event.event_id; end if;
      update public.ops_links set web_values = web_values || jsonb_build_object(v_f, v_v),
             ops_values = ops_values || jsonb_build_object(v_f, r ->> 'ops_value'), synced_at = now() where event_id = v_event.event_id;
      n_changes := n_changes + 1;
    exception when others then
      -- Not a value the web app can keep: log it once and leave the event as it is.
      update public.ops_links set ops_values = ops_values || jsonb_build_object(v_f, r ->> 'ops_value') where event_id = v_event.event_id;
      insert into public.audit_log (actor_id, action, entity_type, entity_id, event_id, outcome, details)
      values (null, 'ops_sync.change', 'ops_sync', v_event.event_id::text, v_event.event_id, 'failed',
              jsonb_build_object('field', v_f, 'ops', left(r ->> 'ops_value', 300), 'error', left(sqlerrm, 300)));
      n_errors := n_errors + 1;
    end;
  end loop;

  for r in select * from jsonb_array_elements(coalesce(p -> 'clear', '[]')) loop
    continue when (r ->> 'event_id')::uuid = any (v_skip);
    update public.ops_changes c set decided_at = now(),
           status = case when (c.kind = 'team' and public.ops_team(c.event_id) is not distinct from coalesce(c.ops_value, ''))
                         or (c.kind = 'status' and public.ops_team(c.event_id) = '') then 'accepted' else 'kept' end::public.ops_change_status
     where c.event_id = (r ->> 'event_id')::uuid and c.kind = (r ->> 'kind')::public.ops_change_kind and c.status = 'waiting' and c.kind <> 'same_event';
    -- "Is this the same event?" is not a no when the question went away by itself.
    delete from public.ops_changes c where c.event_id = (r ->> 'event_id')::uuid and c.kind = 'same_event' and r ->> 'kind' = 'same_event' and c.status = 'waiting';
  end loop;

  for r in select * from jsonb_array_elements(coalesce(p -> 'asks', '[]')) loop
    continue when (r ->> 'event_id')::uuid = any (v_skip) or not exists (select 1 from public.events where event_id = (r ->> 'event_id')::uuid);
    insert into public.ops_changes as c (event_id, kind, ops_id, web_value, ops_value)
    values ((r ->> 'event_id')::uuid, (r ->> 'kind')::public.ops_change_kind, r ->> 'ops_id', left(r ->> 'web_value', 200), left(r ->> 'ops_value', 300))
    on conflict (event_id, kind) where status = 'waiting' do update
      set ops_id = excluded.ops_id, web_value = excluded.web_value, ops_value = excluded.ops_value, found_at = now()
      where (c.ops_id, c.ops_value) is distinct from (excluded.ops_id, excluded.ops_value);
    if found then n_asks := n_asks + 1; end if;
  end loop;

  -- New Go events in Ops. A find that an admin already published or dismissed stays as it is.
  for r in select * from jsonb_array_elements(coalesce(p -> 'finds', '[]')) loop
    begin
      insert into public.event_finds as f (source, ops_id, title, start_date, end_date, region, event_type)
      values ('ops', r ->> 'ops_id', left(coalesce(nullif(trim(r ->> 'title'), ''), '(No name)'), 200), (r ->> 'start')::date,
              case when (r ->> 'end')::date > (r ->> 'start')::date then (r ->> 'end')::date end, nullif(r ->> 'region', '')::public.region,
              coalesce(nullif(r ->> 'type', ''), 'Public')::public.event_type)
      on conflict (ops_id) where ops_id is not null do update set title = excluded.title, start_date = excluded.start_date, end_date = excluded.end_date,
        region = excluded.region, event_type = excluded.event_type
        where f.status = 'new' and (f.title, f.start_date, f.end_date, f.region, f.event_type) is distinct from
              (excluded.title, excluded.start_date, excluded.end_date, excluded.region, excluded.event_type);
      if found then n_finds := n_finds + 1; end if;
    exception when others then
      n_errors := n_errors + 1;
      raise warning 'Find % not saved: %', r ->> 'ops_id', sqlerrm;
    end;
  end loop;
  delete from public.event_finds where source = 'ops' and status = 'new' and ops_id in (select jsonb_array_elements_text(coalesce(p -> 'finds_gone', '[]')));

  -- What the sync did in Ops, and what it replaced (FR-82, FR-86).
  for r in select * from jsonb_array_elements(coalesce(p -> 'log', '[]')) loop
    v_ok := coalesce((r ->> 'ok')::boolean, true);
    insert into public.audit_log (actor_id, action, entity_type, entity_id, event_id, outcome, details)
    select null, 'ops_sync.' || case when r ->> 'action' in ('add', 'send', 'kept') then r ->> 'action' else 'send' end, 'ops_sync', r ->> 'event_id',
           e.event_id, case when v_ok then 'success' else 'failed' end::public.audit_outcome,
           jsonb_strip_nulls(jsonb_build_object('ops_id', r ->> 'ops_id', 'title', e.title, 'what', left(r ->> 'what', 500), 'error', left(r ->> 'error', 300)))
      from (select 1) x left join public.events e on e.event_id = (r ->> 'event_id')::uuid;
  end loop;

  -- One entry for each run of the Claude task. Admins see the latest one on the Approvals page.
  r := p -> 'run';
  if r is not null and jsonb_typeof(r) = 'object' and not exists (select 1 from public.audit_log where entity_type = 'ops_sync' and action = 'ops_sync.run' and entity_id = r ->> 'run_id') then
    insert into public.audit_log (actor_id, action, entity_type, entity_id, outcome, details)
    values (null, 'ops_sync.run', 'ops_sync', left(r ->> 'run_id', 60), case when coalesce((r ->> 'ok')::boolean, false) then 'success' else 'failed' end::public.audit_outcome,
            jsonb_strip_nulls(jsonb_build_object('finished', r ->> 'finished', 'outcome', left(r ->> 'outcome', 20), 'applied', (r ->> 'applied')::int,
              'skipped', (r ->> 'skipped')::int, 'errors', (r ->> 'errors')::int, 'note', left(r ->> 'note', 300))));
  end if;
  return jsonb_build_object('changes', n_changes, 'asks', n_asks, 'finds', n_finds, 'errors', n_errors, 'later', n_late);
end $$;
revoke all on function public.ops_apply(text, jsonb) from public, authenticated;
grant execute on function public.ops_apply(text, jsonb) to anon;

-- =============================================================== 5. admins decide (8.6, FR-84, FR-85)
-- p_action: accept or keep. p_value: the exact region, when Ops says only Visayas.
create or replace function public.decide_ops_change(p_change_id uuid, p_action text, p_value text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c public.ops_changes; v_event public.events; v_link public.ops_links; v_f text; v_new text; v_a date; v_b date;
begin
  -- False for an admin who is previewing another role (CR-01).
  if not public.is_admin() then raise exception 'Only admins can decide on changes from Partnerships Ops.' using errcode = '42501'; end if;
  if p_action not in ('accept', 'keep') then raise exception 'Unknown decision.'; end if;
  -- Lock the event before the change, like every other action (NFR-14).
  select e.* into v_event from public.events e join public.ops_changes x using (event_id) where x.change_id = p_change_id for update of e;
  select * into c from public.ops_changes where change_id = p_change_id for update;
  if c.change_id is null then raise exception 'This change is no longer there.'; end if;
  if c.status <> 'waiting' then raise exception 'This change was already handled.'; end if;
  select * into v_link from public.ops_links where event_id = c.event_id;
  v_f := c.kind::text;

  if c.kind = 'same_event' then
    if p_action = 'accept' then
      if v_link.ops_id is not null then raise exception 'This event is already linked to % in Partnerships Ops.', v_link.ops_id; end if;
      if exists (select 1 from public.ops_links where ops_id = c.ops_id) then raise exception '% is already linked to another event.', c.ops_id; end if;
      insert into public.ops_links (event_id, ops_id, linked_by) values (c.event_id, c.ops_id, auth.uid())
      on conflict (event_id) do update set ops_id = excluded.ops_id, web_values = '{}', ops_values = '{}', linked_by = excluded.linked_by, linked_at = now();
      delete from public.event_finds where ops_id = c.ops_id and status = 'new';
    end if;
  elsif c.kind = 'missing' then
    -- accept: leave it out of Ops from now on. keep: add it to Ops again.
    update public.ops_links set ops_id = null, ops_values = '{}', web_values = case when p_action = 'accept' then '{"left_out": true}' else '{}' end::jsonb
     where event_id = c.event_id;
  elsif v_link.ops_id is null then
    raise exception 'This event is no longer linked to Partnerships Ops.';
  elsif p_action = 'keep' then
    -- Empty agreed value: the next sync sends ours to Ops again.
    update public.ops_links set web_values = web_values || jsonb_build_object(v_f, null) where event_id = c.event_id;
  else
    if c.kind = 'name' then
      v_new := c.ops_value; update public.events set title = v_new where event_id = c.event_id;
    elsif c.kind = 'dates' then
      begin
        v_a := split_part(c.ops_value, '|', 1)::date; v_b := split_part(c.ops_value, '|', 2)::date;
      exception when others then raise exception 'Partnerships Ops does not have a valid date. Correct it there, or keep ours.'; end;
      if v_b < v_a then raise exception 'In Partnerships Ops the end date is before the start date. Correct it there, or keep ours.'; end if;
      v_new := v_a || '|' || v_b; update public.events set start_date = v_a, end_date = case when v_b > v_a then v_b end where event_id = c.event_id;
    elsif c.kind = 'region' then
      v_new := coalesce(nullif(p_value, ''), c.ops_value);
      if not v_new = any (enum_range(null::public.region)::text[]) then raise exception 'Pick the region first.'; end if;
      update public.events set region = v_new::public.region where event_id = c.event_id;
    elsif c.kind = 'team' then
      v_new := public.ops_team(c.event_id);
      if v_new is distinct from (case when c.ops_value like 'Skipped%' then '' else coalesce(c.ops_value, '') end) then
        raise exception 'Assign or drop the team first, then accept this change.';
      end if;
    else
      if public.ops_team(c.event_id) <> '' then raise exception 'Drop the team first, then accept this change.'; end if;
      v_new := 'any';
    end if;
    update public.ops_links set web_values = web_values || jsonb_build_object(v_f, v_new) where event_id = c.event_id;
  end if;

  update public.ops_changes set status = case p_action when 'accept' then 'accepted' else 'kept' end::public.ops_change_status,
         decided_by = auth.uid(), decided_at = now() where change_id = c.change_id;
  insert into public.audit_log (actor_id, action, entity_type, entity_id, event_id, details)
  values (auth.uid(), case p_action when 'accept' then 'ops_sync.accept' else 'ops_sync.keep' end, 'ops_sync', c.event_id::text, c.event_id,
          jsonb_strip_nulls(jsonb_build_object('kind', c.kind, 'ops_id', c.ops_id, 'title', v_event.title, 'ours', c.web_value, 'ops', c.ops_value)));
  return jsonb_build_object('change_id', c.change_id, 'event_id', c.event_id, 'kind', c.kind, 'action', p_action);
end $$;
revoke all on function public.decide_ops_change(uuid, text, text) from public, anon;
grant execute on function public.decide_ops_change(uuid, text, text) to authenticated;

-- =============================================================== 6. functions that change a little
-- Publishing a find from Ops links the new event to it (FR-83).
create or replace function public.publish_find(p_find_id uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = '' as $$
declare v_find public.event_finds; v_id uuid;
begin
  if not public.is_admin() then raise exception 'Only admins can publish finds.' using errcode = '42501'; end if;
  select * into v_find from public.event_finds where find_id = p_find_id for update;
  if v_find.find_id is null then raise exception 'This find is no longer listed.'; end if;
  if v_find.status <> 'new' then raise exception 'This find was already %.', v_find.status; end if;
  if nullif(trim(p ->> 'title'), '') is null or nullif(p ->> 'start_date', '') is null then raise exception 'Add the name and date.'; end if;
  if v_find.source = 'ops' and exists (select 1 from public.ops_links where ops_id = v_find.ops_id) then
    raise exception 'This event is already linked to Partnerships Ops.';
  end if;
  if exists (select 1 from public.events where gcal_calendar = v_find.gcal_calendar and gcal_event_id = v_find.gcal_event_id) then
    raise exception 'An event already owns this calendar entry.';
  end if;
  insert into public.events (title, start_date, end_date, time_text, venue, city, region, event_type, organizer, url, notes,
                             origin, created_by, gcal_calendar, gcal_event_id)
  values (trim(p ->> 'title'), (p ->> 'start_date')::date, nullif(p ->> 'end_date', '')::date, nullif(trim(p ->> 'time_text'), ''),
          nullif(trim(p ->> 'venue'), ''), nullif(trim(p ->> 'city'), ''), coalesce(nullif(p ->> 'region', ''), 'Metro Manila')::public.region,
          coalesce(nullif(p ->> 'event_type', ''), 'Public')::public.event_type, nullif(trim(p ->> 'organizer'), ''),
          nullif(trim(p ->> 'url'), ''), nullif(p ->> 'notes', ''),
          case v_find.source when 'ops' then 'ops' else 'calendar' end::public.event_origin, auth.uid(), v_find.gcal_calendar, v_find.gcal_event_id)
  returning event_id into v_id;
  -- A find from Ops stays linked to its event there. The empty values mean: compare every detail at the next sync.
  if v_find.source = 'ops' then
    insert into public.ops_links (event_id, ops_id, linked_by) values (v_id, v_find.ops_id, auth.uid());
  end if;
  update public.event_finds set status = 'published', event_id = v_id, decided_by = auth.uid(), decided_at = now()
   where find_id = p_find_id;
  return v_id;
end $$;

-- Changes saved by the sync are marked in the change history (FR-86).
create or replace function public.audit_row() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_entity public.audit_entity := tg_argv[0]::public.audit_entity;
  v_old jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  v_new jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  v_row jsonb := coalesce(v_new, v_old);
  v_diff jsonb;
  v_id text;
  v_event uuid;
  v_actor public.profiles;
begin
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(key, jsonb_build_object('old', v_old -> key, 'new', value)) into v_diff
      from jsonb_each(v_new) where key <> 'updated_at' and v_old -> key is distinct from value;
    if v_diff is null then return null; end if;   -- nothing that matters changed
    -- Sync bookkeeping (CR-04) is logged by gcal_report as calendar_sync entries, not as event changes.
    if v_entity = 'event' and not exists (select 1 from jsonb_object_keys(v_diff) k
                                         where k not in ('gcal_calendar', 'gcal_event_id', 'gcal_synced_at')) then
      return null;
    end if;
    if v_entity = 'profile' and not (v_diff ? 'role' or v_diff ? 'team_id' or v_diff ? 'preview_role' or v_diff ? 'preview_team_id' or v_diff ? 'full_name') then
      return null;
    end if;
  else
    v_diff := v_row;
  end if;

  v_id := coalesce(v_row ->> 'event_id', v_row ->> 'request_id', v_row ->> 'decision_id', v_row ->> 'user_id', v_row ->> 'team_id');
  if v_entity = 'request' then v_id := v_row ->> 'request_id'; end if;
  if v_entity = 'pre_assignment' then v_id := v_row ->> 'pre_assignment_id'; end if;
  if v_entity = 'event_find' then v_id := v_row ->> 'find_id'; v_event := nullif(v_row ->> 'event_id', '')::uuid; end if;
  if v_entity = 'team_contact' then v_id := v_row ->> 'contact_id'; end if;
  if v_entity = 'event_invite' then v_id := v_row ->> 'invite_id'; v_event := (v_row ->> 'event_id')::uuid; end if;
  if v_entity = 'decision' then
    v_id := v_row ->> 'decision_id';
    select event_id into v_event from public.requests where request_id = (v_row ->> 'request_id')::uuid;
  elsif v_entity in ('event', 'request', 'event_ops') then
    v_event := (v_row ->> 'event_id')::uuid;
  end if;

  -- An event being deleted (with its requests and ops) can no longer be linked.
  if v_event is not null and not exists (select 1 from public.events where event_id = v_event) then
    v_event := null;
  end if;

  -- A change made while an admin previews another role is marked with the role and team previewed.
  select * into v_actor from public.profiles where user_id = auth.uid();
  if v_actor.role = 'admin' and v_actor.preview_role is not null then
    v_diff := v_diff || jsonb_build_object('preview', jsonb_build_object('role', v_actor.preview_role, 'team_id', v_actor.preview_team_id));
  end if;
  -- An email in a pre-assignment change keeps the history readable even after the entry is gone.
  if v_entity in ('event_invite', 'team_contact') and tg_op = 'UPDATE' then
    v_diff := v_diff || jsonb_build_object('email', v_row ->> 'email');
  end if;
  if v_entity = 'pre_assignment' and tg_op = 'UPDATE' then
    v_diff := v_diff || jsonb_build_object('email', v_row ->> 'email');
  end if;

  -- A change that the Partnerships Ops sync saved says so (CR-12).
  if v_actor.user_id is null and coalesce(current_setting('app.via', true), '') <> '' then
    v_diff := v_diff || jsonb_build_object('via', current_setting('app.via', true));
  end if;

  insert into public.audit_log (actor_id, action, entity_type, entity_id, event_id, details)
  values (v_actor.user_id, v_entity::text || '.' || lower(tg_op), v_entity, v_id, v_event, v_diff);
  return null;
end $$;

-- A backup made before a new table existed can still be restored into a database that has the table (NFR-16).
create or replace function public.backup_export(p_token text) returns jsonb
language plpgsql stable security definer set search_path = '' set statement_timeout = '60s' as $$
declare
  r        record;
  v_cols   text;
  v_rows   text;
  v_n      bigint;
  v_data   text := '';
  v_after  text := '';
  v_check  text := '';
  v_tables text;
  v_counts jsonb := '{}';
  v_blank  jsonb;
  v_made   text := to_char(now() at time zone 'Asia/Manila', 'YYYY-MM-DD HH24:MI');
begin
  perform public.backup_check(p_token);

  -- Passwords and one-time codes of sign-in accounts are left out: people sign in again with Google or an email link.
  v_blank := '{"encrypted_password":"","confirmation_token":"","recovery_token":"","email_change_token_new":"",
               "email_change_token_current":"","email_change":"","phone_change":"","phone_change_token":"","reauthentication_token":""}';

  for r in
    select n.nspname as s, c.relname as t, c.oid as id
      from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where c.relkind = 'r' and (n.nspname = 'public' or (n.nspname = 'auth' and c.relname in ('users', 'identities')))
     order by n.nspname, c.relname = 'identities', c.relname
  loop
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into v_cols
      from pg_catalog.pg_attribute a
     where a.attrelid = r.id and a.attnum > 0 and not a.attisdropped and a.attgenerated = '';

    if r.s = 'auth' and r.t = 'users' then
      execute 'select count(*), string_agg((to_jsonb(x) || $1)::text, E'',\n'' order by x.created_at) from auth.users x' into v_n, v_rows using v_blank;
    else
      execute format('select count(*), string_agg(to_jsonb(x)::text, E'',\n'') from %I.%I x', r.s, r.t) into v_n, v_rows;
    end if;
    v_counts := v_counts || jsonb_build_object(case when r.s = 'auth' then 'auth.' else '' end || r.t, v_n);

    if v_n > 0 then
      v_data := v_data || format(E'-- %s.%s: %s row(s)\ninsert into %I.%I (%s)%s\nselect %s from jsonb_populate_recordset(null::%I.%I, %L::jsonb)%s;\n\n',
        r.s, r.t, v_n, r.s, r.t, v_cols, case when r.s = 'public' then ' overriding system value' else '' end,
        v_cols, r.s, r.t, E'[\n' || v_rows || E'\n]', case when r.s = 'auth' then ' on conflict do nothing' else '' end);
    end if;
    if r.s = 'public' then v_tables := concat_ws(', ', v_tables, format('public.%I', r.t)); end if;
    v_check := v_check || case when v_check = '' then '' else E'\nunion all ' end
      || format('select %L as table_name, %s as in_backup, (select count(*) from %I.%I) as now_in_project', r.s || '.' || r.t, v_n, r.s, r.t);
  end loop;

  -- Numbered IDs continue after the highest one restored.
  for r in
    select c.relname as t, a.attname as col
      from pg_catalog.pg_attribute a join pg_catalog.pg_class c on c.oid = a.attrelid
     where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and a.attidentity <> '' and not a.attisdropped
     order by 1
  loop
    v_after := v_after || format(E'select setval(pg_get_serial_sequence(%L, %L), (select coalesce(max(%I), 0) + 1 from public.%I), false);\n',
      'public.' || quote_ident(r.t), r.col, r.col, r.t);
  end loop;

  return jsonb_build_object('made_at', v_made, 'counts', v_counts, 'file',
    '-- Partnerships Events Calendar: database backup made ' || v_made || E', Philippine time.\n'
    || E'-- It holds names, work emails and event records. Keep it only where admins can read it (NFR-16).\n--\n'
    || E'-- To restore into a new Supabase project: run every file in supabase/migrations first, then run this whole file.\n'
    || E'-- It stops without changing anything if the project already has people in it. See apps-script-backup/README.md.\n\n'
    || E'begin;\n'
    || E'-- set local backup.replace = ''yes'';  -- DANGER: remove the first two dashes only to replace ALL data in a project that is in use\n'
    || E'do $guard$ begin\n  if coalesce(current_setting(''backup.replace'', true), '''') <> ''yes'' and exists (select 1 from public.profiles) then\n'
    || E'    raise exception ''This project already has people in it, so nothing was restored. Restore into a new project.'';\n  end if;\nend $guard$;\n'
    || E'set local session_replication_role = replica;  -- no triggers while the rows go in\n'
    || 'truncate table ' || v_tables || E' cascade;  -- cascade: also empties tables that were added after this backup\n\n' || v_data
    || E'-- Anyone who signed in after this backup was made starts again as a viewer.\n'
    || E'insert into public.profiles (user_id, email, role)\nselect u.id, lower(u.email), ''viewer'' from auth.users u\n'
    || E' where u.email like ''%@firstcircle.com'' and not exists (select 1 from public.profiles p where p.user_id = u.id or p.email = lower(u.email));\n\n'
    || v_after || E'commit;\n\n-- Check: the two numbers should match on every row. After replacing a project in use, users and profiles can be higher.\n' || v_check || E'\norder by 1;\n');
end $$;

-- Live updates for the Approvals page (NFR-19).
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'ops_changes') then
      alter publication supabase_realtime add table public.ops_changes;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'ops_links') then
      alter publication supabase_realtime add table public.ops_links;
    end if;
  end if;
end $$;

commit;

-- Check: expect four rows that all say true.
select 'the two sync tables are there, for admins only' as fix, (select count(*) from pg_class where relnamespace = 'public'::regnamespace
  and relname in ('ops_links', 'ops_changes') and relrowsecurity) = 2 and not has_table_privilege('anon', 'public.ops_links', 'select')
  and not has_table_privilege('authenticated', 'public.ops_changes', 'insert') as installed
union all select 'finds can come from Partnerships Ops', exists (select 1 from information_schema.columns where table_schema = 'public'
  and table_name = 'event_finds' and column_name = 'ops_id')
union all select 'only admins can decide on a change', has_function_privilege('authenticated', 'public.decide_ops_change(uuid, text, text)', 'execute')
  and not has_function_privilege('anon', 'public.decide_ops_change(uuid, text, text)', 'execute')
union all select 'the sync needs its token', has_function_privilege('anon', 'public.ops_export(text)', 'execute')
  and not has_function_privilege('authenticated', 'public.new_ops_token()', 'execute') and not has_function_privilege('anon', 'public.new_ops_token()', 'execute');
