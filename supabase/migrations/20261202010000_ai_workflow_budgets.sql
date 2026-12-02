begin;

create table finance_ai_workflow_plans (
  owner_id uuid primary key references auth.users(id) on delete cascade,
  mode text not null check (mode in ('economy','balanced','credit_utilization')),
  allow_expiring_catchup boolean not null default true
);

create table finance_ai_workflow_sessions (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  budget_micros bigint not null check (budget_micros between 1000000 and 25000000),
  started_at timestamptz not null default now(),
  expires_at timestamptz not null,
  resume_background boolean not null,
  ended_at timestamptz,
  outcome text check (outcome in ('budget','complete','review','credit','allowance','stopped','expired','error'))
);

create unique index finance_ai_one_open_session on finance_ai_workflow_sessions(owner_id) where ended_at is null;
create index finance_ai_workflow_session_history on finance_ai_workflow_sessions(owner_id,started_at desc);
alter table finance_ai_charges add column workflow_session_id uuid references finance_ai_workflow_sessions(id) on delete set null;
create index finance_ai_charge_session on finance_ai_charges(workflow_session_id) where workflow_session_id is not null;

alter table finance_ai_workflow_plans enable row level security;
alter table finance_ai_workflow_sessions enable row level security;
revoke all on finance_ai_workflow_plans, finance_ai_workflow_sessions from public,anon,authenticated;

create function finance_ai_session_usage(_session uuid) returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
  select jsonb_build_object(
    'settled',coalesce(sum(cost_micros) filter (where state='settled'),0),
    'held',coalesce(sum(reserved_micros) filter (where state in ('reserved','sent','uncertain')),0))
  from finance_ai_charges where workflow_session_id=_session;
$$;

create function finance_ai_workflow_budget_status() returns jsonb
language sql stable security definer set search_path=public,pg_temp as $$
  select jsonb_build_object(
    'mode',(select mode from finance_ai_workflow_plans where owner_id=auth.uid()),
    'catchup',(select allow_expiring_catchup from finance_ai_workflow_plans where owner_id=auth.uid()),
    'session',(
      select jsonb_build_object('id',id,'limitMicros',budget_micros,'startedAt',started_at,
        'expiresAt',expires_at,'endedAt',ended_at,'outcome',outcome,'usage',finance_ai_session_usage(id))
      from finance_ai_workflow_sessions where owner_id=auth.uid()
      order by (ended_at is null) desc,started_at desc limit 1
    ));
$$;

-- The owner must opt in to the preset. Later changes to mode preserve their limits.
create function finance_set_ai_workflow_plan(_mode text,_catchup boolean,_budget_revision integer) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  u uuid:=auth.uid();
begin
  if u is null or _mode is null or _mode not in ('economy','balanced','credit_utilization') or _catchup is null then
    raise exception 'Choose an AI workflow mode.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
  if exists(select 1 from finance_ai_workflow_sessions where owner_id=u and ended_at is null) then
    raise exception 'Stop the current budget session before changing the credit plan.';
  end if;
  if not exists(select 1 from finance_ai_workflow_plans where owner_id=u) then
    perform finance_set_ai_budget(1000000,95000000,_budget_revision);
  end if;
  insert into finance_ai_workflow_plans(owner_id,mode,allow_expiring_catchup) values(u,_mode,_catchup)
  on conflict (owner_id) do update set mode=excluded.mode,allow_expiring_catchup=excluded.allow_expiring_catchup;
  update finance_autopilot_settings set next_run_at=now()
    where owner_id=u and enabled and background_enabled and coalesce(lease_until,'-infinity')<=clock_timestamp();
end;
$$;

create function finance_clear_ai_workflow_plan() returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  u uuid:=auth.uid();
begin
  if u is null then raise exception 'Sign in first.'; end if;
  perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
  if exists(select 1 from finance_ai_workflow_sessions where owner_id=u and ended_at is null) then
    raise exception 'Stop the current budget session before changing credit protection.';
  end if;
  perform 1 from finance_autopilot_settings where owner_id=u and lease_until>clock_timestamp() for update;
  if found then raise exception 'Your current task is still running. Update credit protection after its checkpoint.'; end if;
  delete from finance_ai_workflow_plans where owner_id=u;
  update finance_autopilot_settings set next_run_at=now()
    where owner_id=u and enabled and background_enabled and coalesce(lease_until,'-infinity')<=clock_timestamp();
