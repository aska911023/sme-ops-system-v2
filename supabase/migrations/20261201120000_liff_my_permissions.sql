-- ============================================================
-- liff_my_permissions — 一次取回某人全部生效的權限碼
--
-- 動機：原生 App 要做成「一個首頁、權限驅動卡片牆」，首頁得知道這個人
-- 有哪些入口。現行做法是一個權限碼打一次 liff_has_permission，光 HRHub
-- 就 4 次往返；要涵蓋全部權限等級會變成數十次，在行動網路下不可接受。
--
-- 關鍵設計：**直接疊在 liff_employee_has_permission 之上**，不自己重寫
-- 一套判定。那支有 super_admin 全通、revoke 優先於 grant、再看
-- 角色／部門／職位的語意；若這裡另寫一份，兩邊遲早會分歧，結果是首頁
-- 顯示了入口、點進去卻被擋 —— 比不顯示還糟。
--
-- 為什麼不用現成的 get_employee_effective_permissions：那支只 GRANT 給
-- authenticated，LIFF 與 App 都走 anon key，呼叫不到。
--
-- 本檔為純新增，不更動任何既有函式。
-- 可重複執行（Supabase Studio 不包 transaction，一律寫成 idempotent）。
-- ============================================================

CREATE OR REPLACE FUNCTION public.liff_my_permissions(p_line_user_id text)
RETURNS TABLE (code text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $fn$
  WITH me AS (
    SELECT id FROM public._liff_resolve_employee(p_line_user_id)
  )
  SELECT p.code
  FROM public.permissions p
  CROSS JOIN me
  WHERE me.id IS NOT NULL
    AND public.liff_employee_has_permission(me.id, p.code)
  ORDER BY p.code;
$fn$;

COMMENT ON FUNCTION public.liff_my_permissions(text) IS
  '回傳該 LINE 使用者所有生效的權限碼。語意與 liff_has_permission 完全一致（疊在同一支判定之上），供 App 一次取回以驅動導覽。';

-- DEFINER 函式預設會授給 PUBLIC，先收回再逐一給，避免多給了不該有的角色
REVOKE ALL ON FUNCTION public.liff_my_permissions(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.liff_my_permissions(text) TO anon, authenticated;
