-- 請假天數(days)改吃實際班表:有排班→數當期實際工作天(對齊 hours 已吃班表的做法);無排班→保留 leave_calc 行事曆值
-- 修正變形工時/排到週末假日者 hours(班表)與 days(行事曆)不一致(如黃為燁 9/08~9/13 5天40h被算成4天)
-- 兩支建單:liff_insert_leave_request + create_leave_request。產假(曆日制)不受影響。

CREATE OR REPLACE FUNCTION public.liff_insert_leave_request(p_line_user_id text, p_payload json)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  emp employees;
  new_id int;
  v_type TEXT;          -- 短名(如 '補休')
  v_code TEXT;
  v_ltname TEXT;
  v_unit TEXT;
  v_step numeric;
  v_step_unit text;
  v_calc json;
  v_days numeric;
  v_hours NUMERIC;
  v_store_hours NUMERIC;
  v_sched_days numeric;
  v_deduct JSON;
BEGIN
  SELECT * INTO emp FROM public._liff_resolve_employee(p_line_user_id);
  IF emp.id IS NULL THEN RAISE EXCEPTION 'employee not found'; END IF;

  v_type := p_payload->>'type';

  -- 反查 code(payload 傳短名)→ 解 step
  SELECT code, name INTO v_code, v_ltname FROM public.leave_types
   WHERE short_name = v_type OR name = v_type OR code = v_type LIMIT 1;

  -- 證明必附:病/喪/婚/產/陪產/產檢/育嬰/公傷病 沒附附件擋下(對齊 web,單一來源 _leave_requires_proof)
  IF public._leave_requires_proof(v_code) AND COALESCE((p_payload->>'attachment_count')::int, 0) = 0 THEN
    RAISE EXCEPTION '%需附上證明（診斷書／相關文件），以免被駁回。請上傳附件後再送出。', COALESCE(v_ltname, v_type);
  END IF;

  -- 性別限制:女性專屬假別(生理假/產假/產檢假/哺乳)男性不可申請(對齊 create_leave_request)
  IF emp.gender = '男' AND EXISTS (
    SELECT 1 FROM public.leave_types lt WHERE lt.code = v_code AND lt.gender = 'female'
  ) THEN
    RAISE EXCEPTION '%僅限女性員工申請', COALESCE(v_ltname, v_type);
  END IF;

  v_unit := CASE WHEN NULLIF(p_payload->>'start_time','') IS NOT NULL THEN 'hour' ELSE 'day' END;
  -- 產假一律整天制:忽略時數,強制整天(前端時數鈕就算按了送來也當整天,不會壞資料)
  IF v_code = 'maternity' THEN v_unit := 'day'; END IF;

  IF v_code IS NOT NULL THEN
    SELECT step, unit INTO v_step, v_step_unit
      FROM public.leave_step_settings WHERE leave_code = v_code AND store_id = emp.store_id LIMIT 1;
    IF v_step IS NULL THEN
      SELECT step, unit INTO v_step, v_step_unit
        FROM public.leave_step_settings WHERE leave_code = v_code AND store_id IS NULL LIMIT 1;
    END IF;
    IF v_step IS NULL THEN
      SELECT min_unit, unit INTO v_step, v_step_unit FROM public.leave_types WHERE code = v_code;
    END IF;
  END IF;
  IF v_step IS NULL THEN
    v_step := 0.5; v_step_unit := CASE WHEN v_unit = 'hour' THEN 'hour' ELSE 'day' END;
  END IF;

  -- ★ 後端算天數/時數(單一來源,忽略 client 送的 days/hours)
  v_calc := public.leave_calc_days_hours(
    v_unit,
    (p_payload->>'start_date')::date,
    COALESCE((p_payload->>'end_date')::date, (p_payload->>'start_date')::date),
    NULLIF(p_payload->>'start_time','')::time,
    NULLIF(p_payload->>'end_time','')::time,
    v_step, v_step_unit
  );
  v_days  := (v_calc->>'days')::numeric;
  v_hours := (v_calc->>'hours')::numeric;

  -- 全天假存的時數改抓班表(變形工時一天≠8h):有排班→各日排定淨工時加總;無排班→名目 v_hours。
  -- ★ 額度檢查一律用名目 v_hours 不動;補休(時數制)改用 v_store_hours 保持檢查+扣帳一致。
  v_store_hours := v_hours;
  IF v_unit = 'day' AND v_code IS DISTINCT FROM 'maternity' THEN
    SELECT SUM(public._scheduled_net_hours(emp.id, g::date)),
           COUNT(*) FILTER (WHERE public._scheduled_net_hours(emp.id, g::date) > 0)
      INTO v_store_hours, v_sched_days
      FROM generate_series((p_payload->>'start_date')::date,
             COALESCE((p_payload->>'end_date')::date, (p_payload->>'start_date')::date), interval '1 day') g;
    v_store_hours := COALESCE(v_store_hours, v_hours);
    -- ★ 天數也吃班表:有排班→數實際工作天(對齊 hours);無排班→保留 leave_calc 行事曆值
    IF COALESCE(v_sched_days,0) > 0 THEN v_days := v_sched_days; END IF;
  END IF;
  -- 產假:days 用「曆日」(含例假,對齊web上限);hours 維持工作日基準(計薪半薪扣款讀 hours=實際工時)
  IF v_code = 'maternity' THEN
    v_days := (COALESCE((p_payload->>'end_date')::date, (p_payload->>'start_date')::date) - (p_payload->>'start_date')::date) + 1;
    v_hours := v_days * 8;   -- 產假曆日制:時數不分假日=曆日×8(對齊天數)
  END IF;

  -- 補休前置 guard(用後端算的 hours;邏輯不變)
  IF v_type = '補休' THEN
    IF v_hours IS NULL OR v_hours <= 0 THEN
      RAISE EXCEPTION 'comp_time hours invalid';
    END IF;
    DECLARE
      v_avail NUMERIC;
    BEGIN
      SELECT COALESCE(SUM(hours - hours_used), 0) INTO v_avail
        FROM comp_time_ledger
       WHERE employee_id = emp.id AND status = 'active' AND expires_at >= CURRENT_DATE;
      IF v_avail < v_store_hours THEN
        RAISE EXCEPTION '補休餘額不足：剩 % 小時，需請 % 小時', v_avail, v_store_hours;
      END IF;
    END;
  END IF;

  -- 特休:餘額改吃 leave_balances(104匯入單一來源;有實際餘額>0才用,含隱含資格;
  --       否則 fallback §38 6個月閘門+曆年額度=改動前原行為)
  IF v_code = 'annual' THEN
    DECLARE
      v_ent json;
      v_is_pt boolean := (emp.salary_type = 'hourly');
      v_today date := (now() AT TIME ZONE 'Asia/Taipei')::date;
      v_year_start date := date_trunc('year', (now() AT TIME ZONE 'Asia/Taipei')::date)::date;
      v_bal_total numeric; v_bal_used numeric; v_bal_ps date; v_bal_ex date;
      v_remain_h numeric; v_pending_h numeric; v_req_h numeric;
      v_used_days numeric; v_used_hours numeric;
    BEGIN
      -- 現在期(週年期含今天)leave_balances
      SELECT total_days, used_days, period_start, expires_at
        INTO v_bal_total, v_bal_used, v_bal_ps, v_bal_ex
        FROM public.leave_balances
       WHERE employee_id = emp.id AND leave_type = 'annual'
         AND (period_start IS NULL OR period_start <= v_today)
         AND (expires_at  IS NULL OR expires_at  >= v_today)
       ORDER BY period_start DESC NULLS LAST
       LIMIT 1;
      v_req_h := COALESCE(v_hours, v_days * 8);
      IF v_bal_total IS NOT NULL AND v_bal_total > 0 THEN
        -- 104 為真相:上限=剩餘;扣本期在飛「待審核」特休(尚未計入 used_days)。不套 §38 閘門。
        v_remain_h := (v_bal_total - COALESCE(v_bal_used,0)) * 8;
        SELECT COALESCE(SUM(COALESCE(hours, days*8)),0) INTO v_pending_h
          FROM public.leave_requests
         WHERE employee_id = emp.id
           AND type IN (v_type, v_code, v_ltname)
           AND status = '待審核'
           AND (v_bal_ps IS NULL OR start_date >= v_bal_ps)
           AND (v_bal_ex IS NULL OR start_date <= v_bal_ex);
        IF v_req_h > (v_remain_h - v_pending_h) + 0.01 THEN
          RAISE EXCEPTION '特休餘額不足：本期剩 %h，待審核 %h，可再請 %h，本次申請 %h',
            round(v_remain_h,1), round(v_pending_h,1),
            round(greatest(0, v_remain_h - v_pending_h),1), round(v_req_h,1);
        END IF;
      ELSE
        -- 無 104 實際餘額 → §38 6個月閘門 + 曆年額度(原行為)
        v_ent := public.leave_annual_entitlement(emp.id);
        IF (v_ent->>'ft_days')::int = 0 AND COALESCE((v_ent->>'pt_hours')::numeric,0) = 0 THEN
          RAISE EXCEPTION '未滿 6 個月年資（目前 % 年），尚無特休資格', v_ent->>'years_worked';
        END IF;
        SELECT COALESCE(SUM(days),0), COALESCE(SUM(COALESCE(hours, days*8)),0)
          INTO v_used_days, v_used_hours
          FROM public.leave_requests
         WHERE employee_id = emp.id
           AND type IN (v_type, v_code, v_ltname)
           AND status NOT IN ('已拒絕','已退回','已取消')
           AND start_date >= v_year_start;
        IF v_is_pt THEN
          IF v_used_hours + v_hours > (v_ent->>'pt_hours')::numeric THEN
            RAISE EXCEPTION '特休餘額不足：年度 %h，已用 %h，不足申請 %h',
              round((v_ent->>'pt_hours')::numeric,1), round(v_used_hours,1), v_hours;
          END IF;
        ELSE
          IF v_used_days + v_days > (v_ent->>'ft_days')::numeric THEN
            RAISE EXCEPTION '特休餘額不足：年度 % 天，已用 % 天，不足申請 % 天',
              (v_ent->>'ft_days')::numeric, v_used_days, v_days;
          END IF;
        END IF;
      END IF;
    END;
  END IF;

  -- ★ 產假:依情形(分娩/流產週數)上限 56/28/7/5(性平法),對齊 web create_leave_request。
  IF v_code = 'maternity' AND v_days > public.maternity_max_days(p_payload->>'maternity_type') THEN
    RAISE EXCEPTION '產假天數超過上限:此情形上限 % 天,本次申請 % 天(請確認分娩/流產情形)',
      public.maternity_max_days(p_payload->>'maternity_type'), round(v_days,1);
  END IF;

  -- ★ 謀職假(§16):限資遣預告期在職者;每星期不超過二日之工作時間(=16h),對齊 web。
  IF v_code = 'job_seeking' THEN
    IF NOT public._employee_job_seeking_eligible(emp.id) THEN
      RAISE EXCEPTION '謀職假限資遣預告期間員工申請';
    END IF;
    IF (SELECT COALESCE(SUM(COALESCE(hours, days*8)),0) FROM public.leave_requests
         WHERE employee_id = emp.id AND type IN ('謀職假','job_seeking')
           AND status NOT IN ('已拒絕','已退回','已駁回','已取消')
           AND date_trunc('week', start_date) = date_trunc('week', (p_payload->>'start_date')::date)
       ) + v_hours > 16 + 0.001 THEN
      RAISE EXCEPTION '謀職假每星期上限二日(16小時):本週(含本次)已超過,請分散到其他週';
    END IF;
  END IF;

  -- ★ 事件/法定假別上限(婚假8/病假30/事假14/家庭照顧假7/生理假12/陪產7/產檢7…):吃 leave_types.max_days,對齊 web。
  --   特休(annual)/補休(comp_time)/產假(maternity 自有情形上限)已各自把關,排除。本年度已用(待審核+已核准)+本次 > 上限 → 當場擋。
  IF v_code IS NOT NULL AND v_code NOT IN ('annual','comp_time','maternity') THEN
    DECLARE
      v_max  numeric;
      v_used numeric;
      v_ystart date := date_trunc('year', (now() AT TIME ZONE 'Asia/Taipei')::date)::date;
    BEGIN
      SELECT max_days INTO v_max FROM public.leave_types WHERE code = v_code;
      IF v_max IS NOT NULL AND v_max > 0 THEN
        -- 用小時比對 + 只認「假別名稱」(對齊 LIFF 餘額顯示):
        --   ① days 欄有髒值(時數假常被寫成 days=時數) → 改吃 hours;
        --   ② 同一張假若同時存成 name('事假') 與 code('personal') 兩列會被 IN 雙算 → 只認 name。
        SELECT COALESCE(SUM(COALESCE(hours, days*8)),0) INTO v_used
          FROM public.leave_requests
         WHERE employee_id = emp.id
           AND type = COALESCE(v_ltname, v_type)
           AND status NOT IN ('已拒絕','已退回','已駁回','已取消')
           AND start_date >= v_ystart;
        IF v_used + v_hours > v_max*8 + 0.001 THEN
          RAISE EXCEPTION '%已使用 % 小時，年度上限 % 小時，剩餘 % 小時，不足申請 % 小時（含待審核）',
            COALESCE(v_ltname, v_type), round(v_used,1), v_max*8,
            round(greatest(0, v_max*8 - v_used),1), round(v_hours,1);
        END IF;
      END IF;
    END;
  END IF;


  -- ★ 結算桶(特休假2025結算/舊人資系統補休結算等,可休可折現):送出當下擋單筆超額。
  --   used_days 已含已核准(trg_settlement_leave_used_sync 維護),再扣同型「待審核/審核中」在飛單。
  IF v_type LIKE '%結算%' THEN
    DECLARE
      v_s_total numeric; v_s_used numeric; v_s_pend numeric; v_s_remain numeric;
    BEGIN
      SELECT total_days, used_days INTO v_s_total, v_s_used
        FROM public.leave_balances
       WHERE employee_id = emp.id AND leave_type = v_type
         AND (period_start IS NULL OR period_start <= (p_payload->>'start_date')::date)
         AND (expires_at   IS NULL OR expires_at   >= (p_payload->>'start_date')::date)
       ORDER BY year DESC LIMIT 1;
      IF v_s_total IS NOT NULL THEN
        SELECT COALESCE(SUM(days),0) INTO v_s_pend
          FROM public.leave_requests
         WHERE employee_id = emp.id AND type = v_type
           AND status NOT IN ('已拒絕','已退回','已駁回','已取消','已核准')
           AND deleted_at IS NULL;
        v_s_remain := v_s_total - COALESCE(v_s_used,0) - COALESCE(v_s_pend,0);
        IF v_days > v_s_remain + 0.001 THEN
          RAISE EXCEPTION '%餘額不足:剩 % 小時,待審核 % 小時,本次申請 % 小時',
            v_type, round(greatest(0,v_s_remain)*8,1), round(COALESCE(v_s_pend,0)*8,1), round(v_days*8,1);
        END IF;
      END IF;
    END;
  END IF;

  INSERT INTO public.leave_requests (
    employee_id, employee, type, start_date, end_date, days, hours,
    start_time, end_time, reason, status, organization_id, maternity_type
  )
  VALUES (
    emp.id, emp.name, v_type,
    (p_payload->>'start_date')::date,
    CASE WHEN v_unit = 'hour' THEN (p_payload->>'start_date')::date
         ELSE COALESCE((p_payload->>'end_date')::date, (p_payload->>'start_date')::date) END,
    v_days, v_store_hours,
    CASE WHEN v_unit = 'hour' THEN NULLIF(p_payload->>'start_time','')::time ELSE NULL END,
    CASE WHEN v_unit = 'hour' THEN NULLIF(p_payload->>'end_time','')::time ELSE NULL END,
    p_payload->>'reason',
    COALESCE(p_payload->>'status', '待審核'),
    emp.organization_id,
    CASE WHEN v_code='maternity' THEN NULLIF(p_payload->>'maternity_type','') ELSE NULL END
  )
  RETURNING id INTO new_id;

  -- 補休:同 txn 扣 ledger(不變)
  IF v_type = '補休' THEN
    v_deduct := public.deduct_comp_time(new_id, emp.id, v_store_hours);
    IF NOT COALESCE((v_deduct->>'ok')::BOOLEAN, false) THEN
      RAISE EXCEPTION '補休扣帳失敗：%', v_deduct;
    END IF;
  END IF;

  RETURN json_build_object('id', new_id);
