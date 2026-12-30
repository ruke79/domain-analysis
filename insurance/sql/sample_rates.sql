-- 検証用の値。料率(tariff)はすべて架空
INSERT INTO premium_rule VALUES
  ('DAILY',   'DAILY',   'DAILY',   10),
  ('MONTHLY', 'MONTHLY', 'MONTHLY', 10),
  ('SHORT',   'MONTHLY', 'SHORT',   10);

-- 短期率。会社により異なる。公開記事で値を確認できたのは 7日・15日・1か月・6か月・12か月。
-- 2〜5か月と7〜11か月は未確認の値なので、使う前に約款の付表と照合すること
INSERT INTO short_rate (max_days, max_months, rate) VALUES
  (7,NULL,0.10),(15,NULL,0.15),(NULL,1,0.25),(NULL,2,0.35),(NULL,3,0.45),(NULL,4,0.55),(NULL,5,0.65),
  (NULL,6,0.70),(NULL,7,0.75),(NULL,8,0.80),(NULL,9,0.85),(NULL,10,0.90),(NULL,11,0.95),(NULL,12,1.00);

INSERT INTO tariff VALUES (1, 100000, 0.02), (2, 100000, 0);
INSERT INTO tariff_factor VALUES
  (1,'GRADE','20',0.40),(1,'GRADE','19',0.42),(1,'GRADE','18',0.45),(1,'GRADE','17',0.50),
  (1,'GRADE_ACC','19',0.52),(1,'GRADE_ACC','18',0.55),(1,'GRADE_ACC','17',0.60),(1,'GRADE_ACC','16',0.65),
  (1,'GRADE_ACC','15',0.68),(1,'GRADE_ACC','14',0.70),
  (1,'AGE','0',1.60),(1,'AGE','26',1.00),(1,'AGE','35',0.90),
  (1,'USAGE','LEISURE',1.00),(1,'USAGE','COMMUTE',1.10),(1,'USAGE','BUSINESS',1.25),
  (2,'GRADE','20',1.00),(2,'AGE','26',1.00),(2,'USAGE','LEISURE',1.00);

-- 計上月は先に用意しておく
INSERT INTO closing_period (booking_month)
SELECT m::date FROM generate_series('2026-01-01'::timestamp, '2035-12-01', '1 month') m;
