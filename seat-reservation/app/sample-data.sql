-- 手元で試すための列車。アプリを一度起動して表を作った後に流す。駅名・列車・料金は架空の例
INSERT INTO station VALUES (1,'東京'),(2,'品川'),(3,'新横浜'),(4,'名古屋'),(5,'京都'),(6,'新大阪');
INSERT INTO train_run (train_name, service_date) VALUES ('見本1号', (now() AT TIME ZONE 'Asia/Tokyo')::date + 7);
INSERT INTO train_stop
SELECT 1, s, s, (service_date + time '10:00') AT TIME ZONE 'Asia/Tokyo' + (ARRAY[0,7,18,100,135,150])[s] * interval '1 min'
FROM train_run, generate_series(1,6) s;
INSERT INTO run_seat SELECT 1, '07-0' || n || 'E', 'ORDINARY' FROM generate_series(1,5) n;
INSERT INTO fare SELECT a, b, 'ORDINARY', '[2020-01-01,)', 1000 + 800 * (b - a) FROM generate_series(1,6) a, generate_series(1,6) b WHERE a < b;
