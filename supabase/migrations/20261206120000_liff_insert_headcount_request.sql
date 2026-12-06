-- liff_insert_headcount_request —— 讓原生 App（anon + line_user_id）送人力需求單。
--
-- 為什麼需要：網頁版是用登入者 auth 身分直接 INSERT headcount_requests，
-- 但 App 走 anon、沒有 Supabase auth session，RLS 擋得掉直接插入。所以比照
-- 其他 liff_insert_* 開一支 SECURITY DEFINER：由 line_user_id 解出員工後代插，
-- chain 傳 NULL 讓既有 trigger 解出正確簽核鏈 + 快照 + 通知。
--
-- idempotent（CREATE OR REPLACE）。欄位對齊 headcount_requests schema 與
-- 網頁版 HeadcountRequest.jsx 的 payload。

CREATE OR REPLACE FUNCTION public.liff_insert_headcount_request(
  p_line_user_id text,
  p_payload      json
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  emp     employees;
  new_id  int;
  v_chain int;
BEGIN
  SELECT * INTO emp FROM public._liff_resolve_employee(p_line_user_id);
  IF emp.id IS NULL THEN
    RETURN json_build_object('ok', false, 'error', 'EMPLOYEE_NOT_FOUND');
  END IF;

  -- 必填：職務名稱
  IF COALESCE(btrim(p_payload->>'job_title'), '') = '' THEN
    RETURN json_build_object('ok', false, 'error', 'JOB_TITLE_REQUIRED');
  END IF;

  INSERT INTO public.headcount_requests (
    organization_id, employee_id, applicant_dept_id, request_date,
    need_dept_id, store_id, headcount, new_reason, job_title, job_type,
    job_description, salary_type, salary_range, management_resp,
    business_travel, work_shift, rest_policy, experience_required,
    education_required, major_required, tool_required, other_conditions,
    status, approval_chain_id, current_step
  ) VALUES (
    emp.organization_id,
    emp.id,
    NULLIF(p_payload->>'applicant_dept_id', '')::int,
    COALESCE(NULLIF(p_payload->>'request_date', '')::date, CURRENT_DATE),
    NULLIF(p_payload->>'need_dept_id', '')::int,
    NULLIF(p_payload->>'store_id', '')::int,
    GREATEST(COALESCE(NULLIF(p_payload->>'headcount', '')::int, 1), 1),
    NULLIF(p_payload->>'new_reason', ''),
    p_payload->>'job_title',
    NULLIF(p_payload->>'job_type', ''),
    NULLIF(p_payload->>'job_description', ''),
    NULLIF(p_payload->>'salary_type', ''),
    NULLIF(p_payload->>'salary_range', ''),
    NULLIF(p_payload->>'management_resp', ''),
    NULLIF(p_payload->>'business_travel', ''),
    NULLIF(p_payload->>'work_shift', ''),
    NULLIF(p_payload->>'rest_policy', ''),
    NULLIF(p_payload->>'experience_required', ''),
    NULLIF(p_payload->>'education_required', ''),
    NULLIF(p_payload->>'major_required', ''),
    NULLIF(p_payload->>'tool_required', ''),
    NULLIF(p_payload->>'other_conditions', ''),
    '申請中', NULL, 0
  )
  RETURNING id, approval_chain_id INTO new_id, v_chain;

  RETURN json_build_object('ok', true, 'id', new_id, 'approval_chain_id', v_chain);
END $function$;

-- DEFINER 函式收 anon 要先 REVOKE PUBLIC 再明確授權
REVOKE ALL ON FUNCTION public.liff_insert_headcount_request(text, json) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.liff_insert_headcount_request(text, json) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
