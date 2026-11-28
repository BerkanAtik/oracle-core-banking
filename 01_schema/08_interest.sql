-- =====================================================================
-- Aşama 6: faiz tahakkuku (accrual) ve dönem sonu faiz ödemesi tabloları
-- BANKDB kullanıcısıyla çalıştırılır.
--
-- Yeniden çalıştırılabilir: var olan tablo atlanır, veri silinmez.
-- (Tahakkuk satırları GL kayıtlarıyla eşleşir; tabloyu düşürmek muhasebeyi
--  bozar. Baştan kurmak gerekirse veri üretici yeniden çalıştırılır.)
--
-- Ürün kuralı (sentetik veriyle uyumlu):
--   * Yalnız vadeli (S) hesaplar faiz alır; vadesizde faiz yok.
--   * Faiz her gün tahakkuk eder, müşteriye 3 ayda bir ödenir:
--     Ocak, Nisan, Temmuz, Ekim'in son günü (üreticideki geçmiş ödemeler gibi).
--   * Günlük faiz = gün sonu bakiyesi x yıllık oran / 100 / 365
--     6 ondalıkla saklanır; yuvarlama yalnız ödemede yapılır.
--
-- Muhasebe:
--   Her gün (tek toplam kayıt): D 780 Faiz Giderleri / C 381 Gider Tahakkukları
--   Dönem sonu (hesap başına) : D 381 brüt / C müşteri net / C 360 stopaj
--   Kuruş farkı (dönem başına): 381 ile 780 arasında tek düzeltme kaydı
-- =====================================================================

SET SERVEROUTPUT ON

DECLARE
    PROCEDURE create_if_missing (p_table IN VARCHAR2, p_ddl IN VARCHAR2) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM user_tables WHERE table_name = p_table;
        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE p_ddl;
            DBMS_OUTPUT.PUT_LINE(LOWER(p_table) || ' oluşturuldu.');
        ELSE
            DBMS_OUTPUT.PUT_LINE(LOWER(p_table) || ' zaten var, atlandı.');
        END IF;
    END;
