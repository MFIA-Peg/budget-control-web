-- Retire only the independent Budget Control Gate pilot. Never cascade into shared objects.
DROP FUNCTION IF EXISTS public.budget_gate_catalog(),
              public.budget_gate_read(bigint),
              public.budget_gate_write(bigint,text,text,uuid,integer,jsonb),
              public.budget_gate_post(bigint,jsonb) RESTRICT;
DROP FUNCTION IF EXISTS budget_gate.full_access(bigint,text),
              budget_gate.can_write_department(bigint),
              budget_gate.departments(bigint) RESTRICT;
DROP TABLE IF EXISTS budget_gate.events, budget_gate.lines, budget_gate.plans, budget_gate.ledger RESTRICT;
DROP SCHEMA IF EXISTS budget_gate RESTRICT;
