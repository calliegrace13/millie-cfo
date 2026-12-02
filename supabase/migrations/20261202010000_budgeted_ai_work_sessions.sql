begin;
-- One session wraps the EXISTING unified workflow, never a second task queue.
-- The owner-wide reservation lock serializes sessions and all paid calls.
create table finance_ai_work_sessions (
 id uuid primary key default gen_random_uuid(), owner_id uuid not null references auth.users(id) on delete cascade,
 budget_micros bigint not null check(budget_micros between 1 and 95000000),
 kind text not null check(kind in ('manual','expiry')),
 status text not null default 'active' check(status in ('active','completed','limit','paused','expired','error')),
 resume_background boolean not null, started_at timestamptz not null default clock_timestamp(),
 deadline timestamptz not null, finished_at timestamptz, summary text not null default '',
 credit_expiry date not null, check(deadline>started_at)
);
create unique index finance_one_active_ai_session on finance_ai_work_sessions(owner_id) where status='active';
create unique index finance_one_expiry_session on finance_ai_work_sessions(owner_id,credit_expiry) where kind='expiry';
alter table finance_ai_charges add column session_id uuid references finance_ai_work_sessions(id);
create index finance_ai_session_charges on finance_ai_charges(session_id);
create table finance_openai_credit_plan(owner_id uuid primary key references auth.users(id) on delete cascade,enabled boolean not null default false,updated_at timestamptz not null default clock_timestamp());
alter table finance_ai_work_sessions enable row level security;
alter table finance_openai_credit_plan enable row level security;
revoke all on finance_ai_work_sessions,finance_openai_credit_plan from public,anon,authenticated;
grant all on finance_ai_work_sessions,finance_openai_credit_plan to service_role;

create function finance_ai_session_used(_id uuid) returns bigint language sql stable security definer set search_path=public,pg_temp as $$
 select coalesce(sum(case when state='settled' then cost_micros when state in ('reserved','sent','uncertain') then reserved_micros else 0 end),0)::bigint from finance_ai_charges where session_id=_id;
$$;
revoke all on function finance_ai_session_used(uuid) from public,anon,authenticated;

create function finance_ai_work_session_status() returns jsonb language sql stable security definer set search_path=public,pg_temp as $$
 select jsonb_build_object('creditPlan',coalesce((select enabled from finance_openai_credit_plan where owner_id=auth.uid()),false),
 'session',(select (to_jsonb(s)-'owner_id')||jsonb_build_object('used_micros',finance_ai_session_used(s.id)) from finance_ai_work_sessions s where s.owner_id=auth.uid() order by s.started_at desc limit 1),
 'history',coalesce((select jsonb_agg(x) from (select s.id,s.kind,s.status,s.budget_micros,s.started_at,s.finished_at,s.summary,finance_ai_session_used(s.id) used_micros from finance_ai_work_sessions s where s.owner_id=auth.uid() order by s.started_at desc limit 10)x),'[]'::jsonb));
$$;

-- Opt in explicitly; do not change other owners' existing limits or provider settings.
create function finance_set_openai_credit_plan(_enabled boolean,_budget_revision integer) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare u uuid:=auth.uid();c jsonb;begin
 if u is null or _enabled is null then raise exception 'Sign in and choose credit utilization';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
 if exists(select 1 from finance_ai_work_sessions where owner_id=u and status='active') then raise exception 'Stop the active work session before changing credit utilization';end if;
 if _enabled then
  c:=finance_ai_credit_status(u,'openai');
  if c is null or (c->>'expired')::boolean then raise exception 'Record your current OpenAI credit and expiry under Models & credits first';end if;
  perform finance_set_ai_budget(1000000,95000000,_budget_revision);
 end if;
 insert into finance_openai_credit_plan(owner_id,enabled) values(u,_enabled) on conflict(owner_id) do update set enabled=excluded.enabled,updated_at=clock_timestamp();
end;$$;

