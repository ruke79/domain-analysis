-- 見本のデータ。demo で起動するたびに流すので、何度流しても同じになるように書く。駅名・列車・料金は架空の例
INSERT INTO station VALUES (1,'東京'),(2,'品川'),(3,'新横浜'),(4,'名古屋'),(5,'京都'),(6,'新大阪') ON CONFLICT DO NOTHING;
INSERT INTO fare SELECT a, b, 'ORDINARY', '[2020-01-01,)', 1000 + 800 * (b - a) FROM generate_series(1,6) a, generate_series(1,6) b
WHERE a < b AND NOT EXISTS (SELECT FROM fare);
-- 7日後の列車。日が変わってから起動し直すと、新しい日の列車が増える
WITH run AS (
  INSERT INTO train_run (train_name, service_date) VALUES ('見本1号', (now() AT TIME ZONE 'Asia/Tokyo')::date + 7)
  ON CONFLICT DO NOTHING RETURNING run_id, service_date
), stops AS (
  INSERT INTO train_stop
  SELECT run_id, s, s, (service_date + time '10:00') AT TIME ZONE 'Asia/Tokyo' + (ARRAY[0,7,18,100,135,150])[s] * interval '1 min'
  FROM run, generate_series(1,6) s
)
INSERT INTO run_seat SELECT run_id, '07-0' || n || 'E', 'ORDINARY' FROM run, generate_series(1,5) n;
-- 見本の会員。パスワードはどちらも demo-password
INSERT INTO member (login_id, password_hash) VALUES ('taro', '$2a$10$kmaPCG.Q.5tYPPr1GQxxheJcV4Ydhif05lWFlIYiIdMNri0b6lNfC'), ('hanako', '$2a$10$kmaPCG.Q.5tYPPr1GQxxheJcV4Ydhif05lWFlIYiIdMNri0b6lNfC') ON CONFLICT DO NOTHING;
