-- ════════════════════════════════════════════════════════════════════════════
-- headcount_requests 補上簽核鏈自動指派
--
-- 現況：
--   headcount_requests 已有 approval_chain_id 欄位,form_chain_configs 也已存在
--   form_type='headcount' 的設定,但沒有任何 trigger 去解鏈並寫入。
--
-- 症狀：
--   _trg_snapshot_chain_generic 在 chain 為 NULL 時直接 RETURN NEW(不報錯),
--   因此建單會安靜產生一張沒有簽核鏈、無法推進、且前端收不到任何錯誤的孤兒單。
--   本表目前 0 筆,屬潛伏缺陷 —— 第一個開單的人就會踩到。
--
-- 成因：
--   其餘 HR 表單(leave/overtime/trip/correction/expense/loa/transfer/
--   resignation)都有對應的 trg_auto_apply_chain_*,只有本表在 rollout 時漏掉。
--
-- 命名：
--   沿用既有慣例。PostgreSQL 同時機同事件的 trigger 依名稱字母序觸發,
--   trg_auto_* 會排在 trg_z_guard_chain_required 之前,確保日後補上 guard
--   時「先解鏈、後檢查」的順序正確。
--
-- 影響範圍：
--   _auto_apply_hr_form_chain 僅在 NEW.approval_chain_id IS NULL 時動作,
--   既有資料與其他表單流程不受影響。本表現有 0 筆,無資料回填需求。
-- ════════════════════════════════════════════════════════════════════════════

DROP TRIGGER IF EXISTS trg_auto_apply_chain_headcount ON public.headcount_requests;

CREATE TRIGGER trg_auto_apply_chain_headcount
  BEFORE INSERT ON public.headcount_requests
  FOR EACH ROW
  EXECUTE FUNCTION public._auto_apply_hr_form_chain('headcount');
