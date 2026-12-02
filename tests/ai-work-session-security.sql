-- Run on a migrated test database as an administrator, with no provider calls.
begin;
do $$
declare u uuid;other uuid;sid uuid;v jsonb;blocked boolean;begin
 select owner_id into u from finance_ai_settings where active_provider='openai' limit 1;
 if u is null then raise exception 'Seed an OpenAI connection fixture first';end if;
 select id into other from auth.users where id<>u limit 1;
 if other is null then raise exception 'Seed a second owner fixture';end if;
 -- Isolate the synthetic session from actual work; all changes roll back.
 update finance_ai_work_sessions set status='paused',finished_at=clock_timestamp() where owner_id=u and status='active';
 insert into finance_ai_work_sessions(owner_id,budget_micros,kind,resume_background,deadline,credit_expiry)
 values(u,5000000,'manual',false,now()+interval '1 hour',(now() at time zone 'UTC')::date+1) returning id into sid;
 if finance_ai_session_used(sid)<>0 then raise exception 'New session is not empty';end if;
 blocked:=false;begin
 insert into finance_ai_work_sessions(owner_id,budget_micros,kind,resume_background,deadline,credit_expiry)
 values(u,5000000,'manual',false,now()+interval '1 hour',(now() at time zone 'UTC')::date+1);
 exception when unique_violation then blocked:=true;end;
 if not blocked then raise exception 'Concurrent active session accepted';end if;
 perform set_config('request.jwt.claim.sub',other::text,true);
 v:=finance_ai_work_session_status();
 if v->'session'->>'id'=sid::text then raise exception 'Cross-owner session visible';end if;
 perform set_config('request.jwt.claim.sub',u::text,true);
 v:=finance_ai_work_session_status();
 if v->'session'->>'id' is distinct from sid::text then raise exception 'Own session missing';end if;
 if has_function_privilege('authenticated','finance_open_ai_session(uuid,bigint,text,boolean)','EXECUTE') then raise exception 'Internal session command exposed';end if;
 if has_table_privilege('authenticated','finance_ai_work_sessions','INSERT') then raise exception 'Direct session writes exposed';end if;
end;$$;
rollback;