create function finance_open_ai_session(_owner uuid,_amount bigint,_kind text,_resume boolean) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare c jsonb;b finance_ai_budgets;spent jsonb;s finance_autopilot_settings;session_id uuid;expiry date;begin
 if _owner is null or _amount is null or _amount<1 or _kind not in ('manual','expiry') or _amount>(case when _kind='manual' then 25000000 else 95000000 end) then raise exception 'Choose a valid session budget';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
 if exists(select 1 from finance_ai_work_sessions where owner_id=_owner and status='active') then raise exception 'A dollar-budget session is already active';end if;
 select * into s from finance_autopilot_settings where owner_id=_owner for update;
 if not found or not s.enabled or not s.background_enabled or s.workflow_scope<>'all_enabled' or s.lease_until>clock_timestamp() then raise exception 'Start the unified AI workflow at a saved checkpoint first';end if;
 if exists(select 1 from finance_ai_receipt_runs where owner_id=_owner and status='running') then raise exception 'An earlier analysis is still running; finish its checkpoint first';end if;
 if (select active_provider from finance_ai_settings where owner_id=_owner) is distinct from 'openai' or
 (exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first) and finance_ai_credit_pick(_owner) is distinct from 'openai') then raise exception 'Select OpenAI as the next provider in Models & credits';end if;
 if not exists(select 1 from finance_ai_connections c join finance_ai_prices p using(provider,model) where c.owner_id=_owner and c.provider='openai' and p.valid_until>clock_timestamp()) then raise exception 'Your OpenAI model needs current verified pricing';end if;
 c:=finance_ai_credit_status(_owner,'openai');select * into b from finance_ai_budgets where owner_id=_owner;spent:=finance_ai_spending(_owner);
 if c is null or (c->>'expired')::boolean or (c->>'remainingMicros')::bigint<_amount+5000000 then raise exception 'Your recorded OpenAI credit cannot cover this session and the $5 reserve';end if;
 if b.owner_id is null or b.daily_micros=0 or (spent->>'month')::bigint+_amount>b.monthly_micros then raise exception 'Your saved monthly dollar limit cannot cover this session';end if;
 expiry:=(c->>'expiresOn')::date;
 insert into finance_ai_work_sessions(owner_id,budget_micros,kind,resume_background,deadline,credit_expiry)
 values(_owner,_amount,_kind,_resume,least(clock_timestamp()+interval '24 hours',(expiry+1)::timestamp at time zone 'UTC'),expiry) returning id into session_id;
 update finance_autopilot_settings set next_run_at=now(),status='ready',summary='Dollar-budget work session queued. The existing unified workflow will continue within its session, monthly and credit limits.',failure_count=0,updated_at=clock_timestamp() where owner_id=_owner;
 return session_id;
end;$$;
revoke all on function finance_open_ai_session(uuid,bigint,text,boolean) from public,anon,authenticated;

create function finance_start_ai_work_session(_amount bigint,_expected integer) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare u uuid:=auth.uid();prior finance_autopilot_settings;begin
 if u is null or _expected is null or _amount is null or _amount not between 1000000 and 25000000 then raise exception 'Choose a session budget from $1 to $25';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
 select * into prior from finance_autopilot_settings where owner_id=u;
 -- This is the very same opt-in as Run Millie across my enabled tools.
 perform finance_start_ai_workflow(_expected);
 return finance_open_ai_session(u,_amount,'manual',coalesce(prior.enabled and prior.background_enabled,false));
end;$$;

-- Checkpoint status closes the session; an already-enabled ordinary workflow
-- returns to its normal allowance. A session-only workflow stops instead.
create function finance_finish_ai_session_checkpoint() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare s finance_ai_work_sessions;why text;begin
 if new.lease is not null and new.enabled and new.background_enabled then return new;end if;
 select * into s from finance_ai_work_sessions where owner_id=new.owner_id and status='active' for update;
 if not found then return new;end if;
 why:=case when not new.enabled or not new.background_enabled or new.status='paused' then 'paused'
  when s.deadline<=clock_timestamp() then 'expired'
  when new.status='limit' then 'limit' when new.status in ('idle','needs_input') then 'completed'
  when new.status='error' and new.failure_count>=3 then 'error' else null end;
 if why is null then return new;end if;
 update finance_ai_work_sessions set status=why,finished_at=clock_timestamp(),summary=case when why='completed' then 'No more independent work is ready; saved questions and proposals remain.' when why='limit' then 'The next task cannot fit within the remaining allowance, credit or request limit.' when why='expired' then 'The session time or credit window ended.' else left(new.summary,1800) end where id=s.id;
 if not s.resume_background and why<>'paused' then
  new.enabled:=false;new.background_enabled:=false;new.status:='paused';new.next_run_at:='infinity';new.lease:=null;new.lease_until:=null;
 end if;
 return new;
