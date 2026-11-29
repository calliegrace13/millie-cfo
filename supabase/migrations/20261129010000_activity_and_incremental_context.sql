begin;
create table finance_activity_events (
 id uuid primary key default gen_random_uuid(),
 owner_id uuid not null references auth.users(id) on delete cascade,
 work_id uuid not null,
 occurred_at timestamptz not null default clock_timestamp(),
 action text not null,
 status text not null,
 module text,
 task text,
 summary text not null
);
create index finance_activity_recent on finance_activity_events(owner_id,occurred_at desc,id);
alter table finance_activity_events enable row level security;
revoke all on finance_activity_events from public,anon,authenticated;
grant select on finance_activity_events to authenticated;
grant all on finance_activity_events to service_role;
create policy activity_own on finance_activity_events for select to authenticated using(owner_id=auth.uid());
create function finance_record_activity() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if TG_OP='UPDATE' then
  if (old.status,old.summary,old.request_id,old.attempts) is not distinct from (new.status,new.summary,new.request_id,new.attempts) then return new;end if;
 end if;
 insert into finance_activity_events(owner_id,work_id,action,status,module,task,summary)
 values(new.owner_id,new.id,case when TG_OP='INSERT' then 'created' else 'checkpoint' end,new.status,new.payload->>'module',new.payload->>'task',left(coalesce(new.summary,''),1800));
 return new;
end;$$;
revoke all on function finance_record_activity() from public,anon,authenticated;
create trigger finance_activity_checkpoint after insert or update on finance_autopilot_work for each row execute function finance_record_activity();
alter table finance_calendar_connections add column coverage_start timestamptz;
alter table finance_calendar_connections add column coverage_end timestamptz;
alter table finance_calendar_connections add column completed_through timestamptz;
create function finance_calendar_reset_account() returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
 if old.mailbox is distinct from new.mailbox then new.completed_through:=null;new.coverage_start:=null;new.coverage_end:=null;end if;
 return new;
end;$$;
revoke all on function finance_calendar_reset_account() from public,anon,authenticated;
create trigger finance_calendar_reset_account before update on finance_calendar_connections for each row execute function finance_calendar_reset_account();
alter table finance_email_connections alter column window_days set default 1095;
alter table finance_email_connections add column sync_started_at timestamptz;
alter table finance_email_connections add column completed_through timestamptz;
alter table finance_email_connections add column completed_window_days integer;
-- A page completion is not a completed search. Advance only with the final page.
create function finance_email_completed_search() returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
 if old.mailbox is distinct from new.mailbox then
  new.completed_through:=null;new.completed_window_days:=null;new.sync_started_at:=null;return new;
 end if;
 if old.lease is not null and new.lease is null and new.last_synced_at is distinct from old.last_synced_at and new.sync_cursor is null then
  new.completed_through:=coalesce(old.sync_started_at,old.created_at);
  new.completed_window_days:=new.window_days;
  new.sync_started_at:=null;
 end if;
 return new;
end;$$;
revoke all on function finance_email_completed_search() from public,anon,authenticated;
create trigger finance_email_completed_search before update on finance_email_connections for each row execute function finance_email_completed_search();
create or replace function finance_email_begin_sync(_owner uuid,_query text,_window int,_fresh boolean) returns jsonb language plpgsql security definer set search_path=public as $$
declare c finance_email_connections; q text;
begin
 select * into c from finance_email_connections where owner_id=_owner for update;
 if not found then raise exception 'Connect Gmail before syncing';end if;
 if c.lease_until>now() then raise exception 'A receipt sync is already running';end if;
 if _window not in (30,90,365,1095) or length(_query)>500 then raise exception 'Invalid sync window';end if;
 -- Resume a saved page before starting a new search. Incremental refreshes
 -- overlap by one second and only start after a complete backfill in this window.
 q:=_query;
 if c.sync_cursor is null and c.completed_through is not null and c.completed_window_days=_window then
  q:=regexp_replace(_query,'after:[0-9]+','after:'||floor(extract(epoch from c.completed_through-interval '1 second'))::bigint::text);
 end if;
 update finance_email_connections set sync_started_at=case when sync_cursor is null or (_fresh and window_days<>_window) then now() else coalesce(sync_started_at,created_at) end,lease=gen_random_uuid(),lease_until=now()+interval '2 minutes',
 sync_query=case when sync_cursor is null or (_fresh and window_days<>_window) then q else sync_query end,
 sync_cursor=case when _fresh and window_days<>_window then null else sync_cursor end,
 window_days=case when _fresh or sync_cursor is null then _window else window_days end
 where owner_id=_owner returning * into c;
 return to_jsonb(c);
end;$$;

commit;