BEGIN
    -- 1) Faiz tarifesi: ürün + bakiye dilimi + geçerlilik aralığı.
    --    Oran değişince eski satıra valid_to yazılır, yeni satır eklenir;
    --    geçmiş günlerin faizi o gün geçerli oranla hesaplanır.
    create_if_missing('INTEREST_RATE', q'[
        CREATE TABLE interest_rate (
            rate_id           NUMBER(6)     GENERATED ALWAYS AS IDENTITY,
            account_type      CHAR(1)       NOT NULL,
            currency_code     CHAR(3)       NOT NULL,
            min_balance       NUMBER(18,2)  NOT NULL,              -- dilimin alt sınırı (dahil)
            annual_rate       NUMBER(7,4)   NOT NULL,              -- yıllık brüt faiz, yüzde
            withholding_rate  NUMBER(5,2)   NOT NULL,              -- stopaj, yüzde
            day_basis         NUMBER(3)     DEFAULT 365 NOT NULL,  -- TL için yıl 365 gün
            valid_from        DATE          NOT NULL,
            valid_to          DATE,                                -- NULL: hâlâ geçerli (hariç sınır)
            CONSTRAINT interest_rate_pk          PRIMARY KEY (rate_id),
            CONSTRAINT interest_rate_uk          UNIQUE (account_type, currency_code, min_balance, valid_from),
            CONSTRAINT interest_rate_currency_fk FOREIGN KEY (currency_code) REFERENCES currency (currency_code),
            CONSTRAINT interest_rate_type_chk    CHECK (account_type IN ('C', 'S')),
            CONSTRAINT interest_rate_min_chk     CHECK (min_balance >= 0),
            CONSTRAINT interest_rate_rate_chk    CHECK (annual_rate BETWEEN 0 AND 100),
            CONSTRAINT interest_rate_wht_chk     CHECK (withholding_rate BETWEEN 0 AND 100),
            CONSTRAINT interest_rate_basis_chk   CHECK (day_basis IN (360, 365)),
            CONSTRAINT interest_rate_valid_chk   CHECK (valid_to IS NULL OR valid_to > valid_from)
        )]');

    -- 2) Günlük tahakkuk: hesap başına günde bir satır.
    --    PK (accrual_date, account_id): aynı güne iki kez faiz yazılamaz;
    --    yarıda kalan iş tekrar çalışınca çift kayıt oluşmaz.
    --    Aylık interval partition: PK local olabilir (partition anahtarı
    --    PK'nin içinde), ödenmiş eski dönemler ileride sıkıştırılabilir.
    create_if_missing('INTEREST_ACCRUAL', q'[
        CREATE TABLE interest_accrual (
            accrual_date    DATE          NOT NULL,
            account_id      NUMBER(12)    NOT NULL,
            eod_balance     NUMBER(18,2)  NOT NULL,   -- o günün gün sonu bakiyesi
            annual_rate     NUMBER(7,4)   NOT NULL,   -- uygulanan oran (denetim için saklanır)
            accrued_amount  NUMBER(18,6)  NOT NULL,   -- yuvarlanmamış günlük faiz
            CONSTRAINT interest_accrual_pk         PRIMARY KEY (accrual_date, account_id) USING INDEX LOCAL,
            CONSTRAINT interest_accrual_account_fk FOREIGN KEY (account_id) REFERENCES account (account_id),
            CONSTRAINT interest_accrual_amount_chk CHECK (accrued_amount > 0)
        )
        PARTITION BY RANGE (accrual_date) INTERVAL (NUMTOYMINTERVAL(1, 'MONTH'))
        (PARTITION p_initial VALUES LESS THAN (DATE '2024-11-01'))]');

    -- 3) Dönem sonu ödeme iş listesi (work queue).
    --    Ödeme başlarken her hesabın brüt/stopaj/net tutarı bir kez
    --    hesaplanıp buraya yazılır; tutarlar sonradan değişmez. txn_id NULL
    --    olan satır henüz bakiyeye geçmemiştir: iş yarıda kalırsa kaldığı
    --    yer bu kolondan anlaşılır.
    create_if_missing('INTEREST_PAYMENT', q'[
        CREATE TABLE interest_payment (
            period_end        DATE          NOT NULL,
            account_id        NUMBER(12)    NOT NULL,
            period_start      DATE          NOT NULL,
            gross_amount      NUMBER(18,2)  NOT NULL,
            withholding_rate  NUMBER(5,2)   NOT NULL,
            tax_amount        NUMBER(18,2)  NOT NULL,
            net_amount        NUMBER(18,2)  NOT NULL,
            txn_id            NUMBER(14),               -- NULL: henüz ödenmedi
            CONSTRAINT interest_payment_pk         PRIMARY KEY (period_end, account_id),
            CONSTRAINT interest_payment_txn_uk     UNIQUE (txn_id),
            CONSTRAINT interest_payment_account_fk FOREIGN KEY (account_id) REFERENCES account (account_id),
            CONSTRAINT interest_payment_txn_fk     FOREIGN KEY (txn_id)     REFERENCES txn (txn_id),
            CONSTRAINT interest_payment_amount_chk CHECK (gross_amount > 0 AND tax_amount >= 0 AND net_amount > 0
                                                          AND gross_amount = tax_amount + net_amount),
            CONSTRAINT interest_payment_period_chk CHECK (period_start <= period_end)
        )]');

    -- 4) Toplu iş kontrol noktası (checkpoint): iş + gün başına tek satır.
    --    last_key: COMMIT edilmiş son parçanın üst account_id sınırı.
    --    Parça ve checkpoint aynı COMMIT'le kalıcı olur; iş yarıda kesilirse
    --    tekrar çalıştırıldığında last_key + 1'den devam eder.
    create_if_missing('BATCH_RUN', q'[
        CREATE TABLE batch_run (
            batch_name     VARCHAR2(20)   NOT NULL,           -- ACCRUAL, PAYOUT
            business_date  DATE           NOT NULL,
            status         VARCHAR2(10)   NOT NULL,
            last_key       NUMBER(12),
            chunks_done    NUMBER(6)      DEFAULT 0 NOT NULL,
            rows_done      NUMBER(10)     DEFAULT 0 NOT NULL,
            restarts       NUMBER(4)      DEFAULT 0 NOT NULL,  -- kaç kez kaldığı yerden devam etti
            started_at     TIMESTAMP      NOT NULL,           -- ilk başlangıç
            finished_at    TIMESTAMP,
            error_text     VARCHAR2(4000),                    -- son hatanın metni
            CONSTRAINT batch_run_pk         PRIMARY KEY (batch_name, business_date),
            CONSTRAINT batch_run_name_chk   CHECK (batch_name IN ('ACCRUAL', 'PAYOUT')),
            CONSTRAINT batch_run_status_chk CHECK (status IN ('RUNNING', 'OK', 'FAILED'))
        )]');
END;
/

-- 5) Yeni iç hesaplar (Tekdüzen Hesap Planı numaraları; yoksa eklenir)
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code)
SELECT '381', 'Gider Tahakkukları (faiz)', 'L', 'TRY' FROM dual
 WHERE NOT EXISTS (SELECT 1 FROM gl_account WHERE gl_code = '381' AND currency_code = 'TRY');

INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code)
SELECT '360', 'Ödenecek Vergi ve Fonlar (stopaj)', 'L', 'TRY' FROM dual
 WHERE NOT EXISTS (SELECT 1 FROM gl_account WHERE gl_code = '360' AND currency_code = 'TRY');

-- 6) Başlangıç tarifesi (tablo boşsa). Oranlar TEMSİLİDİR, gerçek bir
--    bankanın ya da mevzuatın güncel oranı değildir.
INSERT INTO interest_rate (account_type, currency_code, min_balance, annual_rate, withholding_rate, valid_from)
SELECT 'S', 'TRY', t.min_balance, t.annual_rate, 15, DATE '2000-01-01'
  FROM (SELECT 0 AS min_balance, 30 AS annual_rate FROM dual
        UNION ALL SELECT  50000, 35 FROM dual
        UNION ALL SELECT 250000, 40 FROM dual) t
 WHERE NOT EXISTS (SELECT 1 FROM interest_rate);

COMMIT;

SELECT gl_account_id, gl_code, gl_name, gl_type, balance FROM gl_account WHERE gl_code IN ('360', '381', '780');
SELECT account_type, currency_code, min_balance, annual_rate, withholding_rate, day_basis, valid_from, valid_to
  FROM interest_rate ORDER BY account_type, currency_code, min_balance;
