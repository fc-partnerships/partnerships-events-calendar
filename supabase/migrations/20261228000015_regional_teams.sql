-- Partnerships Events Calendar: two more acquisition teams, Regional 1 and Regional 2 (FR-05, FR-06; Test Build Version 1.13.3).
-- Run after 20261228000014_real_sign_ins.sql. Safe to run again: a team that is already there is left as it is.

begin;

insert into public.teams (name, sort_order)
select n.name, (select coalesce(max(sort_order), 0) from public.teams) + n.place
  from (values ('Regional 1', 1), ('Regional 2', 2)) as n (name, place)
 where not exists (select 1 from public.teams t where lower(t.name) = lower(n.name))
 order by n.place;

commit;

-- Check: expect one row that says 2.
select count(*) as regional_teams from public.teams where name in ('Regional 1', 'Regional 2');
