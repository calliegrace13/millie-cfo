create table auth.users(id uuid primary key);
alter table finance_ai_receipt_runs add column receipt_source_keys text[];
alter table finance_ai_budgets add column revision integer not null default 1,
  add column tracking_since timestamptz default now(),add column updated_at timestamptz default now();
create table finance_ai_budget_history(owner_id uuid,old_value jsonb,new_value jsonb);
alter table finance_autopilot_work add column id uuid default gen_random_uuid(),add column fingerprint text;

-- Synthetic source index. The production reservation wrapper is loaded by the harness.
create function finance_receipt_source_history(uuid,text[]) returns setof text
language sql as $$select null::text where false$$;
