-- liff_bind_by_name —— 原生 App 的自助綁定，取代官方帳號的「/註冊 姓名」指令。
--
-- 為什麼需要：現在綁定靠在官方 LINE 對話框打「/註冊 洪伯嘉」，由 messaging
-- webhook 的 command-handlers-workflow.ts 處理。App 不是對話框、代打不了那個
-- 指令，所以把同一段邏輯搬成一支 RPC：姓名配對在職員工 → 剛好一位就 upsert
-- employee_line_accounts（_liff_resolve_employee 只認 line_user_id，不看
-- channel，所以綁好後所有 liff_* RPC 立刻認得）。
--
-- 行為對齊 bot：name/name_en ilike、status='在職'、0 筆→NOT_FOUND、
-- 多筆→MULTIPLE（回候選讓使用者選完整姓名）、剛好一筆→綁定。
-- idempotent。

CREATE OR REPLACE FUNCTION public.liff_bind_by_name(
  p_line_user_id text,
  p_name         text,
  p_display_name text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_kw        text := btrim(COALESCE(p_name, ''));
  v_matches   employees[];
  v_emp       employees;
  v_channel   int;
  v_is_primary boolean;
BEGIN
  IF v_kw = '' THEN
    RETURN json_build_object('ok', false, 'error', 'NAME_REQUIRED');
  END IF;

  -- 已經綁過就直接回成功（避免重複送出時報錯）
  SELECT e.* INTO v_emp FROM public._liff_resolve_employee(p_line_user_id) e;
  IF v_emp.id IS NOT NULL THEN
    RETURN json_build_object('ok', true, 'employee_id', v_emp.id, 'name', v_emp.name, 'already', true);
  END IF;

  -- 姓名／英文名模糊配對在職員工（對齊 bot：ilike、在職、最多 5 筆）
  SELECT array_agg(e) INTO v_matches
  FROM (
    SELECT * FROM public.employees
    WHERE status = '在職'
      AND (name ILIKE '%' || v_kw || '%' OR name_en ILIKE '%' || v_kw || '%')
    ORDER BY (name = v_kw) DESC, id ASC
    LIMIT 5
  ) e;

  IF v_matches IS NULL OR array_length(v_matches, 1) = 0 THEN
    RETURN json_build_object('ok', false, 'error', 'NOT_FOUND');
  END IF;

  IF array_length(v_matches, 1) > 1 THEN
    RETURN json_build_object(
      'ok', false, 'error', 'MULTIPLE',
      'candidates', (
        SELECT json_agg(json_build_object('id', m.id, 'name', m.name, 'name_en', m.name_en, 'store', m.store))
        FROM unnest(v_matches) m
      )
    );
  END IF;

  v_emp := v_matches[1];

  -- channel_id：取預設／第一個 line_channel（resolver 不看 channel，取一個有效 FK 即可）
  SELECT id INTO v_channel FROM public.line_channels
   ORDER BY COALESCE(is_default, false) DESC, id ASC LIMIT 1;

  -- 跨所有 OA 的第一筆綁定設為 primary
  v_is_primary := NOT EXISTS (
    SELECT 1 FROM public.employee_line_accounts WHERE employee_id = v_emp.id
  );

  INSERT INTO public.employee_line_accounts (
    employee_id, channel_id, line_user_id, display_name,
    is_primary, is_verified, linked_at, last_active_at
  ) VALUES (
    v_emp.id, v_channel, p_line_user_id, NULLIF(btrim(COALESCE(p_display_name, '')), ''),
    v_is_primary, true, now(), now()
  )
  ON CONFLICT (channel_id, line_user_id)
  DO UPDATE SET employee_id = EXCLUDED.employee_id, is_verified = true, last_active_at = now();

  RETURN json_build_object('ok', true, 'employee_id', v_emp.id, 'name', v_emp.name);
END $function$;

REVOKE ALL ON FUNCTION public.liff_bind_by_name(text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.liff_bind_by_name(text, text, text) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
