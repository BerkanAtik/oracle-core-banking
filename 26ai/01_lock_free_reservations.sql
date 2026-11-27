-- 26ai
-- =====================================================================
-- Lock-Free Reservations: çok sık güncellenen tek satır (sıcak hesap)
--
-- Bankanın kasa / takas hesabı gibi iç hesapları her işlemde güncellenir.
-- Normal kolonda UPDATE satırı commit'e kadar kilitler: aynı anda gelen
-- tüm işlemler bu tek satırda sıraya girer.
-- RESERVABLE kolonda "balance = balance + x" güncellemesi satırı
-- kilitlemez; değişiklik bir rezervasyon günlüğüne yazılır, commit
-- anında uygulanır. CHECK kısıtı rezervasyonlar dahil denetlenir.
--
-- Karşılaştırma için iki tablo: normal ve RESERVABLE. Test:
--   .venv\Scripts\python.exe tests\concurrency\run_hot_account.py
-- =====================================================================

BEGIN
    FOR t IN (SELECT table_name FROM user_tables
               WHERE table_name IN ('HOT_ACCOUNT_NORMAL', 'HOT_ACCOUNT_RESERVABLE'))
    LOOP
        EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' PURGE';
    END LOOP;
END;
/

CREATE TABLE hot_account_normal (
    account_id  NUMBER        NOT NULL,
    balance     NUMBER(18,2)  NOT NULL,
    CONSTRAINT hot_normal_pk      PRIMARY KEY (account_id),
    CONSTRAINT hot_normal_bal_chk CHECK (balance >= 0)
);

CREATE TABLE hot_account_reservable (
    account_id  NUMBER        NOT NULL,
    balance     NUMBER(18,2)  RESERVABLE NOT NULL,      -- 26ai
    CONSTRAINT hot_resv_pk      PRIMARY KEY (account_id),
    CONSTRAINT hot_resv_bal_chk CHECK (balance >= 0)
);

INSERT INTO hot_account_normal     VALUES (1, 1000000);
INSERT INTO hot_account_reservable VALUES (1, 1000000);
COMMIT;

SELECT table_name, column_name, reservable_column
  FROM user_tab_cols
 WHERE table_name LIKE 'HOT_ACCOUNT%' AND column_name = 'BALANCE';
