-- 人材派遣(労働者派遣) 期間制限と個別契約  PostgreSQL 16
-- 使い方: createdb staffing && psql -v ON_ERROR_STOP=1 -d staffing -f schema.sql
-- 期間はすべて半開区間の daterange。上端(upper)は「最終日の翌日」
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ① 派遣先 -----------------------------------------------------------
CREATE TABLE client (
  client_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name      text NOT NULL
);
CREATE TABLE workplace (                             -- 事業所
  workplace_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  client_id    bigint NOT NULL REFERENCES client,
  name         text NOT NULL,
  revision     bigint NOT NULL DEFAULT 0             -- 期間制限の判定を直列化する
);
CREATE TABLE org_unit (                              -- 組織単位(課など)
  org_unit_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  workplace_id bigint NOT NULL REFERENCES workplace,
  name         text NOT NULL
);

-- 派遣先から受けた、事業所単位の抵触日の通知。
-- 他社からの受け入れを自社は知りえないので、自社の履歴から計算した日ではなく通知が正になる
CREATE TABLE limit_notice (
  notice_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  workplace_id bigint NOT NULL REFERENCES workplace,
  limit_date   date NOT NULL,                        -- 事業所単位の抵触日
  received_at  timestamptz NOT NULL
);

-- 派遣可能期間の延長のための意見聴取
CREATE TABLE opinion_hearing (
  hearing_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  workplace_id   bigint NOT NULL REFERENCES workplace,
  current_limit  date NOT NULL,                      -- 延長前の抵触日
  new_limit      date NOT NULL,                      -- 延長後の抵触日
  heard_on       date NOT NULL,
  opinion_from   text NOT NULL CHECK (opinion_from IN ('UNION','REPRESENTATIVE')),  -- 過半数労働組合 / 過半数代表者
  objected       boolean NOT NULL,
  explained_on   date,                               -- 異議に対して対応方針を説明した日
  CONSTRAINT hearing_deadline   CHECK (heard_on <= (current_limit - interval '1 month')::date),
  CONSTRAINT extension_max      CHECK (new_limit > current_limit AND new_limit <= (current_limit + interval '3 years')::date),
  CONSTRAINT objection_explained CHECK (explained_on IS NULL OR (objected AND explained_on >= heard_on AND explained_on < current_limit)),
  UNIQUE (workplace_id, current_limit)
);

-- ② 派遣労働者 -------------------------------------------------------
CREATE TABLE worker (
  worker_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name       text NOT NULL,
  birth_date date NOT NULL
);
-- 派遣元との雇用契約
CREATE TABLE employment (
  employment_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  worker_id     bigint NOT NULL REFERENCES worker,
  term          daterange NOT NULL CHECK (NOT isempty(term) AND NOT lower_inf(term)),
  indefinite    boolean NOT NULL,                    -- 無期雇用か
  EXCLUDE USING gist (worker_id WITH =, term WITH &&),
  CHECK (NOT indefinite OR upper_inf(term) OR upper(term) IS NOT NULL)
);

-- ③ 派遣 -------------------------------------------------------------
-- 労働者派遣契約(個別契約)。抵触日の通知は、新規・更新を問わず契約のたびに受ける
CREATE TABLE individual_contract (
  contract_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  contract_no  text NOT NULL UNIQUE,                 -- 契約書の番号。再送しても契約を増やさない
  workplace_id bigint NOT NULL REFERENCES workplace,
  notice_id    bigint NOT NULL UNIQUE REFERENCES limit_notice,
  concluded_at timestamptz NOT NULL
);