end;$$;
create trigger finance_ai_session_checkpoint before update on finance_autopilot_settings for each row execute function finance_finish_ai_session_checkpoint();
revoke all on function finance_finish_ai_session_checkpoint() from public,anon,authenticated;

create function finance_stop_ai_work_session(_id uuid,_expected integer) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare u uuid:=auth.uid();begin
 if u is null or _id is null or _expected is null then raise exception 'Refresh your active session';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
 if not exists(select 1 from finance_ai_work_sessions where owner_id=u and id=_id and status='active') then raise exception 'Your work session has already changed';end if;
 perform finance_background_autopilot(false,_expected);
 -- A sent call may settle later against the same session. Never release its hold.
 update finance_ai_work_sessions set status='paused',finished_at=clock_timestamp(),summary='Stopped by you; previously sent calls may still settle.' where owner_id=u and id=_id and status='active';
end;$$;
revoke all on function finance_ai_work_session_status(),finance_start_ai_work_session(bigint,integer),finance_stop_ai_work_session(uuid,integer),finance_set_openai_credit_plan(boolean,integer) from public,anon,authenticated;
grant execute on function finance_ai_work_session_status(),finance_start_ai_work_session(bigint,integer),finance_stop_ai_work_session(uuid,integer),finance_set_openai_credit_plan(boolean,integer) to authenticated;

create or replace function finance_ai_reserve(_owner uuid,_request uuid,_hash text,_cache text,_bytes integer,_output integer,_research boolean,_provider text,_model text) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare prior finance_ai_receipt_runs;c finance_ai_connections;p finance_ai_prices;b finance_ai_budgets;spent jsonb;reserve bigint;run uuid;tokens bigint;credit jsonb;long_priced boolean;rates jsonb;session finance_ai_work_sessions;session_used bigint;protect_credit boolean;begin
 if _owner is null or _request is null or _hash is null or _cache is null or _hash!~'^[a-f0-9]{64}$' or _cache!~'^[a-f0-9]{64}$' or _bytes is null or _bytes not between 1 and 180000 or _output is null or _output not between 1 and 6000 or _research is null then raise exception 'Invalid cost reservation';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
 select * into prior from finance_ai_receipt_runs where owner_id=_owner and request_id=_request;
 if found then
  if prior.input_hash<>_hash then raise exception 'Request ID already used';end if;
  return jsonb_build_object('id',prior.id,'status',prior.status,'result',prior.result);
 end if;
 select fc.* into c from finance_ai_connections fc join finance_ai_settings s on s.owner_id=fc.owner_id and s.active_provider=fc.provider where fc.owner_id=_owner;
 if not found then raise exception 'Connect and select an AI provider in Customize Millie';end if;
 if c.provider is distinct from _provider or c.model is distinct from _model then raise exception 'Your provider changed. No data was sent';end if;
 select * into prior from finance_ai_receipt_runs where owner_id=_owner and provider=c.provider and model=c.model and (cache_hash=_cache or input_hash=_hash) and status='succeeded' and started_at>now()-interval '30 days' order by started_at desc limit 1;
 if found then return jsonb_build_object('id',prior.id,'status',prior.status,'result',prior.result);end if;
 select * into p from finance_ai_prices where provider=c.provider and model=c.model and valid_until>clock_timestamp();
 if not found then raise exception 'Your model needs verified pricing before another paid call. Choose a priced model or ask the website owner to refresh its rates';end if;
 insert into finance_ai_budgets(owner_id) values(_owner) on conflict do nothing;select * into b from finance_ai_budgets where owner_id=_owner;
 -- UTF-8 bytes plus 4096 framing/schema tokens conservatively bound ordinary text.
 -- Search is opaque: reserve THREE full context passes, not a guessed short result.
 tokens:=case when _research then p.context_tokens::bigint*3 else _bytes+4096 end;
 long_priced:=p.provider='openai' and p.model='gpt-6.1-sol';
 rates:=to_jsonb(p)||case when long_priced then jsonb_build_object('long_context_threshold',272000,'long_input_multiplier',2,'long_output_multiplier',1.5) else '{}'::jsonb end;
 reserve:=ceil(tokens*p.input_rate*case when _research and long_priced then 2 else 1 end+_output*p.output_rate*case when _research then 3 else 1 end*case when _research and long_priced then 1.5 else 1 end+case when _research then 2*p.search_rate else 0 end);
 select * into session from finance_ai_work_sessions where owner_id=_owner and status='active' for update;
 protect_credit:=session.id is not null or (c.provider='openai' and exists(select 1 from finance_openai_credit_plan where owner_id=_owner and enabled));
 credit:=finance_ai_credit_status(_owner,c.provider);
 if session.id is not null and (c.provider<>'openai' or session.deadline<=clock_timestamp()) then raise exception 'Your AI dollar budget cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');end if;
 if protect_credit and (credit is null or (credit->>'expired')::boolean or (credit->>'remainingMicros')::bigint<reserve+5000000) then
  raise exception 'Your AI dollar budget cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');
 end if;
 if credit is null and (exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first) or exists(select 1 from finance_openai_credit_plan where owner_id=_owner and enabled)) then raise exception 'Your AI credit is not recorded for this provider. Automatic mode uses tracked credits only';end if;
 if credit is not null then
  if (credit->>'expired')::boolean then raise exception 'Your AI credit has expired. Update Models & credits or switch providers';end if;
  if (credit->>'remainingMicros')::bigint<reserve then raise exception 'Your AI credit cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');end if;
 end if;
 spent:=finance_ai_spending(_owner);
 if session.id is not null then
  session_used:=finance_ai_session_used(session.id);
  if session_used+reserve>session.budget_micros then raise exception 'Your AI dollar budget cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');end if;
 end if;
 if b.daily_micros=0 or (session.id is null and (spent->>'day')::bigint+reserve>b.daily_micros) or (spent->>'month')::bigint+reserve>b.monthly_micros then raise exception 'Your AI dollar budget cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');end if;
 if c.request_limit_enabled and (select count(*) from finance_ai_receipt_runs where owner_id=_owner and started_at>now()-interval '24 hours')>=c.request_limit then raise exception 'Your request limit for the last 24 hours has been reached';end if;
 if exists(select 1 from finance_ai_receipt_runs where owner_id=_owner and status='running' and started_at>now()-interval '10 minutes') then raise exception 'An analysis is already running. Wait before starting another';end if;
 insert into finance_ai_receipt_runs(owner_id,request_id,input_hash,cache_hash,provider,model) values(_owner,_request,_hash,_cache,c.provider,c.model) returning id into run;
 insert into finance_ai_charges(run_id,owner_id,reserved_micros,rates,stage,session_id) values(run,_owner,reserve,rates,case when _research then 'research' else 'analysis' end,session.id);
 return jsonb_build_object('id',run,'status','new','provider',c.provider,'model',c.model,'credential',c.credential,'reservedMicros',reserve);