end;
$$;

-- Catch-up uses the recorded credit's expiry and still obeys the monthly limit
-- and reserve. A budget explicitly set to zero blocks every type of paid work.
create function finance_ai_credit_catchup(_owner uuid,_provider text) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
  select exists(
    select 1 from finance_ai_workflow_plans p join finance_ai_credits c using(owner_id)
    where p.owner_id=_owner and p.allow_expiring_catchup and c.provider=_provider
      and c.expires_on between (now() at time zone 'UTC')::date and (now() at time zone 'UTC')::date+2
  );
$$;

-- Only already selected, verified models on linked providers are eligible.
-- Economy favors lower priced calls. Balanced uses approaching expiry and
-- retains the active model for ties. Credit utilization favors expiring credit.
create or replace function finance_ai_credit_pick(_owner uuid) returns text
language sql stable security definer set search_path=public,pg_temp as $$
  select c.provider
  from finance_ai_connections c join finance_ai_credits g using(owner_id,provider)
  join finance_ai_prices p on p.provider=c.provider and p.model=c.model and p.valid_until>now()
  left join finance_ai_settings s on s.owner_id=c.owner_id
  left join finance_ai_workflow_plans w on w.owner_id=c.owner_id
  where c.owner_id=_owner and now()<(g.expires_on+1)::timestamp at time zone 'UTC'
    and (finance_ai_credit_status(c.owner_id,c.provider)->>'remainingMicros')::bigint
      >=greatest(1,g.blocked_required_micros)+case when w.owner_id is not null then 5000000 else 0 end
  order by
    case when w.mode='economy' then p.input_rate*10000+p.output_rate*6000 end,
    g.expires_on,
    case when w.mode='credit_utilization' then p.input_rate*10000+p.output_rate*6000 end desc,
    (c.provider is not distinct from s.active_provider) desc,c.provider
  limit 1;
$$;

create function finance_start_ai_budget_session(_expected integer,_budget_micros bigint) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  u uuid:=auth.uid();
  s finance_autopilot_settings;
  b finance_ai_budgets;
  credit_provider text;
  credit_remaining bigint;
begin
  if u is null or _budget_micros is null or _budget_micros not between 1000000 and 25000000 then
    raise exception 'Choose a session budget of $1 to $25.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
  perform pg_advisory_xact_lock(hashtextextended('autopilot:'||u::text,0));
  select * into s from finance_autopilot_settings where owner_id=u for update;
  if exists(select 1 from finance_ai_workflow_sessions where owner_id=u and ended_at is null) then
    raise exception 'A budget session is already active.';
  end if;
  select * into b from finance_ai_budgets where owner_id=u;
  if exists(select 1 from finance_ai_workflow_plans where owner_id=u)
      or exists(select 1 from finance_ai_settings where owner_id=u and credits_first) then
    credit_provider:=finance_ai_credit_pick(u);
  else
    select active_provider into credit_provider from finance_ai_settings where owner_id=u;
  end if;
  select case when (credit->>'expired')::boolean=false then (credit->>'remainingMicros')::bigint else 0 end
    into credit_remaining from finance_ai_credit_status(u,credit_provider) credit;
  if coalesce(credit_remaining,0)<=0 then
    raise exception 'Record a usable credit balance in Models & credits before starting a budget session.';
  end if;
  if (finance_ai_spending(u)->>'month')::bigint>=coalesce(b.monthly_micros,5000000) then
    raise exception 'Your monthly AI budget has no room for another session.';
  end if;
  perform finance_start_ai_workflow(_expected);
  insert into finance_ai_workflow_sessions(owner_id,budget_micros,expires_at,resume_background)
  values(u,_budget_micros,least(now()+interval '24 hours',(date_trunc('month',now() at time zone 'UTC')+interval '1 month') at time zone 'UTC'),
    coalesce(s.enabled and s.background_enabled,false));
  update finance_autopilot_settings set summary='The budget session is queued in your existing workflow.' where owner_id=u;
end;
$$;

