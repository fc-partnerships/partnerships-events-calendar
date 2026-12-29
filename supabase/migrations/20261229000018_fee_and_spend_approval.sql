-- Partnerships Events Calendar: fee to join, and the full list of asks that need spend approval (change request CR-11, part 2;
-- Test Build Version 1.16.0). Run after 20261228000017_monday_email.sql. Safe to run again.
--
-- Best order: first paste the new apps-script-email/Code.gs into the email script, then run this file. The old script keeps
-- working, but its emails would not show the fee or the spend approval reminder.

begin;

-- =============================================================== 1. the fee to join (FR-23, FR-26, FR-75)
-- It is not an ask, so a request still needs at least one ask. The amount stays empty while nobody knows it.
alter table public.requests add column if not exists join_fee boolean not null default false;
alter table public.requests add column if not exists join_fee_amount numeric(12,2);
alter table public.requests drop constraint if exists join_fee_amount_ok;
alter table public.requests add constraint join_fee_amount_ok check (join_fee_amount is null or (join_fee and join_fee_amount > 0));

-- =============================================================== 2. what needs spend approval (FR-38, OQ-04)
-- A sponsorship, a booth, a speaking slot, collaterals or giveaways, and any fee to join. Decisions already saved are worked out again.
-- Newer Postgres versions refuse to change this table while a function takes a whole decision as input. Section 4 puts it back,
-- in the same transaction, so the emails never miss it.
drop function if exists public.queue_emails(public.notification_kind, public.requests, public.decisions);
alter table public.decisions add column if not exists ok_join_fee boolean;
alter table public.decisions drop column if exists needs_spend_approval;
alter table public.decisions add column needs_spend_approval boolean generated always as
  (coalesce(ok_sponsorship, false) or coalesce(ok_booth, false) or coalesce(ok_speaking, false) or coalesce(ok_collaterals, false)
   or coalesce(ok_join_fee, false)) stored;
alter table public.decisions drop constraint if exists asks_only_when_approved;
alter table public.decisions add constraint asks_only_when_approved check (
  outcome in ('approved', 'partial')
  or (ok_attend is null and ok_booth is null and ok_speaking is null and ok_collaterals is null and ok_sponsorship is null and ok_join_fee is null));

-- The fee as saved: empty when there is no fee or nobody knows it, and never 0 or less.
create or replace function public.fee_amount(p_fee boolean, p_amount text) returns numeric
language plpgsql immutable set search_path = '' as $$
declare v numeric := round(nullif(trim(p_amount), '')::numeric, 2);
begin
  if not coalesce(p_fee, false) or v is null then return null; end if;
  if v <= 0 or v >= 10000000000 then raise exception 'The fee to join must be more than 0. Leave it empty if you don''t know it yet.'; end if;
  return v;
end $$;
revoke all on function public.fee_amount(boolean, text) from public, anon, authenticated;