end;$$;

create or replace function finance_ai_credit_pick(_owner uuid) returns text language sql stable security definer set search_path=public,pg_temp as $
 select c.provider from finance_ai_connections c join finance_ai_credits g using(owner_id,provider)
 join finance_ai_prices p on p.provider=c.provider and p.model=c.model and p.valid_until>now()
 left join finance_ai_settings s on s.owner_id=c.owner_id
 where c.owner_id=_owner and now()<(g.expires_on+1)::timestamp at time zone 'UTC'
 and (finance_ai_credit_status(c.owner_id,c.provider)->>'remainingMicros')::bigint>=greatest(1,g.blocked_required_micros)+case when c.provider='openai' and exists(select 1 from finance_openai_credit_plan p where p.owner_id=_owner and p.enabled) then 5000000 else 0 end
 order by g.expires_on,(c.provider is not distinct from s.active_provider) desc,c.provider limit 1;
$;

create or replace function finance_ai_next_window(_owner uuid, _required bigint) returns timestamptz
language plpgsql stable security definer set search_path=public,pg_temp as $
declare
  cap integer; cap_enabled boolean; credit jsonb; active text; floor_micros bigint:=0;
  due timestamptz := now();
  slot timestamptz;
  budget finance_ai_budgets;
  spent jsonb;