create function finance_finish_ai_budget_session(_owner uuid,_outcome text) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  resume_background boolean;
begin
  update finance_ai_workflow_sessions set ended_at=clock_timestamp(),outcome=_outcome
    where owner_id=_owner and ended_at is null
    returning finance_ai_workflow_sessions.resume_background into resume_background;
  if found and not resume_background then
    update finance_autopilot_settings set enabled=false,background_enabled=false,status='paused',revision=revision+1
      where owner_id=_owner and (enabled or background_enabled);
  end if;
end;
$$;

-- Stop preserves a recurring workflow if this session temporarily accelerated it.
create function finance_stop_ai_budget_session(_session uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  u uuid:=auth.uid();
  s finance_autopilot_settings;
begin
  if u is null then raise exception 'Sign in first.'; end if;
  perform pg_advisory_xact_lock(hashtextextended('ai:'||u::text,0));
  select * into s from finance_autopilot_settings where owner_id=u for update;
  if not exists(select 1 from finance_ai_workflow_sessions where owner_id=u and id=_session and ended_at is null) then return; end if;
  perform finance_finish_ai_budget_session(u,'stopped');
  update finance_autopilot_settings set revision=revision+1,
    status=case when enabled then 'ready' else 'paused' end,next_run_at=now()+interval '1 minute',
    summary='Budget session stopped. A request already sent may still finish.'
  where owner_id=u;
end;
$$;

alter function finance_background_autopilot(boolean,integer) rename to finance_background_autopilot_base;
revoke all on function finance_background_autopilot_base(boolean,integer) from authenticated;
create function finance_background_autopilot(_enabled boolean,_expected integer) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  perform pg_advisory_xact_lock(hashtextextended('ai:'||auth.uid()::text,0));
  if _enabled and exists(select 1 from finance_ai_workflow_sessions where owner_id=auth.uid() and ended_at is null) then
    raise exception 'A budget session is already active.';
  end if;
  perform finance_background_autopilot_base(_enabled,_expected);
  if not _enabled then perform finance_finish_ai_budget_session(auth.uid(),'stopped'); end if;
end;
$$;

-- Keep the normal workflow entry point and its policy activation. While a
-- manual session is open, an old tab cannot convert it into a recurring run.
alter function finance_start_ai_workflow(integer) rename to finance_start_ai_workflow_base;
revoke all on function finance_start_ai_workflow_base(integer) from authenticated;
create function finance_start_ai_workflow(_expected integer) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  perform pg_advisory_xact_lock(hashtextextended('ai:'||auth.uid()::text,0));
  if exists(select 1 from finance_ai_workflow_sessions where owner_id=auth.uid() and ended_at is null) then
    raise exception 'A budget session is already active.';
  end if;
  perform finance_start_ai_workflow_base(_expected);
end;
$$;

create function finance_autopilot_finish_budget(_owner uuid,_lease uuid,_outcome text,_summary text,_attention jsonb) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
  perform 1 from finance_autopilot_settings where owner_id=_owner and lease=_lease for update;
  if not found then return; end if;
  perform finance_finish_ai_budget_session(_owner,_outcome);
  perform finance_autopilot_end(_owner,_lease,
    case when _outcome='error' then 'error' when _outcome='review' then 'needs_input' else 'idle' end,
    _summary,_attention);
end;
$$;

-- An unaffordable, entirely unsent task can be set aside for this session.
-- Any metered stage remains pinned for later recovery on its original request.
create function finance_autopilot_defer_budget_task(_owner uuid,_lease uuid,_work uuid) returns boolean
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  session_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
  perform 1 from finance_autopilot_settings where owner_id=_owner and lease=_lease and enabled for update;
  if not found then return false; end if;
  select id into session_id from finance_ai_workflow_sessions where owner_id=_owner and ended_at is null;
  if not found then return false; end if;
  update finance_autopilot_work set status='skipped',fingerprint=fingerprint||':deferred:'||session_id::text,
    summary='The maximum charge did not fit this session. This task can run later.',
    result=jsonb_build_object('budgetDeferredSession',session_id,'originalFingerprint',fingerprint),
    updated_at=clock_timestamp()
  where owner_id=_owner and id=_work and status='running' and not finance_ai_work_metered(owner_id,request_id,created_at);
  return found;
end;
$$;

-- Staged rollout: the old worker may finish a legacy step, but only the
-- upgraded, lease-aware worker may start a session or an expiring-credit step.
alter function finance_autopilot_begin(uuid) rename to finance_autopilot_begin_base;
revoke all on function finance_autopilot_begin_base(uuid) from service_role;
create function finance_autopilot_begin(_owner uuid) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
  if exists(select 1 from finance_ai_workflow_sessions where owner_id=_owner and ended_at is null)
      or exists(select 1 from finance_ai_workflow_plans where owner_id=_owner) then
    return jsonb_build_object('status','paused','summary','Budgeted work is waiting for the upgraded scheduler.');
  end if;
  return finance_autopilot_begin_base(_owner);
end;
$$;

create function finance_autopilot_begin_budgeted(_owner uuid) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  s finance_autopilot_settings;
  session finance_ai_workflow_sessions;
  p finance_ai_workflow_plans;
  c finance_ai_connections;
  chosen text;
  lease_id uuid:=gen_random_uuid();
  session_used jsonb;
  claimed jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
  select * into s from finance_autopilot_settings where owner_id=_owner for update;
  if not found or not s.enabled then return jsonb_build_object('paused',true); end if;
  if s.lease_until>clock_timestamp() or exists(select 1 from finance_ai_receipt_runs where owner_id=_owner and status='running'
      and started_at>now()-interval '10 minutes') then
    return jsonb_build_object('busy',true);
  end if;
  select * into session from finance_ai_workflow_sessions where owner_id=_owner and ended_at is null;
  if session.id is not null then
    session_used:=finance_ai_session_usage(session.id);
    if session.expires_at<=clock_timestamp()
        or (session_used->>'settled')::bigint+(session_used->>'held')::bigint>=session.budget_micros then
      perform finance_finish_ai_budget_session(_owner,case when session.expires_at<=clock_timestamp() then 'expired' else 'budget' end);
      update finance_autopilot_settings set lease=null,lease_until=null,status=case when enabled then 'idle' else 'paused' end,
        summary='The budget session ended and saved its progress.',next_run_at=now()+interval '15 minutes',
        last_finished_at=clock_timestamp(),updated_at=clock_timestamp() where owner_id=_owner;
      return jsonb_build_object('status','idle');
    end if;
  end if;
  select * into p from finance_ai_workflow_plans where owner_id=_owner;
  if p.owner_id is null then
    claimed:=finance_autopilot_begin_base(_owner);
    if session.id is not null and claimed->>'status'='limit' then
      perform finance_finish_ai_budget_session(_owner,'credit');
    end if;
    return claimed||jsonb_build_object('sessionId',session.id,'mode','balanced');
  end if;

  -- Keep a paid or recoverable stage on its original provider.
  if not exists(select 1 from finance_autopilot_work w where w.owner_id=_owner and w.status='running'
      and finance_ai_work_metered(w.owner_id,w.request_id,w.created_at)) then
    chosen:=finance_ai_credit_pick(_owner);
    if chosen is null then
      if session.id is not null then perform finance_finish_ai_budget_session(_owner,'credit'); end if;
      update finance_autopilot_settings set status=case when enabled then 'limit' else 'paused' end,next_run_at='infinity',
        summary='Your AI credits cannot cover another task above the $5 reserve. Refresh a balance in Models & credits.',
        updated_at=clock_timestamp() where owner_id=_owner;
      return jsonb_build_object('status','limit');
    end if;
    select * into c from finance_ai_connections where owner_id=_owner and provider=chosen;
    if s.provider is distinct from c.provider or s.model is distinct from c.model then
      update finance_autopilot_work set status='skipped',summary='Credit routing changed the model before any paid call.',
        result='{"modelSwitchedBeforeSend":true}',updated_at=now() where owner_id=_owner and status='running';
      update finance_autopilot_settings set provider=c.provider,model=c.model,revision=revision+1
        where owner_id=_owner returning * into s;
    end if;
    update finance_ai_settings set active_provider=c.provider,updated_at=now()
      where owner_id=_owner and active_provider is distinct from c.provider;
  end if;
  update finance_autopilot_settings set lease=lease_id,lease_until=clock_timestamp()+interval '5 minutes',
    status='working',last_started_at=clock_timestamp(),updated_at=clock_timestamp() where owner_id=_owner;
  return jsonb_build_object('lease',lease_id,'provider',s.provider,'model',s.model,'revision',s.revision,
    'workflow_scope',s.workflow_scope,'sessionId',session.id,
    'mode',case when p.mode<>'economy' and finance_ai_credit_catchup(_owner,s.provider) then 'credit_utilization' else p.mode end);
end;
$$;

create or replace function finance_ai_advance_credit(_owner uuid,_lease uuid,_required bigint) returns boolean language plpgsql security definer set search_path=public,pg_temp as $$
declare s finance_autopilot_settings;begin
 if _owner is null or _lease is null or _required is null or _required<0 then return false;end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
 select * into s from finance_autopilot_settings where owner_id=_owner and lease=_lease and lease_until>clock_timestamp() for update;
 if not found or not s.enabled or not (exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first)
    or exists(select 1 from finance_ai_workflow_plans where owner_id=_owner)) then return false;end if;
 if exists(select 1 from finance_ai_receipt_runs where owner_id=_owner and status='running' and started_at>now()-interval '10 minutes') then return false;end if;
 if exists(select 1 from finance_autopilot_work w where w.owner_id=_owner and w.status='running' and finance_ai_work_metered(w.owner_id,w.request_id,w.created_at)) then return false;end if;
 update finance_ai_credits set blocked_required_micros=greatest(blocked_required_micros,_required,1) where owner_id=_owner and provider=s.provider;
 update finance_autopilot_work set status='skipped',
  fingerprint=case when exists(select 1 from finance_ai_workflow_plans where owner_id=_owner) then fingerprint||':credit:'||id::text else fingerprint end,summary='Credit could not cover this task. No paid request was sent; upcoming work can use the next credit.',result='{"modelSwitchedBeforeSend":true}',updated_at=now() where owner_id=_owner and status='running';
 update finance_autopilot_settings set lease=null,lease_until=null,status='ready',next_run_at=now(),last_finished_at=clock_timestamp(),updated_at=clock_timestamp(),summary='Checking the next available credit before another paid task.' where owner_id=_owner;
 return true;