-- =============================================================== 3. the forms (UC 04, UC 05, UC 06, UC 08, UC 21)
-- The same functions as before, now with the fee. A page that was opened before this update still works.
create or replace function public.submit_request(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_role public.user_role := public.app_role();
  v_team smallint;
  v_kind public.request_kind := coalesce((p ->> 'kind')::public.request_kind, 'join');
  v_event public.events;
  v_queue int;
  v_found boolean;
  v_id uuid := coalesce(nullif(p ->> 'request_id', '')::uuid, gen_random_uuid());   -- the form makes one ID, however often it is sent
begin
  if v_role = 'admin' then
    v_team := (p ->> 'team_id')::smallint;
  elsif v_role = 'team_lead' then
    v_team := public.my_team();
  else
    raise exception 'Only team leads can send requests.';
  end if;
  if v_team is null then raise exception 'Pick a team first.'; end if;

  if v_kind = 'join' then
    -- Lock the event so requests sent at the same moment are handled one at a time (NFR-30).
    select * into v_event from public.events where event_id = (p ->> 'event_id')::uuid for update;
    v_found := found;
  end if;

  -- Sent again because the first reply was lost: it is already saved, so answer as if it had just arrived (NFR-31).
  if exists (select 1 from public.requests where request_id = v_id and submitted_by = auth.uid()) then
    return jsonb_build_object('request_id', v_id, 'repeat', true, 'position', (
      select nullif(count(*), 0) from public.requests m join public.requests r on r.event_id = m.event_id and r.kind = 'join'
         and r.status in ('pending', 'revise') and r.created_at <= m.created_at
       where m.request_id = v_id and m.kind = 'join'));
  end if;

  if v_kind = 'join' then
    if not v_found or (v_event.partnerships_only and v_role <> 'admin') then raise exception 'This event is not on the calendar.'; end if;
    if v_event.partnerships_only then raise exception 'This event is set to Partnerships only.'; end if;
    if v_event.status = 'cancelled' then raise exception 'This event is cancelled.'; end if;
    if coalesce(v_event.end_date, v_event.start_date) < public.manila_today() then raise exception 'This event is over.'; end if;
    if v_event.assigned_team_id is not null then raise exception 'Another team already has this event.'; end if;
    if exists (select 1 from public.requests where event_id = v_event.event_id and team_id = v_team
               and status in ('pending', 'revise', 'approved', 'partial')) then
      raise exception 'Your team already has a request for this event.';
    end if;
    select count(*) into v_queue from public.requests
      where event_id = v_event.event_id and kind = 'join' and status in ('pending', 'revise');
    if v_queue >= 3 then raise exception 'The queue is full (3 teams).'; end if;
  else
    if (p ->> 'proposed_start')::date < public.manila_today() then raise exception 'The start date is in the past.'; end if;
  end if;

  insert into public.requests (request_id, created_at, kind, event_id, team_id, submitted_by,
    ask_attend, ask_booth, ask_speaking, ask_collaterals, ask_sponsorship, sponsorship_amount, sponsorship_note,
    join_fee, join_fee_amount, headcount, people, note,
    proposed_title, proposed_start, proposed_end, proposed_time, proposed_venue, proposed_city, proposed_region,
    proposed_organizer, proposed_url)
  -- The time is read now, after waiting for the event, so the place told to the team is the place the calendar shows (FR-25).
  values (v_id, clock_timestamp(), v_kind, case when v_kind = 'join' then v_event.event_id end, v_team, auth.uid(),
    coalesce((p ->> 'ask_attend')::boolean, false), coalesce((p ->> 'ask_booth')::boolean, false),
    coalesce((p ->> 'ask_speaking')::boolean, false), coalesce((p ->> 'ask_collaterals')::boolean, false),
    coalesce((p ->> 'ask_sponsorship')::boolean, false), coalesce((p ->> 'sponsorship_amount')::numeric, 0),
    nullif(trim(p ->> 'sponsorship_note'), ''),
    coalesce((p ->> 'join_fee')::boolean, false), public.fee_amount((p ->> 'join_fee')::boolean, p ->> 'join_fee_amount'),
    (p ->> 'headcount')::smallint, nullif(trim(p ->> 'people'), ''), nullif(trim(p ->> 'note'), ''),
    case when v_kind = 'propose' then nullif(trim(p ->> 'proposed_title'), '') end,
    case when v_kind = 'propose' then (p ->> 'proposed_start')::date end,
    case when v_kind = 'propose' then (p ->> 'proposed_end')::date end,
    case when v_kind = 'propose' then nullif(trim(p ->> 'proposed_time'), '') end,
    case when v_kind = 'propose' then nullif(trim(p ->> 'proposed_venue'), '') end,
    case when v_kind = 'propose' then nullif(trim(p ->> 'proposed_city'), '') end,
    case when v_kind = 'propose' then (p ->> 'proposed_region')::public.region end,
    case when v_kind = 'propose' then nullif(trim(p ->> 'proposed_organizer'), '') end,
    case when v_kind = 'propose' then nullif(trim(p ->> 'proposed_url'), '') end);

  return jsonb_build_object('request_id', v_id,
    'position', case when v_kind = 'join' then v_queue + 1 end);
end $$;

create or replace function public.resubmit_request(p_request_id uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_req public.requests;
begin
  perform 1 from public.events e join public.requests r on r.event_id = e.event_id where r.request_id = p_request_id for update of e;
  select * into v_req from public.requests where request_id = p_request_id for update;
  if not found or (v_req.team_id is distinct from public.my_team() and not public.is_admin()) then
    raise exception 'Request not found.';
  end if;
  if v_req.status <> 'revise' then raise exception 'Only requests sent back for changes can be resubmitted.'; end if;
  if v_req.kind = 'propose' and (p ->> 'proposed_start')::date < public.manila_today() then
    raise exception 'The start date is in the past.';
  end if;
  update public.requests set
    ask_attend = coalesce((p ->> 'ask_attend')::boolean, false), ask_booth = coalesce((p ->> 'ask_booth')::boolean, false),
    ask_speaking = coalesce((p ->> 'ask_speaking')::boolean, false), ask_collaterals = coalesce((p ->> 'ask_collaterals')::boolean, false),
    ask_sponsorship = coalesce((p ->> 'ask_sponsorship')::boolean, false),
    sponsorship_amount = coalesce((p ->> 'sponsorship_amount')::numeric, 0),
    sponsorship_note = nullif(trim(p ->> 'sponsorship_note'), ''),
    -- A page opened before this update does not send the fee: keep what is there.
    join_fee = case when p ? 'join_fee' then coalesce((p ->> 'join_fee')::boolean, false) else join_fee end,
    join_fee_amount = case when p ? 'join_fee' then public.fee_amount((p ->> 'join_fee')::boolean, p ->> 'join_fee_amount') else join_fee_amount end,
    headcount = (p ->> 'headcount')::smallint, people = nullif(trim(p ->> 'people'), ''), note = nullif(trim(p ->> 'note'), ''),
    proposed_title = case when kind = 'propose' then nullif(trim(p ->> 'proposed_title'), '') end,
    proposed_start = case when kind = 'propose' then (p ->> 'proposed_start')::date end,
    proposed_end = case when kind = 'propose' then (p ->> 'proposed_end')::date end,
    proposed_time = case when kind = 'propose' then nullif(trim(p ->> 'proposed_time'), '') end,
    proposed_venue = case when kind = 'propose' then nullif(trim(p ->> 'proposed_venue'), '') end,
    proposed_city = case when kind = 'propose' then nullif(trim(p ->> 'proposed_city'), '') end,
    proposed_region = case when kind = 'propose' then (p ->> 'proposed_region')::public.region end,
    proposed_organizer = case when kind = 'propose' then nullif(trim(p ->> 'proposed_organizer'), '') end,
    proposed_url = case when kind = 'propose' then nullif(trim(p ->> 'proposed_url'), '') end,
    status = 'pending'
  where request_id = p_request_id;
  return jsonb_build_object('request_id', p_request_id, 'status', 'pending');
end $$;

create or replace function public.decide_request(p_request_id uuid, p_action text, p_asks jsonb default null, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_req public.requests;
  v_event public.events;
  v_outcome public.decision_outcome;
  a_attend boolean; a_booth boolean; a_speak boolean; a_coll boolean; a_spons boolean; a_amount numeric;
  v_event_id uuid;
  v_fee boolean; v_fee_amount numeric;
begin
  if not public.is_admin() then raise exception 'Only admins can decide on requests.'; end if;
  -- Always lock the event before its requests, like the other actions. In the other order, an admin approving a request and
  -- an admin setting the event to Partnerships only could wait for each other, and one got a technical error (NFR-14).
  perform 1 from public.events e join public.requests r on r.event_id = e.event_id where r.request_id = p_request_id for update of e;
  select * into v_req from public.requests where request_id = p_request_id for update;
  if not found then raise exception 'Request not found.'; end if;
  if v_req.status <> 'pending' then raise exception 'This request has already been decided.'; end if;

  if p_action in ('revise', 'decline') then
    v_outcome := case p_action when 'revise' then 'revise' else 'declined' end;
    insert into public.decisions (request_id, outcome, note, decided_by, is_test)
      values (p_request_id, v_outcome, nullif(trim(p_note), ''), auth.uid(), v_req.is_test);
    update public.requests set status = v_outcome::text::public.request_status where request_id = p_request_id;
    return jsonb_build_object('request_id', p_request_id, 'status', v_outcome);
  elsif p_action <> 'approve' then
    raise exception 'Unknown decision.';
  end if;

  -- Approved asks can only be ones the team asked for, and never a higher amount.
  a_attend := v_req.ask_attend      and coalesce((p_asks ->> 'ok_attend')::boolean, false);
  a_booth  := v_req.ask_booth       and coalesce((p_asks ->> 'ok_booth')::boolean, false);
  a_speak  := v_req.ask_speaking    and coalesce((p_asks ->> 'ok_speaking')::boolean, false);
  a_coll   := v_req.ask_collaterals and coalesce((p_asks ->> 'ok_collaterals')::boolean, false);
  a_spons  := v_req.ask_sponsorship and coalesce((p_asks ->> 'ok_sponsorship')::boolean, false);
  a_amount := case when a_spons then coalesce((p_asks ->> 'ok_sponsorship_amount')::numeric, v_req.sponsorship_amount) else 0 end;
  if not (a_attend or a_booth or a_speak or a_coll or a_spons) then
    raise exception 'Tick at least one item to approve, or choose Decline.';
  end if;
  if a_spons and (a_amount <= 0 or a_amount > v_req.sponsorship_amount) then
    raise exception 'The approved amount must be more than 0 and no more than the amount asked for.';
  end if;
  v_outcome := case when (v_req.ask_attend and not a_attend) or (v_req.ask_booth and not a_booth)
                      or (v_req.ask_speaking and not a_speak) or (v_req.ask_collaterals and not a_coll)
                      or (v_req.ask_sponsorship and not a_spons) or (a_spons and a_amount < v_req.sponsorship_amount)
                    then 'partial' else 'approved' end;

  -- The fee to join is not an ask: the admin can add, remove or correct it, and that is not an approval with changes (FR-32).
  v_fee := coalesce((p_asks ->> 'ok_join_fee')::boolean, v_req.join_fee);
  v_fee_amount := case when p_asks ? 'ok_join_fee' then public.fee_amount(v_fee, p_asks ->> 'ok_join_fee_amount') else v_req.join_fee_amount end;
  if (v_fee, v_fee_amount) is distinct from (v_req.join_fee, v_req.join_fee_amount) then
    update public.requests set join_fee = v_fee, join_fee_amount = v_fee_amount where request_id = p_request_id;
  end if;

  if v_req.kind = 'join' then
    select * into v_event from public.events where event_id = v_req.event_id for update;
    if v_event.partnerships_only then raise exception 'This event is set to Partnerships only. Open it to teams first.'; end if;
    if v_event.status = 'cancelled' then raise exception 'This event is cancelled.'; end if;
    if v_event.assigned_team_id is not null then raise exception 'Another team already has this event. Drop them first.'; end if;
    update public.events set assigned_team_id = v_req.team_id, assigned_request_id = v_req.request_id, assigned_at = now()
      where event_id = v_event.event_id;
    v_event_id := v_event.event_id;
  else
    -- An approved proposal becomes an event assigned to the proposing team (FR-33).
    insert into public.events (title, start_date, end_date, time_text, venue, city, region, event_type, organizer, url,
                               origin, proposed_by_team_id, assigned_team_id, assigned_request_id, assigned_at, is_test, created_by)
    values (v_req.proposed_title, v_req.proposed_start, v_req.proposed_end, v_req.proposed_time, v_req.proposed_venue,
            v_req.proposed_city, v_req.proposed_region, 'Proposed by team', v_req.proposed_organizer, v_req.proposed_url,
            'proposal', v_req.team_id, v_req.team_id, v_req.request_id, now(), v_req.is_test, auth.uid())
    returning event_id into v_event_id;
    update public.requests set event_id = v_event_id where request_id = p_request_id;
  end if;

  insert into public.decisions (request_id, outcome, ok_attend, ok_booth, ok_speaking, ok_collaterals, ok_sponsorship,
                                ok_sponsorship_amount, ok_join_fee, note, decided_by, is_test)
    values (p_request_id, v_outcome, a_attend, a_booth, a_speak, a_coll, a_spons,
            case when a_spons then a_amount end, v_fee, nullif(trim(p_note), ''), auth.uid(), v_req.is_test);
  update public.requests set status = v_outcome::text::public.request_status where request_id = p_request_id;
  return jsonb_build_object('request_id', p_request_id, 'status', v_outcome, 'event_id', v_event_id);
end $$;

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
  v_fee     boolean;
  v_fee_amount numeric;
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

  -- The fee to join (FR-75): from the form, or as the team's own request has it.
  v_fee := coalesce((p ->> 'join_fee')::boolean, v_own.join_fee, false);
  v_fee_amount := case when p ? 'join_fee' then public.fee_amount(v_fee, p ->> 'join_fee_amount') else v_own.join_fee_amount end;

  if v_own_id is null then
    -- No request from the team: save one that is approved from the start.
    if not (a_attend or a_booth or a_speak or a_coll or a_spons) then a_attend := true; end if;
    if a_spons and (a_amount <= 0 or nullif(trim(p ->> 'sponsorship_note'), '') is null) then
      raise exception 'Add the sponsorship amount and details.';
    end if;
    if not a_spons then a_amount := 0; end if;
    insert into public.requests (request_id, created_at, kind, event_id, team_id, submitted_by, status, is_direct,
      ask_attend, ask_booth, ask_speaking, ask_collaterals, ask_sponsorship, sponsorship_amount, sponsorship_note, join_fee, join_fee_amount, headcount, people)
    values (v_id, clock_timestamp(), 'join', v_event.event_id, v_team, auth.uid(), 'approved', true,
      a_attend, a_booth, a_speak, a_coll, a_spons, a_amount, case when a_spons then trim(p ->> 'sponsorship_note') end, v_fee, v_fee_amount,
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
    update public.requests set status = v_outcome::text::public.request_status, join_fee = v_fee, join_fee_amount = v_fee_amount where request_id = v_id;
  end if;

  update public.events set assigned_team_id = v_team, assigned_request_id = v_id, assigned_at = now() where event_id = v_event.event_id;
  insert into public.decisions (request_id, outcome, ok_attend, ok_booth, ok_speaking, ok_collaterals, ok_sponsorship,
                                ok_sponsorship_amount, ok_join_fee, note, decided_by, is_test)
    values (v_id, v_outcome, a_attend, a_booth, a_speak, a_coll, a_spons, case when a_spons then a_amount end, v_fee, v_note, auth.uid(),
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

-- =============================================================== 4. the emails (FR-65 to FR-67)
create or replace function public.queue_emails(p_kind public.notification_kind, p_req public.requests, p_decision public.decisions default null)
returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_event public.events;
  v_actor public.profiles;
  v_to    uuid[];
  v_join  boolean;
begin
  select * into v_event from public.events where event_id = p_req.event_id;
  v_join := found;
  if p_req.is_test or coalesce(v_event.is_test, false) then return; end if;   -- test entries never send emails (FR-68)

  if p_kind in ('new_request', 'new_proposal', 'resubmitted', 'drop_asked', 'withdrawn') then
    select array_agg(user_id) into v_to from public.profiles where role = 'admin';   -- the real role, also during a preview
  else
    -- The team lead who submitted it, or the team's current team leads if that person is not one of them.
    select array_agg(user_id) into v_to from public.profiles
     where user_id = p_req.submitted_by and role = 'team_lead' and team_id = p_req.team_id;
    if v_to is null then
      select array_agg(user_id) into v_to from public.profiles where role = 'team_lead' and team_id = p_req.team_id;
    end if;
  end if;
  if v_to is null then return; end if;

  select * into v_actor from public.profiles where user_id = auth.uid();
  insert into public.email_notifications (kind, request_id, recipient_id, actor_id, details)
  select p_kind, p_req.request_id, u, v_actor.user_id, jsonb_strip_nulls(jsonb_build_object(
      'proposal', p_req.kind = 'propose',
      'event_id', p_req.event_id,
      'title',    case when v_join then v_event.title      else p_req.proposed_title end,
      'start',    case when v_join then v_event.start_date else p_req.proposed_start end,
      'end',      case when v_join then v_event.end_date   else p_req.proposed_end   end,
      'time',     case when v_join then v_event.time_text  else p_req.proposed_time  end,
      'venue',    case when v_join then v_event.venue      else p_req.proposed_venue end,
      'city',     case when v_join then v_event.city       else p_req.proposed_city  end,
      'region',   case when v_join then v_event.region     else p_req.proposed_region end,
      'team',     (select name from public.teams where team_id = p_req.team_id),
      'by',       coalesce(v_actor.full_name, v_actor.email),
      'asks',     jsonb_build_object('attend', p_req.ask_attend, 'booth', p_req.ask_booth, 'speaking', p_req.ask_speaking,
                    'collaterals', p_req.ask_collaterals, 'sponsorship', p_req.ask_sponsorship, 'amount', p_req.sponsorship_amount,
                    'join_fee', p_req.join_fee, 'join_fee_amount', p_req.join_fee_amount),
      'sponsorship_note', p_req.sponsorship_note, 'headcount', p_req.headcount, 'people', p_req.people, 'team_note', p_req.note,
      'approved', case when p_decision.outcome in ('approved', 'partial') then jsonb_build_object('attend', p_decision.ok_attend,
                    'booth', p_decision.ok_booth, 'speaking', p_decision.ok_speaking, 'collaterals', p_decision.ok_collaterals,
                    'sponsorship', p_decision.ok_sponsorship, 'amount', p_decision.ok_sponsorship_amount,
                    'join_fee', p_decision.ok_join_fee, 'join_fee_amount', case when p_decision.ok_join_fee then p_req.join_fee_amount end) end,
      'admin_note', p_decision.note))
    from unnest(v_to) u;
end $$;
revoke all on function public.queue_emails(public.notification_kind, public.requests, public.decisions) from public, anon, authenticated;

commit;

-- Check: expect three rows that all say true.
select 'requests keep the fee to join' as fix, (select count(*) from information_schema.columns where table_schema = 'public'
  and table_name = 'requests' and column_name in ('join_fee', 'join_fee_amount')) = 2 as installed
union all select 'speaking slots and fees need spend approval', exists (select 1 from information_schema.columns where table_schema = 'public'
  and table_name = 'decisions' and column_name = 'needs_spend_approval' and generation_expression like '%ok_speaking%' and generation_expression like '%ok_join_fee%')
  and not exists (select 1 from public.decisions where ok_speaking and not needs_spend_approval)
union all select 'only signed-in people can use the forms', has_function_privilege('authenticated', 'public.decide_request(uuid, text, jsonb, text)', 'execute')
  and not has_function_privilege('anon', 'public.decide_request(uuid, text, jsonb, text)', 'execute')
  and not has_function_privilege('anon', 'public.assign_team(jsonb)', 'execute')
  and not has_function_privilege('authenticated', 'public.fee_amount(boolean, text)', 'execute')
  and not has_function_privilege('authenticated', 'public.queue_emails(public.notification_kind, public.requests, public.decisions)', 'execute');
