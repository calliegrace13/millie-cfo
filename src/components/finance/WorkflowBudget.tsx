import {useEffect, useState, type FormEvent} from 'react';
import {Link} from 'react-router-dom';
import {Button} from '@/components/ui/button';
import {Input} from '@/components/ui/input';
import type {AICostStatus} from '@/hooks/useAICosts';
import type {WorkflowBudgetControls, WorkflowBudgetMode} from '@/hooks/useWorkflowBudget';

const usd = new Intl.NumberFormat('en-US', {style: 'currency', currency: 'USD', maximumFractionDigits: 2});
const outcomes = {
  budget: 'No remaining task fits the available budget.',
  complete: 'Millie finished the available checks.',
  review: 'Millie finished independent work. Review saved questions and proposals in Needs you.',
  credit: 'Available credits could not cover another task.',
  allowance: 'The request allowance blocked further work.',
  stopped: 'You stopped the session.',
  expired: 'The session reached its time limit.',
  error: 'The worker paused after repeated errors. Check the activity and saved tasks.',
};

export function WorkflowBudget({
  controls, budget, workflowRevision, ready, working, onStart,
}: {
  controls: WorkflowBudgetControls;
  budget?: AICostStatus['budget'];
  workflowRevision: number;
  ready: boolean;
  working: boolean;
  onStart: () => void;
}) {
  const [amount, setAmount] = useState('5');
  const [mode, setMode] = useState<WorkflowBudgetMode>('balanced');
  const [catchup, setCatchup] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const savedMode = controls.data?.mode;
  const savedCatchup = controls.data?.catchup;
  const session = controls.data?.session;
  const running = !!session && !session.endedAt;
  const amountMicros = Math.round(Number(amount) * 1e6);
  const validAmount = /^\d+(\.\d{1,2})?$/.test(amount) && amountMicros >= 1e6 && amountMicros <= 25e6;

  useEffect(() => {
    setMode(savedMode ?? 'balanced');
    setCatchup(savedCatchup ?? true);
  }, [savedMode, savedCatchup]);

  async function submit(action: () => Promise<void>) {
    setSaving(true);
    setError('');
    try {
      await action();
    } catch (failure) {
      setError((failure as Error).message);
    } finally {
      setSaving(false);
    }
  }

  function start(e: FormEvent) {
    e.preventDefault();
    if (!ready || working || running || saving || !validAmount) return;
    void submit(async () => {
      await controls.start(workflowRevision, amountMicros);
      onStart();
    });
  }

  if (controls.isPending) return <p className="text-sm text-muted-foreground">Checking your AI session budget…</p>;
  if (controls.error) return <p role="alert" className="text-sm text-destructive">{controls.error.message}</p>;

  return <div className="space-y-4">
    <section className="rounded-2xl border bg-muted/20 p-4 sm:p-5 space-y-3" aria-labelledby="budget-session-title">
      <h3 id="budget-session-title" className="font-semibold">Run with a budget</h3>
      {session && <div className="space-y-1" role="status">
        <p className="text-sm font-medium">{running ? 'Session active' : 'Last session'} · {usd.format(session.usage.settled / 1e6)} spent of {usd.format(session.limitMicros / 1e6)}</p>
        <progress aria-label="Budget session usage including reservations" className="h-1.5 w-full accent-primary"
          max={session.limitMicros} value={Math.min(session.limitMicros, session.usage.settled + session.usage.held)} />
        {session.usage.held > 0 && <p className="text-xs text-muted-foreground">{usd.format(session.usage.held / 1e6)} held for pending or uncertain calls.</p>}
        {session.outcome && <p className="text-sm text-muted-foreground">{outcomes[session.outcome]}</p>}
      </div>}
      {running ? <Button variant="outline" size="sm" disabled={saving} onClick={() => void submit(() => controls.stop(session.id))}>
        Stop budget session
      </Button> : <form className="flex flex-wrap items-end gap-3" onSubmit={start}>
        <label className="text-sm" htmlFor="millie-session-budget">Session limit (USD)
          <Input id="millie-session-budget" className="mt-1 w-32" type="number" min="1" max="25" step="0.01"
            value={amount} onChange={(e) => setAmount(e.target.value)} required />
        </label>
        <Button type="submit" size="sm" disabled={!ready || working || saving || !validAmount}>Start budget session</Button>
      </form>}
      <p className="text-xs text-muted-foreground">A $1–$25 session uses the same enabled tools and saved questions. It can exceed the usual daily allowance within your monthly cap and recorded credits. Millie stops when available work or funding runs out.</p>
      <Link className="text-xs text-primary underline" to="/customize#ai-models">Models & credits</Link>
    </section>
    <details className="rounded-2xl border p-4">
      <summary className="cursor-pointer text-sm font-medium">Monthly credit plan{savedMode ? ' · Active' : ''}</summary>
      <div className="mt-3 space-y-3">
        <p className="text-sm text-muted-foreground">
          The preset starts with a $1 daily allowance and a $95 monthly limit. Paid calls require recorded credits and leave at least $5 of each recorded balance.
        </p>
        <label className="block text-sm" htmlFor="millie-budget-mode">Workflow mode
          <select id="millie-budget-mode" className="mt-1 block rounded border bg-background p-2" value={mode}
            onChange={(e) => setMode(e.target.value as WorkflowBudgetMode)} disabled={saving || running}>
            <option value="economy">Economy</option>
            <option value="balanced">Balanced</option>
            <option value="credit_utilization">Credit utilization</option>
          </select>
        </label>
        <p className="text-xs text-muted-foreground">
          {mode === 'economy' ? 'Prioritizes purchase and receipt work, uses lower-priced connected models, and skips optional public research.'
            : mode === 'balanced' ? 'Rotates across task areas and uses the earliest-expiring eligible credit.'
              : 'Prioritizes deeper reviews using expiring credits. Millie only runs checks with work available.'}
        </p>
        <label className="flex items-start gap-2 text-sm">
          <input className="mt-1 accent-primary" type="checkbox" checked={catchup} disabled={saving || running}
            onChange={(e) => setCatchup(e.target.checked)} />
          Let eligible background work use more than the daily allowance during the last three days of a recorded credit.
        </label>
        <div className="flex flex-wrap gap-2">
          <Button variant="outline" size="sm" disabled={!budget || saving || running || working || (savedMode === mode && savedCatchup === catchup)}
            onClick={() => budget && void submit(() => controls.setPlan(mode, catchup, budget.revision))}>
            {savedMode ? 'Save plan settings' : 'Apply $95 monthly credit plan'}
          </Button>
          {savedMode && <Button variant="ghost" size="sm" disabled={saving || running || working}
            onClick={() => void submit(controls.clearPlan)}>Remove credit plan</Button>}
        </div>
      </div>
    </details>
    {error && <p role="alert" className="text-sm text-destructive">{error}</p>}
  </div>;
}
