-- =====================================================================
-- Gün sonu (end-of-day) özet tabloları (Oracle 19c uyumlu)
-- BANKDB kullanıcısıyla çalıştırılır.
--
-- Amaç: Aylık şube raporu her seferinde ~10M satırlık ledger_entry'yi
-- account ve branch ile birleştirmesin. Gün kapanınca şube + döviz bazında
-- günün toplamları BRANCH_DAILY_SUMMARY'ye yazılır; rapor özetten okunur.
--
--   * BRANCH_DAILY_SUMMARY : günlük şube/döviz toplamları (IOT)
--   * EOD_RUN_LOG          : her gün kapatma çalışmasının kaydı
--
-- Yeniden çalıştırılabilir: tablo zaten varsa atlanır, veri SİLİNMEZ.
-- Tablolar eod_pkg ile doldurulur (02_plsql/03_eod_pkg.sql).
-- =====================================================================

-- 1) Günlük şube özeti
--    ORGANIZATION INDEX (IOT): satırlar PK sırasıyla (business_date, branch_id,
--    currency_code) bir B-tree içinde tutulur. Rapor tarih aralığı okuduğu için
--    satırlar PK sırasıyla ardışık okunur; ayrı bir tablo bloğu ve ayrı PK
--    index'i yoktur (heap tabloda ikisi de olurdu).
SET SERVEROUTPUT ON

DECLARE
    v_count PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_count
      FROM user_tables
     WHERE table_name = 'BRANCH_DAILY_SUMMARY';

    IF v_count = 0 THEN
        EXECUTE IMMEDIATE '
            CREATE TABLE branch_daily_summary (
                business_date  DATE          NOT NULL,
                branch_id      NUMBER(6)     NOT NULL,
                currency_code  CHAR(3)       NOT NULL,
                credit_total   NUMBER(18,2)  NOT NULL,
                debit_total    NUMBER(18,2)  NOT NULL,
                entry_count    NUMBER(12)    NOT NULL,
                loaded_at      TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
                CONSTRAINT branch_daily_summary_pk PRIMARY KEY (business_date, branch_id, currency_code),
                CONSTRAINT bds_branch_fk   FOREIGN KEY (branch_id)     REFERENCES branch (branch_id),
                CONSTRAINT bds_currency_fk FOREIGN KEY (currency_code) REFERENCES currency (currency_code),
                CONSTRAINT bds_date_chk    CHECK (business_date = TRUNC(business_date))
            ) ORGANIZATION INDEX';
        DBMS_OUTPUT.PUT_LINE('branch_daily_summary oluşturuldu.');
    ELSE
        DBMS_OUTPUT.PUT_LINE('branch_daily_summary zaten var, atlandı.');
    END IF;
END;
/

-- 2) Gün kapatma çalışma kaydı
--    Hata olsa bile kayıt kalsın diye eod_pkg bu tabloya ayrı (autonomous)
--    işlemle yazar.
DECLARE
    v_count PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_count
      FROM user_tables
     WHERE table_name = 'EOD_RUN_LOG';

    IF v_count = 0 THEN
        EXECUTE IMMEDIATE '
            CREATE TABLE eod_run_log (
                run_id         NUMBER         GENERATED ALWAYS AS IDENTITY,
                business_date  DATE           NOT NULL,
                started_at     TIMESTAMP      NOT NULL,
                finished_at    TIMESTAMP,
                status         VARCHAR2(10)   NOT NULL,
                rows_written   NUMBER,
                error_text     VARCHAR2(4000),
                CONSTRAINT eod_run_log_pk         PRIMARY KEY (run_id),
                CONSTRAINT eod_run_log_status_chk CHECK (status IN (''RUNNING'', ''OK'', ''FAILED''))
            )';
        EXECUTE IMMEDIATE 'CREATE INDEX eod_run_log_date_ix ON eod_run_log (business_date)';
        DBMS_OUTPUT.PUT_LINE('eod_run_log oluşturuldu.');
    ELSE
        DBMS_OUTPUT.PUT_LINE('eod_run_log zaten var, atlandı.');
    END IF;
END;
/
