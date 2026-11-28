-- =====================================================================
-- EOD_PKG: gün sonu (end-of-day) özetini üretme ve mutabakat
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE olduğu için
-- istenildiği kadar yeniden çalıştırılabilir.
-- Ön koşul: 01_schema/05_branch_daily_summary.sql
--
-- Kurallar:
--   * close_day, geçmiş bir günün şube+döviz toplamlarını
--     BRANCH_DAILY_SUMMARY'ye yazar. Bugün ve gelecek gün kapatılamaz
--     (gün henüz bitmedi, yeni kayıt gelebilir).
--   * Idempotent: önce o günün özet satırları silinir, sonra yeniden
--     hesaplanıp yazılır. Aynı gün kaç kez kapatılırsa kapatılsın sonuç aynıdır.
--   * transfer_pkg COMMIT yapmaz, çünkü işlemi çağıran bitirir. Burada ise iş
--     bir toplu iştir (batch) ve çağıran yoktur: her gün kendi COMMIT'ini
--     yapar. Böylece 750 günlük bir doldurmada (backfill) hata olursa biten
--     günler kalır, tek dev işlem geri alınmaz ve undo şişmez.
--   * Log kaydı autonomous transaction ile yazılır: ana işlem geri alınsa da
--     RUNNING/FAILED kaydı kaybolmaz.
-- =====================================================================