END $function$;


CREATE OR REPLACE FUNCTION public.create_leave_request(p_employee_id integer, p_type_code text, p_unit text, p_start_date date, p_end_date date, p_start_time time without time zone, p_end_time time without time zone, p_reason text DEFAULT NULL::text, p_attachment_count integer DEFAULT 0, p_maternity_type text DEFAULT NULL::text)
 RETURNS leave_requests
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_emp   public.employees;
  v_lt    public.leave_types;
  v_step  numeric;
  v_step_unit text;
  v_calc  json;
  v_days  numeric;
  v_hours numeric;
  v_is_pt boolean;
  v_store_hours numeric;
  v_sched_days numeric;
  v_ent   json;
  v_extra numeric := 0;
  v_used_days  numeric;
  v_used_hours numeric;
  v_year_start date := date_trunc('year', now())::date;
  v_comp_bal   numeric;
  v_end_date   date;
  v_row  public.leave_requests;
  -- 特休餘額改吃 leave_balances(104)所需
  v_today    date := (now() AT TIME ZONE 'Asia/Taipei')::date;
  v_bal_total numeric; v_bal_used numeric; v_bal_ps date; v_bal_ex date;
  v_remain_h numeric; v_pending_h numeric; v_req_h numeric;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  IF p_employee_id IS NULL OR p_type_code IS NULL OR p_start_date IS NULL THEN
    RAISE EXCEPTION '缺少必填欄位(員工/假別/開始日)';
  END IF;

  SELECT * INTO v_emp FROM public.employees WHERE id = p_employee_id;
  IF v_emp.id IS NULL THEN RAISE EXCEPTION '查無此員工'; END IF;

  SELECT * INTO v_lt FROM public.leave_types WHERE code = p_type_code AND is_active;
  IF v_lt.id IS NULL THEN RAISE EXCEPTION '無效的假別: %', p_type_code; END IF;

  -- 性別限制
  IF v_lt.gender = 'female' AND v_emp.gender = '男' THEN
    RAISE EXCEPTION '%僅限女性員工申請', v_lt.name;
  END IF;

  -- 證明必附:病/喪/婚/產/陪產/產檢/育嬰/公傷病 沒附附件擋下(單一來源 _leave_requires_proof)
  IF public._leave_requires_proof(p_type_code) AND COALESCE(p_attachment_count, 0) = 0 THEN
    RAISE EXCEPTION '%需附上證明（診斷書／相關文件），以免被駁回。請上傳附件後再送出。', v_lt.name;
  END IF;

  -- 解 step(門市覆寫 → 全公司 → 假別預設 min_unit)
  SELECT step, unit INTO v_step, v_step_unit
    FROM public.leave_step_settings
   WHERE leave_code = p_type_code AND store_id = v_emp.store_id
   LIMIT 1;
  IF v_step IS NULL THEN
    SELECT step, unit INTO v_step, v_step_unit
      FROM public.leave_step_settings
     WHERE leave_code = p_type_code AND store_id IS NULL
     LIMIT 1;
  END IF;
  IF v_step IS NULL THEN v_step := v_lt.min_unit; v_step_unit := v_lt.unit; END IF;

  -- 產假一律整天制(法律以日計,含例假曆日):忽略前端送的時數,強制整天(前端已關時數,這是保險)
  IF p_type_code = 'maternity' THEN
    p_unit := 'day'; p_start_time := NULL; p_end_time := NULL;
  END IF;

  -- 算天數/時數(單一來源)
  v_calc  := public.leave_calc_days_hours(p_unit, p_start_date, p_end_date, p_start_time, p_end_time, v_step, v_step_unit);
  v_days  := (v_calc->>'days')::numeric;
  v_hours := (v_calc->>'hours')::numeric;
  -- 產假:days 用「曆日」(含例假/國假,對齊§50上限56/28/7/5);hours 維持工作日基準不動
  --   (計薪§50未滿6月半薪扣款讀 lr.hours,要的是實際工作時數非曆日,故 hours 不改)
  IF p_type_code = 'maternity' THEN
    v_days := (p_end_date - p_start_date) + 1;
    v_hours := v_days * 8;   -- 產假曆日制:時數不分假日=曆日×8(對齊天數;§50半薪扣款也吃此值)
  END IF;
  IF COALESCE(v_days,0) <= 0 AND COALESCE(v_hours,0) <= 0 THEN
    RAISE EXCEPTION '請假時數/天數計算為 0,請檢查日期或時間';
  END IF;

  v_is_pt := (v_emp.salary_type = 'hourly');

  -- 全天假存的時數改抓班表(變形工時一天≠8h):有排班→各日排定淨工時加總;無排班→名目 v_hours。
  -- ★ 額度檢查一律用名目 v_hours 不動(特休按天/8h);補休(時數制)改用 v_store_hours 保持檢查+扣帳一致。
  v_store_hours := v_hours;
  IF p_unit = 'day' AND p_type_code IS DISTINCT FROM 'maternity' THEN
    SELECT SUM(public._scheduled_net_hours(v_emp.id, g::date)),
           COUNT(*) FILTER (WHERE public._scheduled_net_hours(v_emp.id, g::date) > 0)
      INTO v_store_hours, v_sched_days
      FROM generate_series(p_start_date, COALESCE(p_end_date, p_start_date), interval '1 day') g;
    v_store_hours := COALESCE(v_store_hours, v_hours);
    -- ★ 天數也吃班表:有排班→數實際工作天(對齊 hours);無排班→保留 leave_calc 行事曆值
    IF COALESCE(v_sched_days,0) > 0 THEN v_days := v_sched_days; END IF;
  END IF;

  -- 假別加給(extra_days):benefit_policies 目前為空表、欄位結構未定 → 先固定 0(=現況,沒人設加給)。
  -- TODO:等 benefit_policies 真的啟用假別加給時,依其實際欄位接進來(對齊 benefitPolicy.getEffectiveBenefits)。
  v_extra := 0;

  -- 當年度已用(同員工同假別,排除已拒絕/取消)
  SELECT COALESCE(SUM(days),0), COALESCE(SUM(COALESCE(hours, days*8)),0)
    INTO v_used_days, v_used_hours
    FROM public.leave_requests
   WHERE employee_id = v_emp.id
     AND (type = p_type_code OR type = v_lt.short_name OR type = v_lt.name)
     AND status NOT IN ('已拒絕','已退回','已取消')
     AND start_date >= v_year_start;

  -- ── 補休:查餘額 ──
  IF p_type_code = 'comp_time' THEN
    SELECT COALESCE(SUM(hours_remaining),0) INTO v_comp_bal
      FROM public.get_comp_time_balance(v_emp.id);
    IF v_comp_bal < v_store_hours THEN
      RAISE EXCEPTION '補休餘額不足:剩 % 小時,本次要請 % 小時', v_comp_bal, v_store_hours;
    END IF;
  END IF;

  -- ── 特休:餘額改吃 leave_balances(104匯入單一來源;有實際餘額>0才用,含隱含資格;
  --         否則 fallback §38 6個月閘門+曆年額度=改動前原行為) ──
  IF p_type_code = 'annual' THEN
    -- 現在期(週年期含今天)leave_balances
    SELECT total_days, used_days, period_start, expires_at
      INTO v_bal_total, v_bal_used, v_bal_ps, v_bal_ex
      FROM public.leave_balances
     WHERE employee_id = v_emp.id AND leave_type = 'annual'
       AND (period_start IS NULL OR period_start <= v_today)
       AND (expires_at  IS NULL OR expires_at  >= v_today)
     ORDER BY period_start DESC NULLS LAST
     LIMIT 1;
    v_req_h := COALESCE(v_hours, v_days * 8);
    IF v_bal_total IS NOT NULL AND v_bal_total > 0 THEN
      -- 104 為真相:上限=剩餘;扣本期在飛「待審核」特休(尚未計入 used_days)。不套 §38 閘門。
      v_remain_h := (v_bal_total - COALESCE(v_bal_used,0)) * 8;
      SELECT COALESCE(SUM(COALESCE(hours, days*8)),0) INTO v_pending_h
        FROM public.leave_requests
       WHERE employee_id = v_emp.id
         AND (type = p_type_code OR type = v_lt.short_name OR type = v_lt.name)
         AND status = '待審核'
         AND (v_bal_ps IS NULL OR start_date >= v_bal_ps)
         AND (v_bal_ex IS NULL OR start_date <= v_bal_ex);
      IF v_req_h > (v_remain_h - v_pending_h) + 0.01 THEN
        RAISE EXCEPTION '特休餘額不足:本期剩 %h,待審核 %h,可再請 %h,本次申請 %h',
          round(v_remain_h,1), round(v_pending_h,1),
          round(greatest(0, v_remain_h - v_pending_h),1), round(v_req_h,1);
      END IF;
    ELSE
      -- 無 104 實際餘額 → §38 6個月閘門 + 曆年額度(原行為)
      v_ent := public.leave_annual_entitlement(v_emp.id);
      IF (v_ent->>'ft_days')::int = 0 AND COALESCE((v_ent->>'pt_hours')::numeric,0) = 0 THEN
        RAISE EXCEPTION '未滿 6 個月年資(目前 % 年),尚無特休資格', v_ent->>'years_worked';
      END IF;
      IF v_is_pt THEN
        IF v_used_hours + v_hours > (v_ent->>'pt_hours')::numeric THEN
          RAISE EXCEPTION '特休餘額不足:年度 %h,已用 %h,不足申請 %h',
            round((v_ent->>'pt_hours')::numeric,1), round(v_used_hours,1), v_hours;
        END IF;
      ELSE
        IF v_used_days + v_days > ((v_ent->>'ft_days')::numeric + v_extra) THEN
          RAISE EXCEPTION '特休餘額不足:年度 % 天,已用 % 天,不足申請 % 天',
            (v_ent->>'ft_days')::numeric + v_extra, v_used_days, v_days;
        END IF;
      END IF;
    END IF;
  -- ── 謀職假(§16):限資遣預告期在職者;每星期不超過二日之工作時間(=16h) ──
  ELSIF p_type_code = 'job_seeking' THEN
    IF NOT public._employee_job_seeking_eligible(v_emp.id) THEN
      RAISE EXCEPTION '謀職假限資遣預告期間員工申請';
    END IF;
    IF (SELECT COALESCE(SUM(COALESCE(hours, days*8)),0) FROM public.leave_requests
         WHERE employee_id = v_emp.id AND type IN ('謀職假','job_seeking')
           AND status NOT IN ('已拒絕','已退回','已駁回','已取消')
           AND date_trunc('week', start_date) = date_trunc('week', p_start_date)
       ) + v_hours > 16 + 0.001 THEN
      RAISE EXCEPTION '謀職假每星期上限二日(16小時):本週(含本次)已超過,請分散到其他週';
    END IF;
  -- ── 產假:依情形(分娩/流產週數)上限 56/28/7/5(性平法) ──
  ELSIF p_type_code = 'maternity' THEN
    IF v_days > public.maternity_max_days(p_maternity_type) THEN
      RAISE EXCEPTION '產假天數超過上限:此情形上限 % 天,本次申請 % 天(請確認分娩/流產情形)',
        public.maternity_max_days(p_maternity_type), v_days;
    END IF;
  -- ── 其他有 maxDays 上限的假別 ──
  ELSIF v_lt.max_days IS NOT NULL THEN
    IF v_used_days + v_days > (v_lt.max_days + v_extra) THEN
      RAISE EXCEPTION '%已用 % 天,上限 % 天,不足申請 % 天',
        v_lt.name, v_used_days, v_lt.max_days + v_extra, v_days;
    END IF;
  END IF;

  -- ── 日期重疊(同員工,未拒絕/取消的假單)──
  IF EXISTS (
    SELECT 1 FROM public.leave_requests l
     WHERE l.employee_id = v_emp.id
       AND l.status NOT IN ('已拒絕','已駁回','已退回','已取消')
       AND l.deleted_at IS NULL
       AND daterange(l.start_date, COALESCE(l.end_date, l.start_date), '[]')
           && daterange(p_start_date, COALESCE(p_end_date, p_start_date), '[]')
  ) THEN
    RAISE EXCEPTION '日期與已申請的假單重疊';
  END IF;

  -- 時數假收在 start_date(不跨天)
  v_end_date := CASE WHEN p_unit = 'hour' THEN p_start_date ELSE COALESCE(p_end_date, p_start_date) END;

  INSERT INTO public.leave_requests (
    employee, employee_id, type, start_date, end_date,
    start_time, end_time, days, hours, reason, status, organization_id, maternity_type
  ) VALUES (
    v_emp.name, v_emp.id, v_lt.short_name, p_start_date, v_end_date,
    CASE WHEN p_unit='hour' THEN p_start_time ELSE NULL END,
    CASE WHEN p_unit='hour' THEN p_end_time ELSE NULL END,
    v_days, v_store_hours, p_reason, '待審核', v_emp.organization_id,
    CASE WHEN p_type_code='maternity' THEN p_maternity_type ELSE NULL END
  ) RETURNING * INTO v_row;

  RETURN v_row;
END $function$;

