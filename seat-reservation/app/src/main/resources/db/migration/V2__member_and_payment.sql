-- 会員、予約の持ち主、決済の試行。設計文書の schema.sql(V1)は変えずに、表を足す

CREATE TABLE member (
  member_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  login_id      text NOT NULL UNIQUE,
  password_hash text NOT NULL
);

-- 外に見せる予約番号と持ち主。連番の reservation_id は外に出さない
CREATE TABLE reservation_owner (
  reservation_id bigint PRIMARY KEY REFERENCES reservation,
  public_id      uuid   NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  member_id      bigint NOT NULL REFERENCES member
);

-- 決済の試行。決済会社を呼ぶ前に記録するので、途中でアプリが落ちても後始末できる
--   PENDING    請求の結果がまだ分からない
--   CAPTURED   請求でき、発券した
--   DECLINED   断られた
--   CANCELLING 請求を取り消すと決めた。決済会社にはまだ伝わっていない
--   CANCELLED  取り消した
CREATE TABLE payment_attempt (
  attempt_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),   -- 決済会社に渡す依頼番号を兼ねる
  reservation_id bigint NOT NULL REFERENCES reservation,
  payment_token  text NOT NULL,                                -- 決済会社が発行した番号。カード番号は受け取らない
  amount         numeric(8,0) NOT NULL CHECK (amount > 0),
  status         text NOT NULL CHECK (status IN ('PENDING','CAPTURED','DECLINED','CANCELLING','CANCELLED')),
  created_at     timestamptz NOT NULL,
  tried_at       timestamptz                                   -- 最後に取消を試みた時刻。失敗が続くものを後ろへ回す
);
-- 結果の分からない請求と、済んだ請求は、予約ごとに合わせて1つまで。二重に請求しない
CREATE UNIQUE INDEX one_live_attempt ON payment_attempt (reservation_id) WHERE status IN ('PENDING','CAPTURED');
CREATE INDEX ON payment_attempt (tried_at NULLS FIRST) WHERE status IN ('PENDING','CANCELLING');
