-- Partnerships Events Calendar: a Monday email to admins about events with no team (change request CR-10; Test Build Version 1.15.0).
-- Run after 20261228000016_direct_assignment.sql. Safe to run again.
--
-- Before running this file, paste the new apps-script-email/Code.gs into the email script. It knows the new kind of email
-- (monday_list). The old script would report that email as failed until it is replaced.
--
-- Every Monday at 8 AM Philippine time, a scheduled job queues one email for each admin with the events that still need a
-- team (FR-79). The email script sends it like every other email. When no event needs a team, nothing is queued.

alter type public.notification_kind add value if not exists 'monday_list';

begin;

-- =============================================================== 1. an email that is not about one request
-- details holds the Monday it is for, and the two lists of events.
alter table public.email_notifications alter column request_id drop not null;
alter table public.email_notifications drop constraint if exists email_notifications_request_or_monday;
alter table public.email_notifications add constraint email_notifications_request_or_monday
  check ((request_id is null) = (kind::text = 'monday_list') and (request_id is not null or details ->> 'monday' is not null));

-- At most one per admin for each Monday, also when the job runs twice (NFR-42).
create unique index if not exists email_notifications_monday_idx
  on public.email_notifications (recipient_id, (details ->> 'monday')) where request_id is null;

-- =============================================================== 2. queue the Monday email (FR-79)
-- Returns how many emails it queued. p_today is only for tests; without it, today in Manila is used.
create or replace function public.queue_monday_email(p_today date default null) returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_today date := coalesce(p_today, (now() at time zone 'Asia/Manila')::date);
  v_due   jsonb;
  v_next  jsonb;
  v_n     integer;
begin
  if extract(isodow from v_today) <> 1 then return 0; end if;   -- Mondays only: every assign-by date is a Monday (FR-17)

  -- The same events as the late list on the Approvals page, plus those due next Monday. Test entries never send emails (FR-68).
  with e as (
    select ev.assign_by, ev.start_date, ev.title, jsonb_strip_nulls(jsonb_build_object(
             'id', ev.event_id, 'title', ev.title, 'start', ev.start_date, 'end', ev.end_date, 'time', ev.time_text,
             'venue', ev.venue, 'city', ev.city, 'region', ev.region, 'by', ev.assign_by,
             'waiting', (select jsonb_agg(t.name order by r.created_at, r.request_id)
                           from public.requests r join public.teams t on t.team_id = r.team_id
                          where r.event_id = ev.event_id and r.kind = 'join' and r.status in ('pending', 'revise')))) as item
      from public.events ev
     where ev.status <> 'cancelled' and ev.assigned_team_id is null and not ev.partnerships_only and not ev.is_test
       and ev.start_date >= v_today and ev.assign_by <= v_today + 7)
  select coalesce(jsonb_agg(item order by assign_by, start_date, title) filter (where assign_by <= v_today), '[]'),
         coalesce(jsonb_agg(item order by assign_by, start_date, title) filter (where assign_by > v_today), '[]')
    into v_due, v_next from e;
  if v_due = '[]' and v_next = '[]' then return 0; end if;

  insert into public.email_notifications (kind, request_id, recipient_id, details)
  select 'monday_list', null, p.user_id, jsonb_build_object('monday', v_today, 'next_monday', v_today + 7, 'due', v_due, 'next', v_next)
    from public.profiles p where p.role = 'admin'   -- the real role, also during a preview
  on conflict do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $$;
revoke all on function public.queue_monday_email(date) from public, anon, authenticated;

-- =============================================================== 3. a failed email without a request (FR-69)
-- As in 20261223000012, but an email that has no request is logged too.
create or replace function public.fail_emails(p_ids uuid[], p_error text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  with f as (
    update public.email_notifications set status = 'failed', error = left(p_error, 300)
     where notification_id = any (p_ids) returning *)
  insert into public.audit_log (actor_id, action, entity_type, entity_id, event_id, outcome, details)
  select null, 'email_notification.fail', 'email_notification', f.notification_id::text, r.event_id, 'failed',
         jsonb_build_object('kind', f.kind, 'email', p.email, 'title', f.details ->> 'title', 'error', left(p_error, 300))
    from f left join public.requests r using (request_id) join public.profiles p on p.user_id = f.recipient_id;
end $$;
revoke all on function public.fail_emails(uuid[], text) from public, anon, authenticated;

-- =============================================================== 4. every Monday at 8 AM in Manila (midnight UTC)
select cron.schedule('monday-email', '0 0 * * 1', 'select public.queue_monday_email()');

commit;

-- Check: expect three rows that all say true.
select 'the Monday email is scheduled' as fix, exists (select 1 from cron.job where jobname = 'monday-email' and schedule = '0 0 * * 1' and active) as installed
union all select 'one Monday email for each admin', to_regclass('public.email_notifications_monday_idx') is not null
  and not has_function_privilege('authenticated', 'public.queue_monday_email(date)', 'execute')
  and not has_function_privilege('anon', 'public.queue_monday_email(date)', 'execute')
union all select 'the new email is known', exists (select 1 from pg_enum e join pg_type t on t.oid = e.enumtypid
  where t.typname = 'notification_kind' and e.enumlabel = 'monday_list');