CREATE OR REPLACE PACKAGE eod_pkg AS

    -- Çağıranın yakalayabileceği hata kodu
    c_err_open_day CONSTANT PLS_INTEGER := -20101;   -- bugün/gelecek gün kapatılamaz

    -- Tek günü kapatır (özeti yeniden yazar, kendi COMMIT'ini yapar)
    PROCEDURE close_day (p_date IN DATE);

    -- p_from..p_to (dahil) her günü sırayla kapatır; geçmişi doldurmak içindir
    PROCEDURE close_range (p_from IN DATE, p_to IN DATE);

    -- Özet ile canlı hesap arasında farklı olan (şube, döviz) satır sayısı; 0 = mutabık
    FUNCTION reconcile_day (p_date IN DATE) RETURN NUMBER;

END eod_pkg;
/

CREATE OR REPLACE PACKAGE BODY eod_pkg AS

    -- ---------------------------------------------------------------
    -- Log yardımcıları (pakete özel). AUTONOMOUS_TRANSACTION: kendi
    -- işlemlerinde COMMIT yapar, çağıranın işlemini etkilemez.
    -- ---------------------------------------------------------------

    -- RUNNING satırını ekler, run_id döndürür
    FUNCTION log_start (p_day IN DATE) RETURN eod_run_log.run_id%TYPE IS
        PRAGMA AUTONOMOUS_TRANSACTION;
        v_run_id eod_run_log.run_id%TYPE;
    BEGIN
        INSERT INTO eod_run_log (business_date, started_at, status)
        VALUES (p_day, SYSTIMESTAMP, 'RUNNING')
        RETURNING run_id INTO v_run_id;
        COMMIT;
        RETURN v_run_id;
    END log_start;

    -- Hata durumunu yazar (ana işlem ROLLBACK edilmiş olsa da kalır)
    PROCEDURE log_failed (p_run_id IN eod_run_log.run_id%TYPE,
                          p_error  IN VARCHAR2) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        UPDATE eod_run_log
           SET status      = 'FAILED',
               finished_at = SYSTIMESTAMP,
               error_text  = SUBSTR(p_error, 1, 4000)
         WHERE run_id = p_run_id;
        COMMIT;
    END log_failed;

    -- ---------------------------------------------------------------
    -- Tek günün özeti
    -- ---------------------------------------------------------------
    PROCEDURE close_day (p_date IN DATE) IS
        v_day    DATE := TRUNC(p_date);
        v_from   TIMESTAMP;
        v_to     TIMESTAMP;
        v_run_id eod_run_log.run_id%TYPE;
        v_rows   PLS_INTEGER;
    BEGIN
        IF v_day IS NULL OR v_day >= TRUNC(SYSDATE) THEN
            RAISE_APPLICATION_ERROR(c_err_open_day,
                'Gün henüz kapatılamaz (yalnız geçmiş günler): ' || TO_CHAR(p_date, 'YYYY-MM-DD'));
        END IF;

        -- Aralık sınırları TIMESTAMP: entry_at'a fonksiyon uygulanmaz,
        -- partition pruning ve index kullanımı bozulmaz
        v_from := CAST(v_day     AS TIMESTAMP);
        v_to   := CAST(v_day + 1 AS TIMESTAMP);

        v_run_id := log_start(v_day);

        -- Önce o günün eski özeti silinir: tekrar kapatma aynı sonucu verir
        DELETE FROM branch_daily_summary WHERE business_date = v_day;

        -- Yalnız müşteri hesabı satırları (iç hesaplar JOIN'de elenir)
        INSERT INTO branch_daily_summary
               (business_date, branch_id, currency_code, credit_total, debit_total, entry_count)
        SELECT v_day,
               a.branch_id,
               le.currency_code,
               SUM(CASE WHEN le.dc_flag = 'C' THEN le.amount ELSE 0 END),
               SUM(CASE WHEN le.dc_flag = 'D' THEN le.amount ELSE 0 END),
               COUNT(*)
          FROM ledger_entry le
          JOIN account a ON a.account_id = le.account_id
         WHERE le.entry_at >= v_from
           AND le.entry_at <  v_to
         GROUP BY a.branch_id, le.currency_code;
        v_rows := SQL%ROWCOUNT;

        -- Log güncellemesi ana işlemle birlikte commit edilir: özet ve OK birlikte görünür
        UPDATE eod_run_log
           SET status       = 'OK',
               finished_at  = SYSTIMESTAMP,
               rows_written = v_rows
         WHERE run_id = v_run_id;

        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN
            -- SQLERRM, ROLLBACK'ten önce alınır
            DECLARE
                v_msg VARCHAR2(4000) := SUBSTR(SQLERRM, 1, 4000);
            BEGIN
                -- Açık gün hatasında henüz bir şey yazılmadı (v_run_id NULL):
                -- çağıranın işlemine dokunmamak için ROLLBACK yapılmaz
                IF v_run_id IS NOT NULL THEN
                    ROLLBACK;
                    log_failed(v_run_id, v_msg);
                END IF;
            END;
            RAISE;
    END close_day;

    -- ---------------------------------------------------------------
    -- Gün aralığı (backfill)
    -- ---------------------------------------------------------------
    PROCEDURE close_range (p_from IN DATE, p_to IN DATE) IS
        v_day   DATE;
        v_last  DATE;
        v_count PLS_INTEGER := 0;
    BEGIN
        IF p_from IS NULL OR p_to IS NULL THEN
            DBMS_OUTPUT.PUT_LINE('Tarih aralığı boş, kapatılan gün: 0');
            RETURN;
        END IF;

        v_day  := TRUNC(p_from);
        v_last := TRUNC(p_to);

        -- Her gün kendi COMMIT'ini yapar; hata olursa o güne kadarkiler kalır
        WHILE v_day <= v_last LOOP
            close_day(v_day);
            v_count := v_count + 1;
            v_day   := v_day + 1;
        END LOOP;

        DBMS_OUTPUT.PUT_LINE('Kapatılan gün sayısı: ' || v_count);
    END close_range;

    -- ---------------------------------------------------------------
    -- Mutabakat: özet = canlı hesap mı?
    -- İki yönlü karşılaştırma: yalnız canlıda olan, yalnız özette olan
    -- ve değerleri farklı olan satırların hepsi sayılır.
    -- ---------------------------------------------------------------
    FUNCTION reconcile_day (p_date IN DATE) RETURN NUMBER IS
        v_day  DATE := TRUNC(p_date);
        v_from TIMESTAMP := CAST(TRUNC(p_date)     AS TIMESTAMP);
        v_to   TIMESTAMP := CAST(TRUNC(p_date) + 1 AS TIMESTAMP);
        v_diff NUMBER;
    BEGIN
        SELECT COUNT(*)
          INTO v_diff
          FROM (SELECT a.branch_id,
                       le.currency_code,
                       SUM(CASE WHEN le.dc_flag = 'C' THEN le.amount ELSE 0 END) AS credit_total,
                       SUM(CASE WHEN le.dc_flag = 'D' THEN le.amount ELSE 0 END) AS debit_total,
                       COUNT(*) AS entry_count
                  FROM ledger_entry le
                  JOIN account a ON a.account_id = le.account_id
                 WHERE le.entry_at >= v_from
                   AND le.entry_at <  v_to
                 GROUP BY a.branch_id, le.currency_code) live
          FULL OUTER JOIN
               (SELECT branch_id, currency_code, credit_total, debit_total, entry_count
                  FROM branch_daily_summary
                 WHERE business_date = v_day) summ
            ON live.branch_id = summ.branch_id
           AND live.currency_code = summ.currency_code
         WHERE live.branch_id IS NULL
            OR summ.branch_id IS NULL
            OR live.credit_total <> summ.credit_total
            OR live.debit_total  <> summ.debit_total
            OR live.entry_count  <> summ.entry_count;

        RETURN v_diff;
    END reconcile_day;

END eod_pkg;
/

SHOW ERRORS PACKAGE eod_pkg
SHOW ERRORS PACKAGE BODY eod_pkg
