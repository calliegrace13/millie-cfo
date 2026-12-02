do $$
declare u uuid:=gen_random_uuid();other uuid:=gen_random_uuid();sid uuid;r jsonb;run uuid;blocked boolean;req uuid;rev integer;lease uuid;begin
 insert into auth.users(id) values(u),(other);
 perform set_config('request.jwt.claim.sub',u::text,true);
 insert into finance_ai_connections(owner_id,provider,model,credential,key_suffix,request_limit,request_limit_enabled) values(u,'openai','session-fixture','not-a-real-key','test',1,false);
 insert into finance_ai_settings(owner_id,active_provider) values(u,'openai');
 insert into finance_ai_budgets(owner_id,daily_micros,monthly_micros) values(u,1000000,95000000);
 insert into finance_ai_prices(provider,model,input_rate,output_rate,cached_rate,write_rate,context_tokens,search_rate,valid_until) values('openai','session-fixture',100,100,100,100,100000,10000,now()+interval '1 day');
 insert into finance_module_preferences values(u,array[]::text[]);
 perform finance_set_ai_credit('openai',100000000,(now() at time zone 'UTC')::date+2,null);
 perform finance_set_openai_credit_plan(true,1);
 -- This uses the actual existing workflow start, not a test-only planner.
 sid:=finance_start_ai_work_session(5000000,0);
 if not exists(select 1 from finance_autopilot_settings where owner_id=u and enabled and background_enabled and workflow_scope='all_enabled') then raise exception 'Session did not enable the existing unified workflow';end if;
 if (finance_ai_work_session_status()->'session'->>'id')::uuid<>sid then raise exception 'Session status missing';end if;
 blocked:=false;begin perform finance_start_ai_work_session(5000000,1);exception when raise_exception then blocked:=true;end;if not blocked then raise exception 'Second active session admitted';end if;
 -- One request reserves $2.0096, larger than the daily $1; session cap still applies.
 req:=gen_random_uuid();r:=finance_ai_reserve(u,req,repeat('a',64),repeat('b',64),10000,6000,false,'openai','session-fixture');
 run:=(r->>'id')::uuid;
 if (r->>'reservedMicros')::bigint<>2009600 or finance_ai_session_used(sid)<>2009600 then raise exception 'Reservation was not metered to the session';end if;
 blocked:=false;begin perform finance_ai_reserve(u,gen_random_uuid(),repeat('c',64),repeat('d',64),10000,6000,false,'openai','session-fixture');exception when raise_exception then blocked:=true;end;if not blocked then raise exception 'Concurrent call admitted';end if;
 update finance_ai_receipt_runs set status='succeeded',result='{"fixture":true}' where id=run;
 update finance_ai_charges set state='settled',cost_micros=1000000,settled_at=now() where run_id=run;
 if finance_ai_session_used(sid)<>1000000 then raise exception 'Unused reservation not released after settlement';end if;
 r:=finance_ai_reserve(u,gen_random_uuid(),repeat('e',64),repeat('f',64),10000,6000,false,'openai','session-fixture');
 run:=(r->>'id')::uuid;
 update finance_ai_receipt_runs set status='failed' where id=run;
 update finance_ai_charges set state='uncertain' where run_id=run;
 if finance_ai_session_used(sid)<>3009600 then raise exception 'Uncertain charge did not remain held';end if;
 blocked:=false;begin perform finance_ai_reserve(u,gen_random_uuid(),repeat('1',64),repeat('2',64),10000,6000,false,'openai','session-fixture');exception when raise_exception then if sqlerrm not like 'Your AI dollar budget cannot%' then raise;end if;blocked:=true;end;if not blocked then raise exception 'Session cap bypassed';end if;
 -- Kill switch and monthly cap remain effective even during sessions.
 update finance_ai_budgets set daily_micros=0 where owner_id=u;
 blocked:=false;begin perform finance_ai_reserve(u,gen_random_uuid(),repeat('3',64),repeat('4',64),1,1,false,'openai','session-fixture');exception when raise_exception then blocked:=true;end;if not blocked then raise exception 'Zero daily stop bypassed';end if;
 update finance_ai_budgets set daily_micros=1000000,monthly_micros=3100000 where owner_id=u;
 blocked:=false;begin perform finance_ai_reserve(u,gen_random_uuid(),repeat('5',64),repeat('6',64),1,1,false,'openai','session-fixture');exception when raise_exception then blocked:=true;end;if not blocked then raise exception 'Monthly cap bypassed';end if;
 update finance_ai_budgets set monthly_micros=95000000 where owner_id=u;
 r:=finance_ai_reserve(u,req,repeat('a',64),repeat('b',64),10000,6000,false,'openai','session-fixture');
 if r->>'status'<>'succeeded' or finance_ai_session_used(sid)<>3009600 then raise exception 'Saved response was charged again';end if;
 -- Existing worker checkpoint closes one-off session and restores pause.
 r:=finance_autopilot_begin(u);lease:=(r->>'lease')::uuid;
 if lease is null then raise exception 'Existing worker could not claim session';end if;
 perform finance_autopilot_end(u,lease,'needs_input','Only questions remain','[]');
 if (select status from finance_ai_work_sessions where id=sid)<>'completed' or (select enabled from finance_autopilot_settings where owner_id=u) then raise exception 'Session-only workflow did not stop';end if;
 if finance_ai_session_used(sid)<>3009600 then raise exception 'Ending session erased uncertain usage';end if;
 if (select daily_micros from finance_ai_budgets where owner_id=u)<>1000000 then raise exception 'Session permanently raised daily cap';end if;
 -- A recorded balance near the reserve cannot be spent, and does not spin.
 select revision into rev from finance_ai_credits where owner_id=u and provider='openai';
 perform finance_set_ai_credit('openai',5000000,(now() at time zone 'UTC')::date+2,rev);
 blocked:=false;begin perform finance_ai_reserve(u,gen_random_uuid(),repeat('7',64),repeat('8',64),1,1,false,'openai','session-fixture');exception when raise_exception then blocked:=true;end;if not blocked then raise exception 'Credit safety reserve bypassed';end if;
 if finance_ai_next_window(u,409800)<>'infinity' then raise exception 'Credit reserve exhaustion would spin';end if;
 perform set_config('request.jwt.claim.sub',other::text,true);
 if finance_ai_work_session_status()->'session'<>'null'::jsonb then raise exception 'Cross-owner session leaked';end if;
 if has_function_privilege('authenticated','finance_open_ai_session(uuid,bigint,text,boolean)','EXECUTE') or has_table_privilege('authenticated','finance_ai_work_sessions','INSERT') then raise exception 'Privileged session operations exposed';end if;
end;$$;
rollback;
