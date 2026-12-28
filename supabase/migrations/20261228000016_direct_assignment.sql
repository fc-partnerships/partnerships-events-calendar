-- Partnerships Events Calendar: an admin assigns a team to an event in one step (change request CR-09; Test Build Version 1.14.0).
-- Run after 20261228000015_regional_teams.sql. Safe to run again.
--
-- Before running this file, paste the new apps-script-email/Code.gs into the email script. It knows the new kind of email
-- (assigned). The old script would report that email as failed until it is replaced.

alter type public.notification_kind add value if not exists 'assigned';

begin;

-- True for a request that an admin made by assigning the team directly. An event with a team always has a request behind it,
-- and dropping, emails and event packs depend on it, so a direct assignment is saved as an approved request with this mark.
alter table public.requests add column if not exists is_direct boolean not null default false;

-- =============================================================== assign a team (FR-74 to FR-77, UC 21)
-- p: event_id, team_id, request_id (one ID per form, so a form sent twice is saved once), own_request (the team's own request,
--    when it has one), the asks, headcount, people, note, decline (the waiting requests to decline) and decline_note.
create or replace function public.assign_team(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_id      uuid := coalesce(nullif(p ->> 'request_id', '')::uuid, gen_random_uuid());
  v_own_id  uuid := nullif(p ->> 'own_request', '')::uuid;
  v_team    smallint := (p ->> 'team_id')::smallint;
  v_note    text := nullif(trim(p ->> 'note'), '');
  v_dnote   text := nullif(trim(p ->> 'decline_note'), '');
  v_drop    uuid[] := array(select jsonb_array_elements_text(coalesce(nullif(p -> 'decline', 'null'::jsonb), '[]'::jsonb))::uuid);
  v_event   public.events;
  v_own     public.requests;
  v_outcome public.decision_outcome := 'approved';
  v_declined int := 0;
  a_attend  boolean := coalesce((p ->> 'ask_attend')::boolean, false);
  a_booth   boolean := coalesce((p ->> 'ask_booth')::boolean, false);
  a_speak   boolean := coalesce((p ->> 'ask_speaking')::boolean, false);
  a_coll    boolean := coalesce((p ->> 'ask_collaterals')::boolean, false);
  a_spons   boolean := coalesce((p ->> 'ask_sponsorship')::boolean, false);
  a_amount  numeric := coalesce((p ->> 'sponsorship_amount')::numeric, 0);
begin
  -- False for an admin who is previewing another role, so a preview cannot assign a team (CR-01).
  if not public.is_admin() then raise exception 'Only admins can assign a team.'; end if;
  if v_team is null or not exists (select 1 from public.teams where team_id = v_team) then raise exception 'Pick a team first.'; end if;

  -- Lock the event before its requests, like every other action (NFR-14).
  select * into v_event from public.events where event_id = (p ->> 'event_id')::uuid for update;
  if not found then raise exception 'This event is not on the calendar.'; end if;

  -- Sent again because the first answer was lost: it is already saved (NFR-31).
  if v_event.assigned_request_id = coalesce(v_own_id, v_id)
     and exists (select 1 from public.decisions where request_id = v_event.assigned_request_id
                 and decided_by = auth.uid() and outcome in ('approved', 'partial')) then
    return jsonb_build_object('request_id', v_event.assigned_request_id, 'event_id', v_event.event_id, 'repeat', true, 'declined', 0);
  end if;

  if v_event.partnerships_only then raise exception 'This event is set to Partnerships only. Open it to teams first.'; end if;
  if v_event.status = 'cancelled' then raise exception 'This event is cancelled.'; end if;
  if coalesce(v_event.end_date, v_event.start_date) < public.manila_today() then raise exception 'This event is over.'; end if;
  if v_event.assigned_team_id is not null then raise exception 'Another team already has this event. Drop them first.'; end if;
  if cardinality(v_drop) > 0 and v_dnote is null then raise exception 'Add a note for the teams you are declining.'; end if;

  select * into v_own from public.requests
   where event_id = v_event.event_id and team_id = v_team and kind = 'join' and status in ('pending', 'revise') for update;
  if v_own.request_id is distinct from v_own_id then
    -- The team sent, changed or withdrew its request while the form was open.
    raise exception 'This team''s request for the event has just changed. Close this form and open it again.';
  end if;

  if v_own_id is null then
    -- No request from the team: save one that is approved from the start.
    if not (a_attend or a_booth or a_speak or a_coll or a_spons) then a_attend := true; end if;
    if a_spons and (a_amount <= 0 or nullif(trim(p ->> 'sponsorship_note'), '') is null) then
      raise exception 'Add the sponsorship amount and details.';
    end if;
    if not a_spons then a_amount := 0; end if;
    insert into public.requests (request_id, created_at, kind, event_id, team_id, submitted_by, status, is_direct,
      ask_attend, ask_booth, ask_speaking, ask_collaterals, ask_sponsorship, sponsorship_amount, sponsorship_note, headcount, people)
    values (v_id, clock_timestamp(), 'join', v_event.event_id, v_team, auth.uid(), 'approved', true,
      a_attend, a_booth, a_speak, a_coll, a_spons, a_amount, case when a_spons then trim(p ->> 'sponsorship_note') end,
      (p ->> 'headcount')::smallint, nullif(trim(p ->> 'people'), ''));
  else
    -- The team's own request: approve it under the same rules as decide_request (FR-32).
    v_id := v_own_id;
    a_attend := a_attend and v_own.ask_attend; a_booth := a_booth and v_own.ask_booth; a_speak := a_speak and v_own.ask_speaking;
    a_coll := a_coll and v_own.ask_collaterals; a_spons := a_spons and v_own.ask_sponsorship;
    if not (a_attend or a_booth or a_speak or a_coll or a_spons) then raise exception 'Tick at least one item to approve.'; end if;
    if not a_spons then a_amount := 0;
    elsif a_amount <= 0 or a_amount > v_own.sponsorship_amount then
      raise exception 'The approved amount must be more than 0 and no more than the amount asked for.';
    end if;
    if (v_own.ask_attend and not a_attend) or (v_own.ask_booth and not a_booth) or (v_own.ask_speaking and not a_speak)
       or (v_own.ask_collaterals and not a_coll) or (v_own.ask_sponsorship and not a_spons)
       or (a_spons and a_amount < v_own.sponsorship_amount) then v_outcome := 'partial'; end if;
    update public.requests set status = v_outcome::text::public.request_status where request_id = v_id;
  end if;

  update public.events set assigned_team_id = v_team, assigned_request_id = v_id, assigned_at = now() where event_id = v_event.event_id;
  insert into public.decisions (request_id, outcome, ok_attend, ok_booth, ok_speaking, ok_collaterals, ok_sponsorship,
                                ok_sponsorship_amount, note, decided_by, is_test)
    values (v_id, v_outcome, a_attend, a_booth, a_speak, a_coll, a_spons, case when a_spons then a_amount end, v_note, auth.uid(),
            coalesce(v_own.is_test, false));

  -- Decline the waiting teams the admin saw and chose to decline (FR-76). A team that joined after that stays on the list.
  if cardinality(v_drop) > 0 then
    with gone as (
      update public.requests set status = 'declined'
       where event_id = v_event.event_id and kind = 'join' and status in ('pending', 'revise') and request_id = any (v_drop)
      returning request_id, is_test)
    insert into public.decisions (request_id, outcome, note, decided_by, is_test)
      select request_id, 'declined', v_dnote, auth.uid(), is_test from gone;
    get diagnostics v_declined = row_count;
  end if;

  return jsonb_build_object('request_id', v_id, 'event_id', v_event.event_id, 'status', v_outcome, 'direct', v_own_id is null, 'declined', v_declined);
end $$;
revoke all on function public.assign_team(jsonb) from public, anon;
grant execute on function public.assign_team(jsonb) to authenticated;

-- =============================================================== emails (FR-78)
-- Admins are not told about a request that an admin made by assigning a team.
create or replace function public.requests_queue_emails() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  begin
    if tg_op = 'INSERT' then
      if not new.is_direct then
        perform public.queue_emails(case when new.kind = 'propose' then 'new_proposal' else 'new_request' end::public.notification_kind, new);
      end if;
    elsif old.status = 'revise' and new.status = 'pending' then
      perform public.queue_emails('resubmitted', new);
    elsif new.status = 'withdrawn' and old.status <> 'withdrawn' then
      perform public.queue_emails('withdrawn', new);
    elsif new.drop_asked and not old.drop_asked then
      perform public.queue_emails('drop_asked', new);
    end if;
  exception when others then
    raise warning 'Email not queued for request %: %', new.request_id, sqlerrm;
  end;
  return null;
end $$;

-- The team's team leads are told that Partnerships assigned them, not that a request was approved.
create or replace function public.decisions_queue_emails() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_req public.requests;
begin
  begin
    select * into v_req from public.requests where request_id = new.request_id;
    perform public.queue_emails(case when v_req.is_direct and new.outcome = 'approved' then 'assigned' else
      case new.outcome when 'approved' then 'approved' when 'partial' then 'approved_changes'
        when 'revise' then 'sent_back' when 'declined' then 'declined' else 'team_dropped' end end::public.notification_kind, v_req, new);
  exception when others then
    raise warning 'Email not queued for decision %: %', new.decision_id, sqlerrm;
  end;
  return null;
end $$;
revoke all on function public.requests_queue_emails(), public.decisions_queue_emails() from public, anon, authenticated;

commit;

-- Check: expect three rows that all say true.
select 'direct assignments are marked' as fix, exists (select 1 from information_schema.columns where table_schema = 'public'
  and table_name = 'requests' and column_name = 'is_direct') as installed
union all select 'admins can assign a team', has_function_privilege('authenticated', 'public.assign_team(jsonb)', 'execute')
  and not has_function_privilege('anon', 'public.assign_team(jsonb)', 'execute')
union all select 'the new email is known', exists (select 1 from pg_enum e join pg_type t on t.oid = e.enumtypid
  where t.typname = 'notification_kind' and e.enumlabel = 'assigned');