end;$$;

create or replace function finance_ai_next_window(_owner uuid, _required bigint) returns timestamptz
language plpgsql stable security definer set search_path=public,pg_temp as $$
declare
  cap integer; cap_enabled boolean; credit jsonb; active text;
  due timestamptz := now();
  slot timestamptz;
  budget finance_ai_budgets;
  spent jsonb;
  daily bigint; reserve_floor bigint; catchup_start timestamptz;
begin
  if exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first)
     or exists(select 1 from finance_ai_workflow_plans where owner_id=_owner) then
   active:=finance_ai_credit_pick(_owner);
   if active is null then return 'infinity';end if;
  else select active_provider into active from finance_ai_settings where owner_id=_owner;end if;
  select c.request_limit,c.request_limit_enabled into cap,cap_enabled from finance_ai_connections c
    join finance_ai_settings s on s.owner_id=c.owner_id
    where c.owner_id=_owner and c.provider=active;
  credit:=finance_ai_credit_status(_owner,active);
  reserve_floor:=case when exists(select 1 from finance_ai_workflow_plans where owner_id=_owner) then 5000000 else 0 end;
  if credit is not null and ((credit->>'expired')::boolean or (credit->>'remainingMicros')::bigint<greatest(1,_required)+reserve_floor) then return 'infinity';end if;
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
    daily:=coalesce(budget.daily_micros,1000000);
    if daily=0 or (spent->>'held')::bigint+_required>coalesce(budget.monthly_micros,5000000) then return 'infinity'; end if;
    if not finance_ai_credit_catchup(_owner,active) and (spent->>'day')::bigint+_required>daily then
      if (spent->>'held')::bigint+_required>daily then
        select (expires_on-2)::timestamp at time zone 'UTC' into catchup_start
          from finance_ai_credits join finance_ai_workflow_plans using(owner_id)
          where owner_id=_owner and provider=active and allow_expiring_catchup;
        if catchup_start is null then return 'infinity'; end if;
        due:=greatest(due,catchup_start);
      else
        due:=greatest(due,(date_trunc('day',now() at time zone 'UTC')+interval '1 day') at time zone 'UTC');
      end if;
    end if;
    if (spent->>'month')::bigint+_required > coalesce(budget.monthly_micros,5000000) then
      due := greatest(due,(date_trunc('month',now() at time zone 'UTC')+interval '1 month') at time zone 'UTC');
    end if;
  end if;
  return due;
