-- =====================================================================
-- Demo internet şubesi: giriş denemesi sınırı
-- BANKDB ile çalıştırılır. Yeniden çalıştırılabilir (iki tablo da
-- silinip baştan kurulur; kilit durumu ve deneme geçmişi sıfırlanır).
--
-- Neden: internet şubesi girişi 4 haneli bir şifreyle yapılıyor. Deneme
-- sınırı olmazsa 10.000 ihtimal birkaç dakikada denenir. Bankalardaki
-- gibi art arda 3 yanlış şifrede giriş kilitlenir. Kural uygulamada değil
-- veritabanında durur (AUTH_PKG): iki ayrı sunucu, iki paralel istek ya da
-- uygulama yeniden başlatılsa da sayaç tek ve doğru kalır.
--
--   CUSTOMER_LOGIN : müşteri başına güncel durum (sayaç, kilit bitiş zamanı).
--                    Satır ilk giriş denemesinde açılır; 1M müşteri için
--                    boş satır tutulmaz.
--   LOGIN_ATTEMPT  : her denemenin kaydı (başarılı/başarısız/kilitli).
--                    Var olmayan müşteri numaralarıyla yapılan denemeler de
--                    yazılır; bu yüzden CUSTOMER'a FK yok.
-- =====================================================================

BEGIN
    FOR t IN (SELECT table_name FROM user_tables
               WHERE table_name IN ('CUSTOMER_LOGIN', 'LOGIN_ATTEMPT'))
    LOOP
        EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' PURGE';
    END LOOP;
END;
/

CREATE TABLE customer_login (
    customer_id     NUMBER(10)  NOT NULL,
    failed_count    NUMBER(2)   DEFAULT 0 NOT NULL,   -- art arda yanlış şifre sayısı
    locked_until    TIMESTAMP,                        -- doluysa bu ana kadar giriş kapalı
    last_failed_at  TIMESTAMP,
    last_login_at   TIMESTAMP,
    CONSTRAINT customer_login_pk       PRIMARY KEY (customer_id),
    CONSTRAINT customer_login_cust_fk  FOREIGN KEY (customer_id) REFERENCES customer (customer_id),
    CONSTRAINT customer_login_cnt_chk  CHECK (failed_count >= 0)
);

CREATE TABLE login_attempt (
    attempt_id    NUMBER        GENERATED ALWAYS AS IDENTITY,
    customer_no   VARCHAR2(20)  NOT NULL,   -- formda yazılan numara, olduğu gibi
    attempted_at  TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
    client_ip     VARCHAR2(45),             -- IPv6 en fazla 45 karakter
    result        VARCHAR2(6)   NOT NULL,
    CONSTRAINT login_attempt_pk         PRIMARY KEY (attempt_id),
    CONSTRAINT login_attempt_result_chk CHECK (result IN ('OK', 'FAIL', 'LOCKED'))
);

-- "Bu müşteri numarasına son 1 saatte kaç deneme yapıldı?" sorusu için
CREATE INDEX login_attempt_no_ix ON login_attempt (customer_no, attempted_at);

COMMENT ON TABLE customer_login IS 'İnternet şubesi giriş durumu: yanlış şifre sayacı ve kilit';
COMMENT ON TABLE login_attempt  IS 'İnternet şubesi giriş denemeleri (başarılı ve başarısız)';
