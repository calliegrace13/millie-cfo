import fs from 'node:fs';import os from 'node:os';import path from 'node:path';import {spawnSync} from 'node:child_process';
const target=process.env.PG_TEST_URL;if(!target)throw Error('Set PG_TEST_URL to a disposable local millie_bank_test* database.');
const u=new URL(target);if(!['localhost','127.0.0.1','[::1]'].includes(u.hostname)||!/^\/millie_bank_test[a-z0-9_]*$/.test(u.pathname))throw Error('Disposable local database required.');
const read=p=>fs.readFileSync(new URL(p,import.meta.url),'utf8');
const spending=read('../supabase/migrations/20261103010000_durable_agent.sql').match(/create function finance_ai_spending\([\s\S]*?\$\$;/)[0];
const strip=s=>s.replace(/^begin;\s*$/gim,'').replace(/^commit;\s*$/gim,'');
const migration=name=>read('../supabase/migrations/'+name+'.sql');
const getFunction=(file,name)=>migration(file).match(new RegExp(`^create (?:or replace )?function ${name}\\([\\s\\S]*?\\$\\$;`,'m'))[0];
const durable='20261103010000_durable_agent';
const moduleModes='20261025030000_module_ai_modes';
const budgetSetup=[
  read('./workflow-budget-setup.sql'),
  getFunction(durable,'finance_set_ai_budget'),
  getFunction(durable,'finance_ai_mark_sent'),
  getFunction(durable,'finance_background_autopilot'),
  getFunction('20261102020000_autopilot','finance_configure_autopilot'),
  getFunction(moduleModes,'finance_ai_task_keys'),
  getFunction(moduleModes,'finance_set_ai_policy'),
  getFunction('20261124030000_unified_ai_workflow','finance_start_ai_workflow'),
  getFunction('20261124050000_unified_workflow_cadence','finance_autopilot_end').replace('create or replace','create'),
  getFunction('20261104010000_receipt_source_recovery','finance_reserve_receipt_sources'),
  strip(migration('20261202010000_ai_workflow_budgets')),
  read('./workflow-budget-cases.sql'),
].join('\n');
const file=path.join(os.tmpdir(),`millie-credit-test-${process.pid}.sql`);
try{fs.writeFileSync(file,read('./workflow-sql-setup.sql')+'\n'+read('./dollar-limits-setup.sql')+'\nalter table finance_ai_prices add unique(provider,model),add column search_block integer default 0,add column source text,add column verified_at timestamptz default now(); alter table finance_ai_charges add column usage jsonb,add column provider_request_id text,add column reason text; alter table finance_ai_settings add column updated_at timestamptz default now(); alter table finance_autopilot_work add column request_id uuid,add column created_at timestamptz default now(),add column updated_at timestamptz,add column summary text,add column result jsonb;\n'+spending+'\n'+strip(read('../supabase/migrations/20261124040000_dollar_first_ai_limits.sql'))+'\n'+strip(read('../supabase/migrations/20261124060000_model_credits.sql'))+'\n'+strip(read('../supabase/migrations/20261124070000_openai_model_rates.sql'))+'\n'+strip(read('../supabase/migrations/20261125010000_automatic_credit_routing.sql'))+'\n'+strip(read('../supabase/migrations/20261125020000_ai_response_recovery.sql'))+'\n'+read('./model-credits-cases.sql').replace('rollback;','')+'\n'+read('./credit-routing-cases.sql').replace('rollback;','')+'\n'+read('./ai-response-recovery-cases.sql').replace('rollback;','')+'\n'+budgetSetup);const r=spawnSync(process.env.PSQL_BIN||'psql',[target,'-X','-v','ON_ERROR_STOP=1','-f',file],{encoding:'utf8'});if(r.error)throw r.error;if(r.status!==0)throw Error(r.stderr||r.stdout);console.log('PASS actual model/credit SQL: reservations, settlement, expiry, model changes, revisions, provider isolation, pending/uncertain calls, balance checkpoints, recovery, private metadata, earliest-expiry routing, safe credit rotation, no paid fallback, live-call/recovery pinning, owner isolation and unchanged dollar limits, and budget-session authorization, metering, stop and credit catch-up. No paid calls.');}finally{fs.rmSync(file,{force:true});}