end;$$;

create function finance_ai_reserve_budgeted(_owner uuid,_request uuid,_hash text,_cache text,_bytes integer,_output integer,_research boolean,_provider text,_model text,_lease uuid) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare prior finance_ai_receipt_runs;c finance_ai_connections;p finance_ai_prices;b finance_ai_budgets;spent jsonb;reserve bigint;run uuid;tokens bigint;credit jsonb;long_priced boolean;rates jsonb;
 session finance_ai_workflow_sessions;
 session_used jsonb;
 planned boolean;
 bypass_daily boolean;
 floor_micros bigint;
begin
 if _owner is null or _request is null or _hash is null or _cache is null or _hash!~'^[a-f0-9]{64}$' or _cache!~'^[a-f0-9]{64}$' or _bytes is null or _bytes not between 1 and 180000 or _output is null or _output not between 1 and 6000 or _research is null then raise exception 'Invalid cost reservation';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
 if _lease is not null then
  perform 1 from finance_autopilot_settings where owner_id=_owner and lease=_lease
    and enabled and background_enabled and lease_until>clock_timestamp() for update;
  if not found then raise exception 'Your AI workflow was paused or its lease expired.'; end if;
  select * into session from finance_ai_workflow_sessions where owner_id=_owner and ended_at is null;
  if session.id is not null and session.expires_at<=clock_timestamp() then
    raise exception 'Your AI budget session expired.';
  end if;
 end if;
 select * into prior from finance_ai_receipt_runs where owner_id=_owner and request_id=_request;
 if found then
  if prior.input_hash<>_hash then raise exception 'Request ID already used';end if;
  return jsonb_build_object('id',prior.id,'status',prior.status,'result',prior.result,'provider',prior.provider,'model',prior.model,'responseCipher',prior.response_cipher);
 end if;
 select fc.* into c from finance_ai_connections fc join finance_ai_settings s on s.owner_id=fc.owner_id and s.active_provider=fc.provider where fc.owner_id=_owner;
 if not found then raise exception 'Connect and select an AI provider in Customize Millie';end if;
 if c.provider is distinct from _provider or c.model is distinct from _model then raise exception 'Your provider changed. No data was sent';end if;
 select * into prior from finance_ai_receipt_runs where owner_id=_owner and provider=c.provider and model=c.model and (cache_hash=_cache or input_hash=_hash) and status='succeeded' and started_at>now()-interval '30 days' order by started_at desc limit 1;
 if found then return jsonb_build_object('id',prior.id,'status',prior.status,'result',prior.result,'provider',prior.provider,'model',prior.model,'responseCipher',prior.response_cipher);end if;
 select * into p from finance_ai_prices where provider=c.provider and model=c.model and valid_until>clock_timestamp();
 if not found then raise exception 'Your model needs verified pricing before another paid call. Choose a priced model or ask the website owner to refresh its rates';end if;
 insert into finance_ai_budgets(owner_id) values(_owner) on conflict do nothing;select * into b from finance_ai_budgets where owner_id=_owner;
 -- UTF-8 bytes plus 4096 framing/schema tokens conservatively bound ordinary text.
 -- Search is opaque: reserve THREE full context passes, not a guessed short result.
 tokens:=case when _research then p.context_tokens::bigint*3 else _bytes+4096 end;
 long_priced:=p.provider='openai' and p.model='gpt-6.1-sol';
 rates:=to_jsonb(p)||case when long_priced then jsonb_build_object('long_context_threshold',272000,'long_input_multiplier',2,'long_output_multiplier',1.5) else '{}'::jsonb end;
 reserve:=ceil(tokens*p.input_rate*case when _research and long_priced then 2 else 1 end+_output*p.output_rate*case when _research then 3 else 1 end*case when _research and long_priced then 1.5 else 1 end+case when _research then 2*p.search_rate else 0 end);
 planned:=exists(select 1 from finance_ai_workflow_plans where owner_id=_owner);
 floor_micros:=case when planned then 5000000 else 0 end;
 credit:=finance_ai_credit_status(_owner,c.provider);
 if credit is null and (planned or session.id is not null or exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first)) then raise exception 'Your AI credit is not recorded for this provider. Automatic mode uses tracked credits only';end if;
 if credit is not null then
  if (credit->>'expired')::boolean then raise exception 'Your AI credit has expired. Update Models & credits or switch providers';end if;
  if (credit->>'remainingMicros')::bigint<reserve+floor_micros then raise exception 'Your AI credit cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');end if;
 end if;
 spent:=finance_ai_spending(_owner);
 if session.id is not null then
  session_used:=finance_ai_session_usage(session.id);
  if (session_used->>'settled')::bigint+(session_used->>'held')::bigint+reserve>session.budget_micros
      or (spent->>'month')::bigint+reserve>b.monthly_micros or b.daily_micros=0 then
    raise exception 'Your AI dollar budget for this session cannot cover the next task.';
  end if;
 end if;
 bypass_daily:=_lease is not null and (session.id is not null or finance_ai_credit_catchup(_owner,c.provider));
 if b.daily_micros=0 or (not bypass_daily and (spent->>'day')::bigint+reserve>b.daily_micros)
     or (spent->>'month')::bigint+reserve>b.monthly_micros then raise exception 'Your AI dollar budget cannot cover the next task (maximum cost $%).',to_char(reserve/1000000.0,'FM9999990.000000');end if;
 if c.request_limit_enabled and (select count(*) from finance_ai_receipt_runs where owner_id=_owner and started_at>now()-interval '24 hours')>=c.request_limit then raise exception 'Your request limit for the last 24 hours has been reached';end if;
 if exists(select 1 from finance_ai_receipt_runs where owner_id=_owner and status='running' and started_at>now()-interval '10 minutes') then raise exception 'An analysis is already running. Wait before starting another';end if;
 insert into finance_ai_receipt_runs(owner_id,request_id,input_hash,cache_hash,provider,model) values(_owner,_request,_hash,_cache,c.provider,c.model) returning id into run;
 insert into finance_ai_charges(run_id,owner_id,reserved_micros,rates,stage,workflow_session_id) values(run,_owner,reserve,rates,case when _research then 'research' else 'analysis' end,session.id);
 return jsonb_build_object('id',run,'status','new','provider',c.provider,'model',c.model,'credential',c.credential,'reservedMicros',reserve);
