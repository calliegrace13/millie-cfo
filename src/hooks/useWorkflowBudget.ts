import {useQuery, useQueryClient} from '@tanstack/react-query';
import {useAuth} from './useAuth';
import {financeDb} from './useHousehold';

export type WorkflowBudgetMode = 'economy' | 'balanced' | 'credit_utilization';

type BudgetSession = {
  id: string;
  limitMicros: number;
  startedAt: string;
  expiresAt: string;
  endedAt: string | null;
  outcome: 'budget' | 'complete' | 'review' | 'credit' | 'allowance' | 'stopped' | 'expired' | 'error' | null;
  usage: {settled: number; held: number};
};

type WorkflowBudget = {
  mode: WorkflowBudgetMode | null;
  catchup: boolean | null;
  session: BudgetSession | null;
};

export function useWorkflowBudget() {
  const {user} = useAuth();
  const queryClient = useQueryClient();
  const key = ['workflow-budget', user?.id];
  const query = useQuery({
    queryKey: key,
    enabled: !!user,
    refetchInterval: 15000,
    queryFn: async () => {
      const {data, error} = await financeDb.rpc('finance_ai_workflow_budget_status');
      if (error) throw Error('The budget session status could not load.');
      return data as WorkflowBudget;
    },
  });

  async function save(name: string, args?: Record<string, unknown>) {
    const {error} = await financeDb.rpc(name, args);
    if (error) throw Error(error.message);
    await Promise.all(
      ['workflow-budget', 'autopilot', 'ai-policies', 'ai-costs', 'ai-connection']
        .map((part) => queryClient.invalidateQueries({queryKey: [part, user?.id]})),
    );
  }

  return {
    ...query,
    start: (expected: number, amountMicros: number) => save('finance_start_ai_budget_session', {
      _expected: expected,
      _budget_micros: amountMicros,
    }),
    stop: (id: string) => save('finance_stop_ai_budget_session', {_session: id}),
    setPlan: (mode: WorkflowBudgetMode, catchup: boolean, revision: number) => save('finance_set_ai_workflow_plan', {
      _mode: mode,
      _catchup: catchup,
      _budget_revision: revision,
    }),
    clearPlan: () => save('finance_clear_ai_workflow_plan'),
  };
}

export type WorkflowBudgetControls = ReturnType<typeof useWorkflowBudget>;
