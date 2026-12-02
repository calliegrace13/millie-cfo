import {useState} from 'react';
import {useQuery,useQueryClient} from '@tanstack/react-query';
import {Link} from 'react-router-dom';
import {useAuth} from '@/hooks/useAuth';
import {financeDb} from '@/hooks/useHousehold';
import {useAutopilot} from '@/hooks/useAutopilot';
import {useAIConnection} from '@/hooks/useAIConnection';
import {useAICosts} from '@/hooks/useAICosts';
import {Button} from '@/components/ui/button';
import {Input} from '@/components/ui/input';
const usd=(n:number)=>new Intl.NumberFormat('en-US',{style:'currency',currency:'USD',maximumFractionDigits:2}).format(n/1e6);
type Session={id:string;kind:'manual'|'expiry';status:string;budget_micros:number;used_micros:number;started_at:string;finished_at:string|null;summary:string;deadline?:string};
type SessionStatus={creditPlan:boolean;session:Session|null;history:Session[]};
export function AIWorkSessions(){
 const {user}=useAuth(),qc=useQueryClient(),a=useAutopilot(),c=useAIConnection(),cost=useAICosts();
 const [amount,setAmount]=useState('5'),[busy,setBusy]=useState(false),[message,setMessage]=useState(''),[consent,setConsent]=useState(false);
 const q=useQuery({queryKey:['ai-work-sessions',user?.id],enabled:!!user,refetchInterval:5000,queryFn:async()=>{const r=await financeDb.rpc('finance_ai_work_session_status');if(r.error)throw Error(r.error.message);return r.data as SessionStatus;}});
 const run=async(fn:()=>Promise<void>)=>{setBusy(true);setMessage('');try{await fn();setConsent(false);await Promise.all([q.refetch(),a.refetch(),c.refresh(),qc.invalidateQueries({queryKey:['ai-costs',user?.id]})]);}catch(e){setMessage((e as Error).message);}finally{setBusy(false);}};
 if(q.isPending)return <p className="text-sm text-muted-foreground">Loading work sessions…</p>;
 if(q.error||!q.data)return <p role="alert" className="text-sm text-destructive">Work sessions unavailable. <button className="underline" onClick={()=>q.refetch()}>Refresh</button></p>;
 const s=q.data.session,active=s?.status==='active',openai=c.data?.connections.find(x=>x.provider==='openai'),credit=openai?.credit;
 const max=Math.max(0,Math.min(25000000,(credit?.remainingMicros||0)-5000000,(cost.data?.budget.monthly_micros||0)-(cost.data?.usage.month||0)));
 const micros=Math.round(Number(amount)*1e6),valid=amount.trim()!==''&&Number.isSafeInteger(micros)&&micros>=1000000&&micros<=max;
 const ready=!!openai&&c.data?.active==='openai'&&!!credit&&!credit.expired&&openai.pricingReady!==false&&!!cost.data?.pricingReady&&!!cost.data?.budget.daily_micros&&!a.isPending&&!a.error&&!a.busy&&!c.error&&!cost.error;
 return <section className="rounded-2xl border p-4 sm:p-5 space-y-4" aria-label="Dollar-budget AI work sessions">
  <div><h3 className="font-semibold">AI work session</h3><p className="text-sm text-muted-foreground mt-1">Run the existing unified Millie workflow until the next task cannot fit your allowance or there is no independent work left. Your regular daily limit remains unchanged.</p></div>
  <div className="grid grid-cols-2 gap-3 text-sm"><div><p className="text-muted-foreground text-xs">Recorded OpenAI credit</p><strong>{credit?usd(credit.remainingMicros):'Not recorded'}</strong></div><div><p className="text-muted-foreground text-xs">Available for one session</p><strong>{usd(max)}</strong></div></div>
  {s&&<div className="rounded-xl border p-3 space-y-2" role="status"><div className="flex justify-between gap-3 text-sm"><strong>{s.kind==='expiry'?'Credit expiry catch-up':'Manual session'} · {s.status}</strong><strong>{usd(s.used_micros)} / {usd(s.budget_micros)}</strong></div><progress className="w-full h-2 accent-primary" aria-label="Work session allowance used" value={Math.min(s.budget_micros,s.used_micros)} max={s.budget_micros}/><p className="text-xs text-muted-foreground">{s.summary||'Queued or running through the shared task list. Reservations are included; uncertain charges remain held.'}</p>{active&&<p className="text-xs">Deadline: {s.deadline?new Date(s.deadline).toLocaleString():'within 24 hours'}</p>}</div>}
  {active?<Button variant="outline" disabled={busy||a.isPending} onClick={()=>void run(async()=>{const r=await financeDb.rpc('finance_stop_ai_work_session',{_id:s!.id,_expected:a.data?.settings?.revision||0});if(r.error)throw Error(r.error.message);})}>Stop session &amp; pause workflow</Button>:<form className="space-y-3" onSubmit={e=>{e.preventDefault();if(!valid||!ready||!consent)return;void run(async()=>{const r=await financeDb.rpc('finance_start_ai_work_session',{_amount:micros,_expected:a.data?.settings?.revision||0});if(r.error)throw Error(r.error.message);});}}>
   <div className="flex gap-2 flex-wrap">{[1,5,10,25].map(v=><Button type="button" size="sm" variant={Number(amount)===v?'default':'outline'} key={v} disabled={busy||v*1e6>max} onClick={()=>{setAmount(String(v));setConsent(false);}}>${v}</Button>)}</div>
   <label className="block text-sm">Maximum session spend (USD)<Input type="number" min="1" max="25" step="0.01" value={amount} disabled={busy} onChange={e=>{setAmount(e.target.value);setConsent(false);}}/></label>
   <label className="flex gap-2 items-start text-sm"><input type="checkbox" checked={consent} disabled={busy||!ready||!valid} onChange={e=>setConsent(e.target.checked)}/>Authorize this amount for the same all-enabled workflow, preserving existing automatic-save and evidence permissions.</label>
   <Button disabled={busy||!valid||!ready||!consent}>Run up to {valid?usd(micros):'$25'} of work</Button>
   {!ready&&<p className="text-xs text-muted-foreground">Select OpenAI, record your current grant and expiry, verify pricing, and wait for any running task to checkpoint. <Link className="underline" to="/customize#ai-models">Models &amp; credits</Link></p>}
  </form>}
  <p className="text-xs text-muted-foreground">All new paid Millie calls during a session share its allowance, including manual calls. The monthly limit, recorded OpenAI credit less $5, and optional request limit still apply. Sessions expire after at most 24 hours. If the normal workflow was paused, it pauses again when the session finishes.</p>
  <div className="rounded-xl bg-muted/30 p-3 space-y-2"><h4 className="font-medium text-sm">Use expiring OpenAI credits</h4><p className="text-xs text-muted-foreground">Opt in to $1/day and $95 per UTC calendar month, with a $5 recorded grant reserve. In the last three days of a recorded grant, Millie can use the remaining allowance for one catch-up session if your unified workflow is already enabled. It never assumes a new grant; update your actual credit balance and expiry each renewal.</p>
   <Button size="sm" variant="outline" disabled={busy||active||!cost.data||(!q.data.creditPlan&&(!credit||credit.expired))} onClick={()=>void run(async()=>{const r=await financeDb.rpc('finance_set_openai_credit_plan',{_enabled:!q.data!.creditPlan,_budget_revision:cost.data!.budget.revision});if(r.error)throw Error(r.error.message);})}>{q.data.creditPlan?'Disable expiry catch-up':'Enable $95 credit utilization plan'}</Button>
   <p className="text-xs">Credit utilization: {q.data.creditPlan?'Enabled':'Off'}. Disabling does not rewrite your saved dollar limits.</p>
  </div>
  {message&&<p role="alert" className="text-sm text-destructive">{message}</p>}
  {!!q.data.history.length&&<details><summary className="cursor-pointer text-sm">Recent sessions</summary><div className="divide-y">{q.data.history.map(x=><div key={x.id} className="py-2 text-xs"><p>{new Date(x.started_at).toLocaleString()} · {x.kind} · {x.status} · {usd(x.used_micros)} / {usd(x.budget_micros)}</p><p className="text-muted-foreground">{x.summary}</p></div>)}</div></details>}
 </section>;
}