end;$$;

create function finance_reserve_receipt_sources_budgeted(_owner uuid,_request uuid,_hash text,_cache text,_bytes integer,_output integer,_research boolean,_provider text,_model text,_keys text[],_lease uuid) returns jsonb
language plpgsql security definer set search_path=public,pg_temp as $$
declare reserved jsonb;
begin
 if _research or cardinality(_keys) not between 1 and 10 or _keys is null or exists(select 1 from unnest(_keys) k where k is null or k !~ '^[A-Za-z0-9_-]{43}$') then raise exception 'Invalid receipt fingerprints';end if;
 perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
 if exists(select 1 from finance_receipt_source_history(_owner,_keys)) then raise exception 'Receipt history changed. Check the saved results before continuing.';end if;
 reserved:=finance_ai_reserve_budgeted(_owner,_request,_hash,_cache,_bytes,_output,false,_provider,_model,_lease);
 if reserved->>'status'='new' then update finance_ai_receipt_runs set receipt_source_keys=_keys where id=(reserved->>'id')::uuid and owner_id=_owner;end if;
 return reserved;
end;$$;

-- Both interactive tools and older clients still use the central accountant.
create or replace function finance_ai_reserve(_owner uuid,_request uuid,_hash text,_cache text,_bytes integer,
  _output integer,_research boolean,_provider text,_model text) returns jsonb