begin
  if exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first) then
   active:=finance_ai_credit_pick(_owner);
   if active is null then return 'infinity';end if;
  else select active_provider into active from finance_ai_settings where owner_id=_owner;end if;
  select c.request_limit,c.request_limit_enabled into cap,cap_enabled from finance_ai_connections c
    join finance_ai_settings s on s.owner_id=c.owner_id 
    where c.owner_id=_owner and c.provider=active;
  credit:=finance_ai_credit_status(_owner,active);
  if exists(select 1 from finance_openai_credit_plan where owner_id=_owner and enabled) then
   if credit is null then return 'infinity';end if;
   if active='openai' then floor_micros:=5000000;end if;
  end if;
  if credit is not null and ((credit->>'expired')::boolean or (credit->>'remainingMicros')::bigint<greatest(1,_required)+floor_micros) then return 'infinity';end if;
  if cap is null or cap < 1 then return 'infinity'; end if;
  if cap_enabled then
  select started_at + interval '24 hours' into slot from finance_ai_receipt_runs
    where owner_id=_owner and started_at > now()-interval '24 hours'
    order by started_at desc offset (cap-1) limit 1;
  due := greatest(due,slot);
  end if;
  if _required > 0 then
    select * into budget from finance_ai_budgets where owner_id=_owner;
    spent := finance_ai_spending(_owner);
    if (spent->>'held')::bigint+_required > least(coalesce(budget.daily_micros,1000000),coalesce(budget.monthly_micros,5000000)) then
      return 'infinity';
    end if;
    if (spent->>'day')::bigint+_required > coalesce(budget.daily_micros,1000000) then
      due := greatest(due,(date_trunc('day',now() at time zone 'UTC')+interval '1 day') at time zone 'UTC');
    end if;
    if (spent->>'month')::bigint+_required > coalesce(budget.monthly_micros,5000000) then
      due := greatest(due,(date_trunc('month',now() at time zone 'UTC')+interval '1 month') at time zone 'UTC');
    end if;
  end if;
  return due;
end;$;

create trigger finance_credit_plan_window_changed after insert or update on finance_openai_credit_plan for each row execute function finance_ai_credit_window_changed();

-- Catch-up uses the same scheduler, planner, permissions, and work journal.
-- It is explicitly opt-in, only for already-running unified workflows, once
-- per recorded expiry, and never starts a new cycle on an assumed grant.
alter function finance_dispatch_autopilot() rename to finance_dispatch_autopilot_regular;
create function finance_dispatch_autopilot() returns integer language plpgsql security definer set search_path=public,pg_temp as $$
declare p record;c jsonb;amount bigint;spent jsonb;expiry date;begin
 for p in select a.owner_id,b.monthly_micros from finance_openai_credit_plan g join finance_autopilot_settings a using(owner_id) join finance_ai_budgets b using(owner_id)
 where g.enabled and a.enabled and a.background_enabled and a.workflow_scope='all_enabled' and a.failure_count<3
 and a.status in ('ready','working','limit','error')
 and coalesce(a.lease_until,'-infinity')<clock_timestamp()
 and not exists(select 1 from finance_ai_work_sessions w where w.owner_id=a.owner_id and w.status='active') limit 5
 loop
  begin
   -- Never wait behind a different operation in the scheduler.
   if not pg_try_advisory_xact_lock(hashtextextended('ai:'||p.owner_id::text,0)) then continue;end if;
   c:=finance_ai_credit_status(p.owner_id,'openai');
   if c is null or (c->>'expired')::boolean then continue;end if;
   expiry:=(c->>'expiresOn')::date;
   if expiry>(now() at time zone 'UTC')::date+3 or exists(select 1 from finance_ai_work_sessions w where w.owner_id=p.owner_id and w.kind='expiry' and w.credit_expiry=expiry) then continue;end if;
   spent:=finance_ai_spending(p.owner_id);
   amount:=least(95000000,p.monthly_micros-(spent->>'month')::bigint,(c->>'remainingMicros')::bigint-5000000);
   if amount>=1000000 then perform finance_open_ai_session(p.owner_id,amount,'expiry',true);end if;
  exception when raise_exception or unique_violation then
   -- Preconditions changed, no request was sent; the regular scheduler continues.
   continue;
  end;
 end loop;
 return finance_dispatch_autopilot_regular();
end;$$;
revoke all on function finance_dispatch_autopilot(),finance_dispatch_autopilot_regular() from public,anon,authenticated;
grant execute on function finance_dispatch_autopilot() to service_role;
commit;
