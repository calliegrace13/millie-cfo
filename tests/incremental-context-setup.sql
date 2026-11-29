\set ON_ERROR_STOP on
create schema auth;
do $$begin if not exists(select 1 from pg_roles where rolname='anon') then create role anon;end if;if not exists(select 1 from pg_roles where rolname='authenticated') then create role authenticated;end if;if not exists(select 1 from pg_roles where rolname='service_role') then create role service_role;end if;end;$$;
create function auth.uid() returns uuid language sql stable as $$select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid$$;
create table auth.users(id uuid primary key);
create table finance_autopilot_work(id uuid primary key default gen_random_uuid(),owner_id uuid,status text,summary text default '',request_id uuid default gen_random_uuid(),attempts int default 0,payload jsonb default '{}');
create table finance_calendar_connections(owner_id uuid,mailbox text);

grant usage on schema auth to authenticated;grant execute on function auth.uid() to authenticated;
