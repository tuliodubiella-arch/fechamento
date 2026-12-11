-- A próxima competência nasce da anterior: lista, responsáveis, metas e N/A.
-- Não transporta execução, recebimentos, encerramentos nem datas do mês anterior.
create or replace function public.fc_copy_month_tasks(p_source_competence text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_target text;
  v_added integer := 0;
  v_targets_added integer := 0;
  v_na_added integer := 0;
  v_source_total integer := 0;
begin
  if not public.fc_is_admin() then
    raise exception 'Somente administradores podem copiar a lista de rotinas';
  end if;
  if p_source_competence is null
    or p_source_competence !~ '^[0-9]{4}-(0[1-9]|1[0-2])$'
    or p_source_competence < '2026-09' then
    raise exception 'Selecione setembro/2026 ou um mês posterior';
  end if;
  v_target := to_char((p_source_competence || '-01')::date + interval '1 month', 'YYYY-MM');

  insert into public.fc_targets(company_id, competence, category, sort_order, business_day)
  select c.id, v_target, coalesce(source_goal.category, c.category),
    coalesce(source_goal.sort_order, 9999), source_goal.business_day
  from public.fc_companies c
  left join public.fc_targets source_goal
    on source_goal.company_id = c.id and source_goal.competence = p_source_competence
  where c.active
    and exists (select 1 from public.fc_tasks t
      where t.company_id = c.id
        and fc_internal.task_in_month(t.id, p_source_competence)
        and (t.retired_competence is null or t.retired_competence > v_target))
  on conflict (company_id, competence) do nothing;
  get diagnostics v_targets_added = row_count;

  -- Serializa a cópia com STOP para não considerar como fechado um mês
  -- cuja lista ainda está sendo completada.
  perform 1 from public.fc_targets g
  where g.competence = v_target
    and exists (select 1 from public.fc_tasks t
      where t.company_id = g.company_id
        and fc_internal.task_in_month(t.id, p_source_competence)
        and (t.retired_competence is null or t.retired_competence > v_target))
  order by g.company_id for update;

  select count(*) into v_source_total from public.fc_tasks t
  where fc_internal.task_in_month(t.id, p_source_competence)
    and (t.retired_competence is null or t.retired_competence > v_target);
  insert into public.fc_month_owners(task_id, competence, responsible_id, responsible_legacy_name)
  select t.id, v_target,
    case when source.task_id is not null then source.responsible_id else t.responsible_id end,
    case when source.task_id is not null then source.responsible_legacy_name else t.responsible_legacy_name end
  from public.fc_tasks t
  left join public.fc_month_owners source
    on source.task_id = t.id and source.competence = p_source_competence
  where fc_internal.task_in_month(t.id, p_source_competence)
    and (t.retired_competence is null or t.retired_competence > v_target)
    and not exists (select 1 from public.fc_targets g
      where g.company_id = t.company_id and g.competence = v_target
        and g.delivery_at is not null)
    and not exists (select 1 from public.fc_activity_events e
      where e.task_id = t.id and e.competence = v_target)
    and not exists (select 1 from public.fc_activity_states s
      where s.task_id = t.id and s.competence = v_target
        and (s.status <> 'Não iniciado' or s.total_seconds > 0
          or s.first_started_at is not null or s.finished_at is not null))
  on conflict (task_id, competence) do nothing;
  get diagnostics v_added = row_count;

  -- Só a ausência de documento é uma regra reutilizável. Recebimentos
  -- pertencem à competência em que foram entregues e nunca são copiados.
  insert into public.fc_receipts(company_id, competence, department, status)
  select source.company_id, v_target, source.department, 'N/A'
  from public.fc_receipts source
  join public.fc_targets target_goal
    on target_goal.company_id = source.company_id and target_goal.competence = v_target
  where source.competence = p_source_competence
    and source.department in ('financeiro', 'rh', 'estoque', 'fiscal')
    and source.status = 'N/A'
    and not exists (select 1 from public.fc_receipt_deliveries delivery
      where delivery.company_id = source.company_id
        and delivery.competence = v_target and delivery.department = source.department)
  on conflict (company_id, competence, department) do nothing;
  get diagnostics v_na_added = row_count;

  return jsonb_build_object('source', p_source_competence, 'target', v_target,
    'source_total', v_source_total, 'added', v_added,
    'targets_added', v_targets_added, 'na_added', v_na_added);
end;
$$;
revoke all on function public.fc_copy_month_tasks(text) from public, anon, authenticated;
grant execute on function public.fc_copy_month_tasks(text) to authenticated;

insert into public.fc_release_notes(version, title, details)
values ('2026.12.11.1', 'Cópia mensal de metas e N/A',
  'A cópia mensal cria a competência seguinte com as rotinas, responsáveis, prioridade, ordem, dia útil e marcações N/A de Financeiro, RH, Estoque e Fiscal. Não copia horas, recebimentos ou encerramentos; dados já existentes no destino são preservados. O seletor mostra somente competências cadastradas.')
on conflict (version, title) do nothing;