-- 契約に基づく、派遣労働者1人の就業
CREATE TABLE assignment (
  assignment_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  worker_id       bigint NOT NULL REFERENCES worker,
  org_unit_id     bigint NOT NULL REFERENCES org_unit,
  contract_id     bigint NOT NULL REFERENCES individual_contract,
  term            daterange NOT NULL CHECK (NOT isempty(term) AND NOT lower_inf(term) AND NOT upper_inf(term)),
  -- 業務による期間制限の例外。人による例外(無期雇用・60歳以上)は雇用と生年月日から判定するので、ここには持たない
  job_exemption   text CHECK (job_exemption IN ('PROJECT','FEW_DAYS','LEAVE_COVER')),
  exemption_basis text,                              -- 根拠(終期、日数、休業者名と休業期間など)
  bill_rate       numeric(7,0) NOT NULL CHECK (bill_rate > 0),   -- 派遣料金(円/時)
  pay_rate        numeric(7,0) NOT NULL CHECK (pay_rate > 0),    -- 賃金(円/時)
  CHECK ((job_exemption IS NULL) = (exemption_basis IS NULL)),
  -- 同じ人を、同じ組織単位へ、重なる期間で二重に派遣しない
  CONSTRAINT assignment_no_overlap EXCLUDE USING gist (worker_id WITH =, org_unit_id WITH =, term WITH &&)
);
CREATE INDEX ON assignment (org_unit_id);

CREATE TABLE work_record (                           -- 就業実績(日ごと)
  assignment_id bigint NOT NULL REFERENCES assignment,
  work_date     date NOT NULL,
  minutes       int  NOT NULL CHECK (minutes BETWEEN 1 AND 1440),
  approved_by   text NOT NULL,                       -- 派遣先の承認者
  PRIMARY KEY (assignment_id, work_date)
);
CREATE FUNCTION check_work_date() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT (SELECT term @> NEW.work_date FROM assignment WHERE assignment_id = NEW.assignment_id) THEN
    RAISE EXCEPTION '派遣期間外の就業: %', NEW.work_date;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER work_date BEFORE INSERT OR UPDATE ON work_record FOR EACH ROW EXECUTE FUNCTION check_work_date();

-- ④ 期間制限 ---------------------------------------------------------
-- 派遣のうち、期間制限の対象になる部分だけを取り出す。
-- 無期雇用の期間と60歳に達した日以後は除く。1件の派遣の途中で例外に変わることもある
CREATE FUNCTION counted_terms(p_assignment assignment) RETURNS datemultirange LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_assignment.job_exemption IS NOT NULL THEN '{}'::datemultirange
    ELSE datemultirange(p_assignment.term)
       - datemultirange(daterange((SELECT (birth_date + interval '60 years')::date FROM worker w WHERE w.worker_id = p_assignment.worker_id), NULL))
       - coalesce((SELECT range_agg(e.term) FROM employment e WHERE e.worker_id = p_assignment.worker_id AND e.indefinite), '{}'::datemultirange)
    END
$$;

