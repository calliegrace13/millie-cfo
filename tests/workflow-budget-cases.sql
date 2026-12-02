do $$
declare
  u uuid:=gen_random_uuid();
  another uuid:=gen_random_uuid();
  lease_id uuid;
  session_id uuid;
  run_id uuid;
  task_id uuid:=gen_random_uuid();
  r jsonb;
  blocked boolean;
begin
  insert into auth.users(id) values(u),(another);
  perform set_config('request.jwt.claim.sub',u::text,true);
  insert into finance_ai_connections(owner_id,provider,model,credential,key_suffix,request_limit_enabled)
    values(u,'openai','session-fixture','fixture','test',false);
  insert into finance_ai_settings(owner_id,active_provider) values(u,'openai');
  insert into finance_ai_prices(provider,model,input_rate,output_rate,cached_rate,write_rate,context_tokens,valid_until)
    values('openai','session-fixture',100,200,0,0,10000,now()+interval '1 day');
  perform finance_set_ai_workflow_plan('balanced',true,0);
  if not exists(select 1 from finance_ai_budgets where owner_id=u and daily_micros=1000000 and monthly_micros=95000000) then
    raise exception 'Credit preset did not save its dollar limits';
  end if;
  if exists(select 1 from finance_autopilot_settings where owner_id=u and enabled) then
    raise exception 'Saving a plan started inference';
  end if;

  blocked:=false;
  begin
    perform finance_start_ai_budget_session(0,3000000);
  exception when raise_exception then
    if sqlerrm not like 'Record a usable credit%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Unfunded session started'; end if;

  perform finance_set_ai_credit('openai',100000000,(now() at time zone 'UTC')::date+10,null);
  perform finance_start_ai_budget_session(0,3000000);
  if finance_autopilot_begin(u) ? 'lease' then raise exception 'Old worker entered a budget session'; end if;
  r:=finance_autopilot_begin_budgeted(u);
  lease_id:=(r->>'lease')::uuid;
  session_id:=(r->>'sessionId')::uuid;
  if lease_id is null or session_id is null or r->>'workflow_scope'<>'all_enabled' then
    raise exception 'Budget session did not start the exact workflow';
  end if;
  if (finance_autopilot_begin_budgeted(u)->>'busy')::boolean is distinct from true then
    raise exception 'A second worker acquired the lease';
  end if;

  blocked:=false;
  begin
    perform finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('1',64),repeat('2',64),1000,6000,false,
      'openai','session-fixture',gen_random_uuid());
  exception when raise_exception then
    if sqlerrm not like 'Your AI workflow was paused%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Unowned lease reserved a charge'; end if;

  blocked:=false;
  begin
    perform finance_ai_reserve(u,gen_random_uuid(),repeat('1',64),repeat('2',64),1000,6000,false,'openai','session-fixture');
  exception when raise_exception then
    if sqlerrm not like 'Your AI dollar budget cannot%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Interactive call consumed the manual-session allowance'; end if;

  r:=finance_reserve_receipt_sources_budgeted(u,gen_random_uuid(),repeat('1',64),repeat('2',64),
    1000,6000,false,'openai','session-fixture',array[repeat('a',43)],lease_id);
  run_id:=(r->>'id')::uuid;
  if (finance_ai_session_usage(session_id)->>'held')::bigint<>1709600 then raise exception 'Session hold missing'; end if;
  perform finance_ai_mark_workflow_sent(u,run_id,lease_id);
  perform finance_ai_settle(u,run_id,'{"input":100,"cached":0,"cacheWrite":0,"output":150,"searches":0}');
  update finance_ai_receipt_runs set status='succeeded' where id=run_id;
  if finance_ai_session_usage(session_id)<>'{"settled":40000,"held":0}'::jsonb then
    raise exception 'Settlement did not release the unused reservation';
  end if;

  blocked:=false;
  begin
    perform finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('3',64),repeat('4',64),15000,6000,false,
      'openai','session-fixture',lease_id);
  exception when raise_exception then
    if sqlerrm not like 'Your AI dollar budget for this session%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Oversized task exceeded session authorization'; end if;
  insert into finance_autopilot_work(id,owner_id,status,fingerprint,request_id) values(task_id,u,'running','fixture-fingerprint',gen_random_uuid());
  if not finance_autopilot_defer_budget_task(u,lease_id,task_id) then raise exception 'Unsent task could not be set aside'; end if;
  if not exists(select 1 from finance_autopilot_work where id=task_id and status='skipped'
      and result->>'originalFingerprint'='fixture-fingerprint') then
    raise exception 'Deferred candidate cannot be reconsidered by a later session';
  end if;

  r:=finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('5',64),repeat('6',64),1000,6000,false,
    'openai','session-fixture',lease_id);
  run_id:=(r->>'id')::uuid;
  perform finance_stop_ai_budget_session(session_id);
  blocked:=false;
  begin
    perform finance_ai_mark_workflow_sent(u,run_id,lease_id);
  exception when raise_exception then
    if sqlerrm not like 'Your AI workflow was paused%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Stopped session sent a reserved request'; end if;
  perform finance_ai_settle(u,run_id,null);
  update finance_ai_receipt_runs set status='failed' where id=run_id;
  if (finance_ai_workflow_budget_status()->'session'->>'outcome')<>'stopped'
      or exists(select 1 from finance_autopilot_settings where owner_id=u and background_enabled) then
    raise exception 'One-off session left automatic work enabled';
  end if;

  perform set_config('request.jwt.claim.sub',another::text,true);
  if finance_ai_workflow_budget_status()<>'{"mode":null,"catchup":null,"session":null}'::jsonb then
    raise exception 'Other user could see session or budget';
  end if;
  perform set_config('request.jwt.claim.sub',u::text,true);

  -- Catch-up still respects the $5 credit reserve, monthly cap and zero stop.
  update finance_autopilot_settings set enabled=true,background_enabled=true,lease=null,lease_until=null where owner_id=u;
  perform finance_set_ai_credit('openai',6500000,(now() at time zone 'UTC')::date+2,1);
  r:=finance_autopilot_begin_budgeted(u);
  lease_id:=(r->>'lease')::uuid;
  if r->>'mode'<>'credit_utilization' then raise exception 'Last three days did not activate catch-up'; end if;
  blocked:=false;
  begin
    perform finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('7',64),repeat('8',64),1000,6000,false,
      'openai','session-fixture',lease_id);
  exception when raise_exception then
    if sqlerrm not like 'Your AI credit cannot cover%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Catch-up spent the credit reserve'; end if;
  perform finance_set_ai_credit('openai',100000000,(now() at time zone 'UTC')::date+2,2);
  update finance_ai_budgets set daily_micros=0 where owner_id=u;
  blocked:=false;
  begin
    perform finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('7',64),repeat('8',64),1000,6000,false,
      'openai','session-fixture',lease_id);
  exception when raise_exception then
    if sqlerrm not like 'Your AI dollar budget cannot%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Catch-up bypassed zero stop'; end if;
  update finance_ai_budgets set daily_micros=1000000,monthly_micros=1600000 where owner_id=u;
  blocked:=false;
  begin
    perform finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('7',64),repeat('8',64),1000,6000,false,
      'openai','session-fixture',lease_id);
  exception when raise_exception then
    if sqlerrm not like 'Your AI dollar budget cannot%' then raise; end if;
    blocked:=true;
  end;
  if not blocked then raise exception 'Catch-up bypassed monthly budget'; end if;
  update finance_ai_budgets set monthly_micros=95000000 where owner_id=u;
  r:=finance_ai_reserve_budgeted(u,gen_random_uuid(),repeat('7',64),repeat('8',64),1000,6000,false,
    'openai','session-fixture',lease_id);
  if r->>'status'<>'new' then raise exception 'Catch-up did not permit eligible reservation'; end if;

  if has_function_privilege('authenticated','finance_ai_reserve_budgeted(uuid,uuid,text,text,integer,integer,boolean,text,text,uuid)','EXECUTE')
      or has_function_privilege('authenticated','finance_autopilot_begin_budgeted(uuid)','EXECUTE')
      or has_function_privilege('authenticated','finance_ai_session_usage(uuid)','EXECUTE') then
    raise exception 'Private budget functions exposed to browser';
  end if;
end;
$$;

rollback;
