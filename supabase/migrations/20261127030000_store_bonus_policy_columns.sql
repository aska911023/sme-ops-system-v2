-- ════════════════════════════════════════════════════════════════════════════
-- 門市獎金「營運辦法」欄位補回（store_bonus_monthly / store_bonus_employee）
--
-- 背景：
--   這批欄位當初是直接在 Supabase Studio 上線的,從未寫成 migration。
--   因此在以 migration 重建的環境中會整批缺失,而 recalculate_store_bonus 與
--   store_bonus_quarter_summary 兩支函式有引用 mgmt_bonus_pool,欄位不存在時
--   執行會直接 42703 報錯。
--
-- 欄位定義取自前一代正式庫(wineswee's Project)的 information_schema,
-- 型別與預設值逐欄對齊,全部可為 NULL 且帶 DEFAULT,對既有資料列無影響。
--
-- hq_cost_pct 預設 0.07 = 總部費用分攤 7%,沿用原設定。
-- ════════════════════════════════════════════════════════════════════════════

ALTER TABLE public.store_bonus_monthly
  ADD COLUMN IF NOT EXISTS gross_profit      numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS operating_expense numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS net_profit        numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS net_profit_rate   numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS hq_cost_pct       numeric DEFAULT 0.07,
  ADD COLUMN IF NOT EXISTS tax_loss          numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS mgmt_tier_pct     numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS mgmt_bonus_pool   numeric DEFAULT 0,
  ADD COLUMN IF NOT EXISTS team_addition     numeric DEFAULT 0;

ALTER TABLE public.store_bonus_employee
  ADD COLUMN IF NOT EXISTS mgmt_bonus numeric DEFAULT 0;