-- 空白が3か月以内の期間をひと続きとみなし、起算日と抵触日を求める(gaps and islands)。
-- 終了日の翌日 + 3か月 より後に始まったときだけ、数え直しになる
CREATE FUNCTION limit_streaks(p_terms daterange[])
RETURNS TABLE (started_on date, ends_on date, limit_date date) LANGUAGE sql IMMUTABLE AS $$
  WITH t AS (
    SELECT lower(r) AS s, upper(r) AS e,
           max(upper(r)) OVER (ORDER BY lower(r), upper(r) ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_end
    FROM unnest(p_terms) r
  ), g AS (
    SELECT s, e, count(*) FILTER (WHERE prev_end IS NULL OR s > (prev_end + interval '3 months')::date) OVER (ORDER BY s, e) AS grp FROM t
  )
  SELECT min(s), max(e), (min(s) + interval '3 years')::date FROM g GROUP BY grp ORDER BY 1
$$;

-- 個人単位: 同じ人 × 同じ組織単位。延長はできない
CREATE VIEW personal_limit AS
SELECT a.worker_id, a.org_unit_id, l.started_on, l.ends_on, l.limit_date
FROM (SELECT x.worker_id, x.org_unit_id, array_agg(r) AS terms
      FROM assignment x CROSS JOIN LATERAL unnest(counted_terms(x)) r GROUP BY 1, 2) a,
     LATERAL limit_streaks(a.terms) l;

-- 事業所単位(自社の履歴から計算した参考値)。延長は意見聴取の連なりをたどる
CREATE VIEW workplace_limit_by_own_history AS
WITH RECURSIVE base AS (
  SELECT q.workplace_id, l.started_on, l.ends_on, l.limit_date
  FROM (SELECT o.workplace_id, array_agg(r) AS terms
        FROM assignment x JOIN org_unit o USING (org_unit_id) CROSS JOIN LATERAL unnest(counted_terms(x)) r GROUP BY 1) q,
       LATERAL limit_streaks(q.terms) l
), ext AS (
  SELECT * FROM base
  UNION ALL
  SELECT e.workplace_id, e.started_on, e.ends_on, h.new_limit
  FROM ext e JOIN opinion_hearing h ON h.workplace_id = e.workplace_id AND h.current_limit = e.limit_date
   AND (NOT h.objected OR h.explained_on IS NOT NULL)
)
SELECT workplace_id, started_on, ends_on, max(limit_date) AS limit_date FROM ext GROUP BY 1, 2, 3;

-- 通知と自社の履歴の食い違い。通知の方が遅ければ、延長の裏付け(意見聴取)か誤りかを確認する
CREATE VIEW limit_notice_to_confirm AS
SELECT w.workplace_id, n.limit_date AS noticed, h.limit_date AS by_own_history
FROM workplace w
JOIN LATERAL (SELECT limit_date FROM limit_notice WHERE workplace_id = w.workplace_id ORDER BY notice_id DESC LIMIT 1) n ON true
JOIN LATERAL (SELECT limit_date FROM workplace_limit_by_own_history b WHERE b.workplace_id = w.workplace_id ORDER BY started_on DESC LIMIT 1) h ON true
WHERE n.limit_date > h.limit_date;

-- ⑤ 契約の締結 -------------------------------------------------------
-- 通知を受けてから契約を結ぶ
CREATE FUNCTION conclude_contract(p_contract_no text, p_workplace bigint, p_limit_date date, p_notified_at timestamptz, p_concluded_at timestamptz)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_notice bigint; v_id bigint;
BEGIN
  IF p_notified_at IS NULL OR p_notified_at > p_concluded_at THEN
    RAISE EXCEPTION '契約の前に、抵触日の通知を受けていない';
  END IF;
  -- 同じ事業所の契約を1つずつ処理する。同じ番号の依頼が同時に来ても、後の方は確定した契約を見つける
  UPDATE workplace SET revision = revision + 1 WHERE workplace_id = p_workplace;
  SELECT c.contract_id INTO v_id FROM individual_contract c JOIN limit_notice n USING (notice_id)
   WHERE c.contract_no = p_contract_no AND (c.workplace_id, n.limit_date, n.received_at, c.concluded_at) = (p_workplace, p_limit_date, p_notified_at, p_concluded_at);
  IF FOUND THEN RETURN v_id; END IF;                 -- 再送。番号が同じで内容が違えば、下の一意制約で止まる
  INSERT INTO limit_notice (workplace_id, limit_date, received_at) VALUES (p_workplace, p_limit_date, p_notified_at) RETURNING notice_id INTO v_notice;
  INSERT INTO individual_contract (contract_no, workplace_id, notice_id, concluded_at) VALUES (p_contract_no, p_workplace, v_notice, p_concluded_at) RETURNING contract_id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION assign_worker(
  p_contract bigint, p_worker bigint, p_org_unit bigint, p_term daterange, p_bill numeric, p_pay numeric,
  p_job_exemption text DEFAULT NULL, p_basis text DEFAULT NULL
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
  v_place  bigint;
  v_notice limit_notice;
  v_id     bigint;
  v_last   date;
  v_limit  date;
BEGIN
  SELECT c.workplace_id INTO v_place FROM individual_contract c JOIN org_unit o USING (workplace_id)
   WHERE c.contract_id = p_contract AND o.org_unit_id = p_org_unit;
  IF NOT FOUND THEN RAISE EXCEPTION '契約した事業所の組織単位ではない'; END IF;
  UPDATE workplace SET revision = revision + 1 WHERE workplace_id = v_place;

  SELECT * INTO v_notice FROM limit_notice WHERE workplace_id = v_place ORDER BY notice_id DESC LIMIT 1;
  -- 雇用していない期間には派遣できない
  IF NOT coalesce((SELECT range_agg(term) FROM employment WHERE worker_id = p_worker), '{}'::datemultirange) @> p_term THEN
    RAISE EXCEPTION '雇用契約の期間外';
  END IF;

  INSERT INTO assignment (worker_id, org_unit_id, contract_id, term, job_exemption, exemption_basis, bill_rate, pay_rate)
  VALUES (p_worker, p_org_unit, p_contract, p_term, p_job_exemption, p_basis, p_bill, p_pay)
  RETURNING assignment_id INTO v_id;

  -- 期間制限の対象になる最後の日の翌日。例外だけなら NULL になり、判定は素通りする
  SELECT upper(range_merge(counted_terms(a))) INTO v_last FROM assignment a WHERE assignment_id = v_id;
  IF v_last > v_notice.limit_date THEN
    RAISE EXCEPTION '事業所単位の抵触日 % にかかる', v_notice.limit_date;
  END IF;
  -- 後から過去の派遣を足すと、既にある派遣まで制限にかかることがあるので、全期間を見る
  SELECT limit_date INTO v_limit FROM personal_limit
   WHERE worker_id = p_worker AND org_unit_id = p_org_unit AND ends_on > limit_date LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION '個人単位の抵触日 % にかかる', v_limit; END IF;
  RETURN v_id;
END $$;

-- ⑥ 点検・帳票 -------------------------------------------------------
-- 契約の後で事情が変わり(無期雇用の解消、通知の訂正など)、抵触日にかかるようになった派遣
CREATE VIEW limit_violation AS
SELECT 'PERSONAL' AS kind, a.assignment_id, p.limit_date
FROM personal_limit p JOIN assignment a USING (worker_id, org_unit_id)
WHERE p.ends_on > p.limit_date AND counted_terms(a) && daterange(p.limit_date, p.ends_on)
UNION ALL
SELECT 'WORKPLACE', a.assignment_id, n.limit_date
FROM assignment a JOIN org_unit o USING (org_unit_id)
JOIN LATERAL (SELECT limit_date FROM limit_notice WHERE workplace_id = o.workplace_id ORDER BY notice_id DESC LIMIT 1) n ON true
WHERE counted_terms(a) && daterange(n.limit_date, NULL);

-- 派遣を続けられる最終日 = 二つの抵触日の早い方の前日
CREATE FUNCTION last_workable_day(p_worker bigint, p_org_unit bigint, p_from date) RETURNS date LANGUAGE sql STABLE AS $$
  SELECT least(
    (SELECT n.limit_date FROM limit_notice n JOIN org_unit o USING (workplace_id) WHERE o.org_unit_id = p_org_unit ORDER BY notice_id DESC LIMIT 1),
    coalesce((SELECT limit_date FROM personal_limit WHERE worker_id = p_worker AND org_unit_id = p_org_unit
               AND started_on <= p_from AND p_from <= (ends_on + interval '3 months')::date ORDER BY started_on DESC LIMIT 1),
             (p_from + interval '3 years')::date)) - 1
$$;

-- 月次の請求。端数は1件・1か月ごとに切り捨て(契約で決める事項なので要確認)。割増は扱わない
CREATE VIEW monthly_billing AS
SELECT date_trunc('month', w.work_date)::date AS month, a.assignment_id, sum(w.minutes) AS minutes,
       floor(sum(w.minutes) * a.bill_rate / 60) AS billed, floor(sum(w.minutes) * a.pay_rate / 60) AS paid
FROM work_record w JOIN assignment a USING (assignment_id) GROUP BY 1, 2, a.bill_rate, a.pay_rate;

-- 管理台帳を保存する期限。派遣の終了から3年
CREATE VIEW ledger_retention AS
SELECT assignment_id, upper(term) - 1 AS last_day, (upper(term) + interval '3 years')::date AS disposable_from FROM assignment;
