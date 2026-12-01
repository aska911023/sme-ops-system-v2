-- ════════════════════════════════════════════════════════════════════════════
-- 移除 leave_annual_entitlement(integer) 殘留多載
--
-- 現行庫同時存在兩個多載:
--   (p_emp_id integer)                              舊版,無 _same_org_or_super 閘門
--   (p_emp_id integer, p_ref_year integer DEFAULT)  正確版,含閘門
--
-- PostgreSQL 在單參數呼叫時會優先選精確匹配的前者,因此 create_leave_request
-- 與 liff_insert_leave_request(皆以單參數呼叫)實際走的是無閘門的舊版。
-- 前一代正式庫只有雙參數版本,故移除殘留多載,讓單參數呼叫落到帶預設值的正確版。
-- ════════════════════════════════════════════════════════════════════════════

DROP FUNCTION IF EXISTS public.leave_annual_entitlement(integer);