language sql security definer set search_path=public,pg_temp as $$
  select finance_ai_reserve_budgeted(_owner,_request,_hash,_cache,_bytes,_output,_research,_provider,_model,null);
$$;

-- Serialize the final transition to sent with Stop and budget edits.
create function finance_ai_mark_workflow_sent(_owner uuid,_run uuid,_lease uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
  session finance_ai_workflow_sessions;
  planned boolean;
  credited finance_ai_credits;
  provider_key text;
  budget finance_ai_budgets;
  spent jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('ai:'||_owner::text,0));
  perform 1 from finance_autopilot_settings where owner_id=_owner and lease=_lease and lease_until>clock_timestamp()
    and enabled and background_enabled for update;
  if not found then raise exception 'Your AI workflow was paused or its lease expired.'; end if;

  select r.provider into provider_key from finance_ai_receipt_runs r where r.id=_run and r.owner_id=_owner;
  select w.* into session from finance_ai_charges c join finance_ai_workflow_sessions w on w.id=c.workflow_session_id
    where c.owner_id=_owner and c.run_id=_run;
  if session.ended_at is not null then
    raise exception 'Your AI workflow was paused or its lease expired.';
  end if;
  if session.expires_at<=clock_timestamp() then
    raise exception 'Your AI budget session expired.';
  end if;

  select * into budget from finance_ai_budgets where owner_id=_owner;
  if budget.daily_micros=0 or budget.monthly_micros=0 then
    raise exception 'Your AI spending limit is set to zero.';
  end if;
  spent:=finance_ai_spending(_owner);
  if (spent->>'month')::bigint>budget.monthly_micros or
      (session.id is null and not finance_ai_credit_catchup(_owner,provider_key) and (spent->>'day')::bigint>budget.daily_micros) then
    raise exception 'Your AI dollar limits changed. The reserved request was not sent.';
  end if;

  planned:=exists(select 1 from finance_ai_workflow_plans where owner_id=_owner);
  select * into credited from finance_ai_credits where owner_id=_owner and provider=provider_key;
  if (credited.owner_id is null and (planned or session.id is not null or
        exists(select 1 from finance_ai_settings where owner_id=_owner and credits_first)))
      or (credited.owner_id is not null and ((credited.expires_on+1)::timestamp at time zone 'UTC'<=clock_timestamp()
        or credited.amount_micros-greatest(0,finance_ai_credit_used(_owner,provider_key)-credited.baseline_micros)
          <case when planned then 5000000 else 0 end)) then
    raise exception 'Your AI credit changed. The reserved request was not sent.';
  end if;
  perform finance_ai_mark_sent(_owner,_run);
