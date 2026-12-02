import fs from 'node:fs';import os from 'node:os';import path from 'node:path';import {spawnSync} from 'node:child_process';
const target=process.env.PG_TEST_URL;if(!target)throw Error('Set PG_TEST_URL to a disposable local millie_bank_test database.');
const u=new URL(target);if(!['localhost','127.0.0.1','[::1]'].includes(u.hostname)||!/^\/millie_bank_test[a-z0-9_]*$/.test(u.pathname))throw Error('Disposable local database required.');
const read=p=>fs.readFileSync(new URL(p,import.meta.url),'utf8');
const gmail=read('../supabase/migrations/20261023020000_gmail_receipts.sql');
const tables=gmail.slice(gmail.indexOf('create table if not exists finance_email_connections'),gmail.indexOf('create table if not exists finance_email_oauth_states'));
const migration=(read('../supabase/migrations/20261129010000_activity_and_incremental_context.sql')+'\n'+read('../supabase/migrations/20261202010100_ai_workflow_history.sql')).replace(/^begin;|^commit;/gm,'');
const file=path.join(os.tmpdir(),`millie-incremental-${process.pid}.sql`);
try{fs.writeFileSync(file,'begin;\n'+read('./incremental-context-setup.sql')+'\n'+tables+'\n'+migration+'\n'+read('./incremental-context-cases.sql')+'\nrollback;');const r=spawnSync(process.env.PSQL_BIN||'psql',[target,'-X','-v','ON_ERROR_STOP=1','-f',file],{encoding:'utf8'});if(r.error)throw r.error;if(r.status!==0)throw Error(r.stderr||r.stdout);console.log('PASS actual SQL broad onboarding, page resume, completion watermark, incremental query, window change, transition audit and owner isolation.');}finally{fs.rmSync(file,{force:true});}
