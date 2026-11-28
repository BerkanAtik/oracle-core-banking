-- =====================================================================
-- EOD_BATCH_PKG: gece işinin tek giriş noktası (gün sonu adımlarını sıralar)
-- BANKDB kullanıcısıyla çalıştırılır. Yeniden çalıştırılabilir.
-- Ön koşul: 02_plsql/03_eod_pkg.sql, 02_plsql/04_eod_job_and_backfill.sql (job),
--           02_plsql/07_interest_pkg.sql
--
-- Bir günün adımları:
--   1) Faiz tahakkuku         interest_pkg.accrue_day
--   2) Dönem sonuysa ödeme    interest_pkg.pay_interest
--   3) Gün kapatma (özet)     eod_pkg.close_day
-- Ödeme günün kayıtlarını değiştirdiği için kapatmadan önce yapılır.
--
-- Kaçırılan günler (catch-up): bilgisayar gece kapalıysa job o gün çalışmaz.
-- Eski job yalnız "dün"ü kapattığı için atlanan gün kalıcı olarak eksik
-- kalıyordu; faizde bu, eksik ödeme demektir. run_eod, son kapanan günün
-- ertesinden (ve içinde bulunulan faiz döneminin başından) düne kadar her
-- günü sırayla dener. Adımlar idempotent: tamamlanmış adım hızlıca atlanır.
-- Bir gün hata verirse döngü durur; sonraki günler o gün düzelmeden
-- işlenmez (gün sırası muhasebede önemlidir).
-- =====================================================================

SET SERVEROUTPUT ON

CREATE OR REPLACE PACKAGE eod_batch_pkg AS

    -- p_through (varsayılan: dün) dahil, eksik kalan bütün günleri işler
    PROCEDURE run_eod (p_through IN DATE DEFAULT NULL);

END eod_batch_pkg;
/

CREATE OR REPLACE PACKAGE BODY eod_batch_pkg AS

    FUNCTION day_closed (p_day IN DATE) RETURN BOOLEAN IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt
          FROM eod_run_log
         WHERE business_date = p_day AND status = 'OK';
        RETURN v_cnt > 0;
    END day_closed;

    PROCEDURE run_eod (p_through IN DATE DEFAULT NULL) IS
        v_through    DATE := NVL(TRUNC(p_through), TRUNC(SYSDATE) - 1);
        v_last_close DATE;
        v_day        DATE;
        v_paid       BOOLEAN;
    BEGIN
        SELECT MAX(business_date) INTO v_last_close
          FROM eod_run_log
         WHERE status = 'OK';

        v_day := LEAST(NVL(v_last_close + 1, v_through),
                       interest_pkg.period_start(v_through));

        WHILE v_day <= v_through LOOP
            interest_pkg.accrue_day(v_day);

            v_paid := FALSE;
            IF interest_pkg.is_period_end(v_day) THEN
                interest_pkg.pay_interest(v_day);
                v_paid := TRUE;
            END IF;

            -- Ödeme yapıldıysa özet değişti: gün yeniden kapatılır (close_day idempotent)
            IF v_paid OR NOT day_closed(v_day) THEN
                eod_pkg.close_day(v_day);
            END IF;

            v_day := v_day + 1;
        END LOOP;
    END run_eod;

END eod_batch_pkg;
/

SHOW ERRORS PACKAGE BODY eod_batch_pkg
