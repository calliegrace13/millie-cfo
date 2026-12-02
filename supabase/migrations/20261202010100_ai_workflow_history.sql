begin;

alter table finance_calendar_connections add column history_all boolean not null default false;

create or replace function finance_calendar_reset_account() returns trigger
language plpgsql set search_path=public,pg_temp as $$
begin
  if old.mailbox is distinct from new.mailbox then
    new.completed_through:=null;
    new.coverage_start:=null;
    new.coverage_end:=null;
    new.history_all:=false;
  end if;
  return new;
end;
$$;

create or replace function finance_email_begin_sync(_owner uuid,_query text,_window int,_fresh boolean) returns jsonb language plpgsql security definer set search_path=public as $$
declare c finance_email_connections; q text;
begin
 select * into c from finance_email_connections where owner_id=_owner for update;
 if not found then raise exception 'Connect Gmail before syncing';end if;
 if c.lease_until>now() then raise exception 'A receipt sync is already running';end if;
 if _window is null or _window not in (0,30,90,365,1095) or length(_query)>500 then raise exception 'Invalid sync window';end if;
 -- Resume a saved page before starting a new search. Incremental refreshes
 -- overlap by one second and only start after a complete backfill in this window.
 q:=_query;
 if c.sync_cursor is null and c.completed_through is not null and c.completed_window_days=_window then
  q:='after:'||floor(extract(epoch from c.completed_through-interval '1 second'))::bigint::text
    ||' '||regexp_replace(_query,'^after:[0-9]+ +','');
 end if;
 update finance_email_connections set sync_started_at=case when sync_cursor is null or (_fresh and window_days<>_window) then now() else coalesce(sync_started_at,created_at) end,lease=gen_random_uuid(),lease_until=now()+interval '2 minutes',
 sync_query=case when sync_cursor is null or (_fresh and window_days<>_window) then q else sync_query end,
 sync_cursor=case when _fresh and window_days<>_window then null else sync_cursor end,
 window_days=case when _fresh or sync_cursor is null then _window else window_days end
 where owner_id=_owner returning * into c;
 return to_jsonb(c);
end;$$;

commit;
