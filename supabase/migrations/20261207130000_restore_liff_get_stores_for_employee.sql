-- 修復：liff_get_stores_for_employee 在 demo 庫對所有員工回 null → 打卡頁／LIFF
-- 都讀不到門市座標（2026-12-07 回報，前兩天還正常）。
--
-- 診斷（用 anon RPC 對 live 查證，非猜）：
--   • 83/86 員工有 store_id，0 個指向不存在門市（劉家君 #75 store_id=20=威耀總部，
--     在 stores 內）→ 資料完全正常。
--   • 但本函式對 77/78/10/75 全回 null → 是「函式」壞，不是資料。
--   • 最可能：11-27 那批 462 migration 的重複時間戳，把 20260817240000 的
--     「org guard」版本重跑、蓋回 20260817250000 的乾淨版之後 → guard 失敗
--     導致 CROSS JOIN 撈不到、json_agg 回 null。
--
-- 修法：用「最新時間戳」重新 CREATE OR REPLACE 回乾淨版（無 org guard），
-- 保證排序最後、贏過任何被重跑的舊版。內容與 20260817250000 相同。idempotent。

CREATE OR REPLACE FUNCTION public.liff_get_stores_for_employee(p_employee_id integer)
 RETURNS json
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT json_agg(
    json_build_object(
      'id',                     s.id,
      'name',                   s.name,
      'lat',                    s.lat,
      'lng',                    s.lng,
      'clock_radius',           s.clock_radius,
      'allowed_wifi',           s.allowed_wifi,
      'late_tolerance_minutes', s.late_tolerance_minutes,
      'early_clock_minutes',    s.early_clock_minutes,
      'clock_in_method',        s.clock_in_method,
      'is_primary',             (s.id = e.store_id)
    )
    ORDER BY (s.id = e.store_id) DESC, s.name
  )
  FROM public.employees e
  CROSS JOIN LATERAL (
    SELECT * FROM public.stores
     WHERE id = e.store_id
        OR name = ANY(COALESCE(e.additional_stores, '{}'::TEXT[]))
  ) s
  WHERE e.id = p_employee_id;
$function$;

REVOKE ALL ON FUNCTION public.liff_get_stores_for_employee(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.liff_get_stores_for_employee(integer) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
