-- ════════════════════════════════════════════════════════════════════════════
-- 補回兩支只存在於前一代正式庫的輔助函式
--
-- 這兩支當初直接在 Supabase Studio 建立,從未寫成 migration,因此以 migration
-- 重建的環境會缺失。定義自 wineswee's Project 原樣取出,未作任何修改。
--
--   _all_project_ids                   專案 id 展開(含子專案)
--   _my_workflow_ids_via_task_mention  由任務提及反查可見的流程 id
-- ════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public._all_project_ids()
 RETURNS bigint[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(array_agg(id::bigint), '{}')::bigint[] FROM projects
$function$;

CREATE OR REPLACE FUNCTION public._my_workflow_ids_via_task_mention()
 RETURNS bigint[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(array_agg(DISTINCT wid), '{}')::bigint[] FROM (
    SELECT t.workflow_instance_id::bigint AS wid FROM tasks t WHERE t.assignee_id = current_employee_id() AND t.workflow_instance_id IS NOT NULL
    UNION
    SELECT t.workflow_instance_id::bigint FROM task_mentions tm JOIN tasks t ON t.id = tm.task_id
      WHERE tm.mentioned_employee_id = current_employee_id() AND t.workflow_instance_id IS NOT NULL
  ) s
$function$;