end;
$$;

revoke all on function finance_ai_session_usage(uuid),finance_finish_ai_budget_session(uuid,text),
  finance_ai_credit_catchup(uuid,text) from public,anon,authenticated;
revoke all on function finance_ai_workflow_budget_status(),finance_set_ai_workflow_plan(text,boolean,integer),
  finance_clear_ai_workflow_plan(),finance_start_ai_budget_session(integer,bigint),finance_stop_ai_budget_session(uuid),
  finance_background_autopilot(boolean,integer),finance_start_ai_workflow(integer) from public,anon,authenticated;
grant execute on function finance_ai_workflow_budget_status(),finance_set_ai_workflow_plan(text,boolean,integer),
  finance_clear_ai_workflow_plan(),finance_start_ai_budget_session(integer,bigint),finance_stop_ai_budget_session(uuid),
  finance_background_autopilot(boolean,integer),finance_start_ai_workflow(integer) to authenticated;
revoke all on function finance_autopilot_begin(uuid),finance_autopilot_begin_budgeted(uuid),
  finance_autopilot_finish_budget(uuid,uuid,text,text,jsonb),finance_autopilot_defer_budget_task(uuid,uuid,uuid),
  finance_ai_reserve_budgeted(uuid,uuid,text,text,integer,integer,boolean,text,text,uuid),
  finance_reserve_receipt_sources_budgeted(uuid,uuid,text,text,integer,integer,boolean,text,text,text[],uuid),
  finance_ai_mark_workflow_sent(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function finance_autopilot_begin(uuid),finance_autopilot_begin_budgeted(uuid),
  finance_autopilot_finish_budget(uuid,uuid,text,text,jsonb),finance_autopilot_defer_budget_task(uuid,uuid,uuid),
  finance_ai_reserve_budgeted(uuid,uuid,text,text,integer,integer,boolean,text,text,uuid),
  finance_reserve_receipt_sources_budgeted(uuid,uuid,text,text,integer,integer,boolean,text,text,text[],uuid),
  finance_ai_mark_workflow_sent(uuid,uuid,uuid) to service_role;

commit;
