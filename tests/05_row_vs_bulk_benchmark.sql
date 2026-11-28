-- ============================================================================
-- tests/05_row_vs_bulk_benchmark.sql
-- Satır satır ve toplu yazma farkı: bir günün (2026-11-27) faiz tahakkuku
-- üç yöntemle bench_accrual deneme tablosuna yazılır, süre ve kaynak ölçülür.
-- Gerçek tablolara yazılmaz; yalnız okunur (account, ledger_entry, interest_rate,
-- interest_accrual). Deneme tablosu sonda silinir.
--
-- Yöntemler:
--   0 READ_ONLY     : yalnız okuma (COUNT, SUM); yazmasız taban çizgisi
--   1 ROW_BY_ROW    : FOR döngüsü + tek tek INSERT
--   2 BULK_FORALL   : BULK COLLECT LIMIT 10000 + FORALL INSERT
--   3 INSERT_SELECT : tek INSERT ... SELECT
-- Üç tur, her turda sırayla 0,1,2,3 (cache etkisi eşit dağılsın).
-- Not: 'execute count' ölçümü, istatistik okuyan sorguların kendi çağrısını
-- da (turda birkaç adet) içerir; yöntemler arası fark bundan etkilenmez.
--
-- Çalıştırma (PowerShell, proje kökünden):
--   $env:NLS_LANG='AMERICAN_AMERICA.AL32UTF8'
--   sqlplus -S -L "bankdb/$env:BANKDB_PASSWORD@localhost:1521/FREEPDB1" "@tests/05_row_vs_bulk_benchmark.sql"
-- ============================================================================
SET SERVEROUTPUT ON SIZE UNLIMITED
SET FEEDBACK OFF
SET LINESIZE 200
SET TIMING OFF
SPOOL benchmarks/results/row_vs_bulk.txt

-- 1) Deneme tablosu: varsa düşür (yalnız bu tablo), yeniden yarat
BEGIN
    EXECUTE IMMEDIATE 'DROP TABLE bench_accrual PURGE';
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE != -942 THEN RAISE; END IF;   -- tablo yoksa sorun değil
END;
/

CREATE TABLE bench_accrual (
    accrual_date    DATE          NOT NULL,
    account_id      NUMBER(12)    NOT NULL,
    eod_balance     NUMBER(18,2)  NOT NULL,
    annual_rate     NUMBER(7,4)   NOT NULL,
    accrued_amount  NUMBER(18,6)  NOT NULL,
    CONSTRAINT bench_accrual_pk         PRIMARY KEY (accrual_date, account_id),
    CONSTRAINT bench_accrual_account_fk FOREIGN KEY (account_id) REFERENCES account (account_id),
    CONSTRAINT bench_accrual_amount_chk CHECK (accrued_amount > 0)
);

-- 2) Ölçüm bloğu
DECLARE
    v_day     CONSTANT DATE      := DATE '2026-11-27';
    v_next_ts CONSTANT TIMESTAMP := TIMESTAMP '2026-11-28 00:00:00';
    c_limit   CONSTANT PLS_INTEGER := 10000;
    c_rounds  CONSTANT PLS_INTEGER := 3;

    TYPE t_num_tab IS TABLE OF NUMBER INDEX BY PLS_INTEGER;
    TYPE t_str_tab IS TABLE OF VARCHAR2(20) INDEX BY PLS_INTEGER;

    -- Gerçek tablodaki referans değerler
    v_ref_cnt NUMBER;
    v_ref_sum NUMBER;

    -- Bir çalışmanın ölçümleri
    v_t0     NUMBER;  v_c0 NUMBER;
    v_lr0    NUMBER;  v_redo0 NUMBER;  v_ex0 NUMBER;
    v_lr1    NUMBER;  v_redo1 NUMBER;  v_ex1 NUMBER;
    v_cnt    NUMBER;  v_sum NUMBER;
    v_check  VARCHAR2(40);

    -- Sonuçlar: indeks = yöntem * 10 + tur
    r_ela  t_num_tab;  r_cpu t_num_tab;  r_lr t_num_tab;
    r_redo t_num_tab;  r_ex  t_num_tab;
    v_names t_str_tab;
    v_all_ok BOOLEAN := TRUE;

    -- Oturum istatistiklerini tek sorguda oku
    PROCEDURE snap(p_lr OUT NUMBER, p_redo OUT NUMBER, p_ex OUT NUMBER) IS
    BEGIN
        SELECT NVL(SUM(CASE n.name WHEN 'session logical reads' THEN m.value END), 0),
               NVL(SUM(CASE n.name WHEN 'redo size'             THEN m.value END), 0),
               NVL(SUM(CASE n.name WHEN 'execute count'         THEN m.value END), 0)
          INTO p_lr, p_redo, p_ex
          FROM v$mystat m
          JOIN v$statname n ON n.statistic# = m.statistic#
         WHERE n.name IN ('session logical reads', 'redo size', 'execute count');
    END snap;

    PROCEDURE reset_table IS
    BEGIN
        EXECUTE IMMEDIATE 'TRUNCATE TABLE bench_accrual';
    END reset_table;

    -- 0) Yalnız okuma
    PROCEDURE run_read_only IS
    BEGIN
        SELECT COUNT(*), SUM(accrued)
          INTO v_cnt, v_sum
          FROM (SELECT ROUND(b.eod_balance * r.annual_rate / 100 / r.day_basis, 6) AS accrued
                  FROM (SELECT a.account_id, a.account_type, a.currency_code,
                               a.balance
                               - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                                        FROM ledger_entry le
                                       WHERE le.account_id = a.account_id
                                         AND le.entry_at  >= v_next_ts), 0) AS eod_balance
                          FROM account a
                         WHERE a.account_type = 'S'
                           AND a.opened_at < v_next_ts
                           AND (a.closed_at IS NULL OR a.closed_at >= v_next_ts)) b
                  LEFT JOIN (SELECT account_type, currency_code, min_balance, annual_rate, day_basis,
                                    LEAD(min_balance) OVER (PARTITION BY account_type, currency_code
                                                            ORDER BY min_balance) AS next_min
                               FROM interest_rate
                              WHERE valid_from <= v_day
                                AND (valid_to IS NULL OR valid_to > v_day)) r
                    ON  r.account_type  = b.account_type
                   AND r.currency_code = b.currency_code
                   AND b.eod_balance  >= r.min_balance
                   AND (r.next_min IS NULL OR b.eod_balance < r.next_min)
                 WHERE b.eod_balance > 0);
    END run_read_only;

    -- 1) Satır satır
    PROCEDURE run_row_by_row IS
    BEGIN
        FOR rec IN (SELECT b.account_id,
                         b.eod_balance,
                         r.annual_rate,
                         ROUND(b.eod_balance * r.annual_rate / 100 / r.day_basis, 6) AS accrued
                    FROM (SELECT a.account_id, a.account_type, a.currency_code,
                                 a.balance
                                 - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                                          FROM ledger_entry le
                                         WHERE le.account_id = a.account_id
                                           AND le.entry_at  >= v_next_ts), 0) AS eod_balance
                            FROM account a
                           WHERE a.account_type = 'S'
                             AND a.opened_at < v_next_ts
                             AND (a.closed_at IS NULL OR a.closed_at >= v_next_ts)) b
                    LEFT JOIN (SELECT account_type, currency_code, min_balance, annual_rate, day_basis,
                                      LEAD(min_balance) OVER (PARTITION BY account_type, currency_code
                                                              ORDER BY min_balance) AS next_min
                                 FROM interest_rate
                                WHERE valid_from <= v_day
                                  AND (valid_to IS NULL OR valid_to > v_day)) r
                      ON  r.account_type  = b.account_type
                     AND r.currency_code = b.currency_code
                     AND b.eod_balance  >= r.min_balance
                     AND (r.next_min IS NULL OR b.eod_balance < r.next_min)
                   WHERE b.eod_balance > 0)
        LOOP
            INSERT INTO bench_accrual (accrual_date, account_id, eod_balance, annual_rate, accrued_amount)
            VALUES (v_day, rec.account_id, rec.eod_balance, rec.annual_rate, rec.accrued);
        END LOOP;
        COMMIT;
    END run_row_by_row;

    -- 2) BULK COLLECT + FORALL
    PROCEDURE run_bulk_forall IS
        CURSOR c IS
            SELECT b.account_id,
                   b.eod_balance,
                   r.annual_rate,
                   ROUND(b.eod_balance * r.annual_rate / 100 / r.day_basis, 6) AS accrued
              FROM (SELECT a.account_id, a.account_type, a.currency_code,
                           a.balance
                           - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                                    FROM ledger_entry le
                                   WHERE le.account_id = a.account_id
                                     AND le.entry_at  >= v_next_ts), 0) AS eod_balance
                      FROM account a
                     WHERE a.account_type = 'S'
                       AND a.opened_at < v_next_ts
                       AND (a.closed_at IS NULL OR a.closed_at >= v_next_ts)) b
              LEFT JOIN (SELECT account_type, currency_code, min_balance, annual_rate, day_basis,
                                LEAD(min_balance) OVER (PARTITION BY account_type, currency_code
                                                        ORDER BY min_balance) AS next_min
                           FROM interest_rate
                          WHERE valid_from <= v_day
                            AND (valid_to IS NULL OR valid_to > v_day)) r
                ON  r.account_type  = b.account_type
               AND r.currency_code = b.currency_code
               AND b.eod_balance  >= r.min_balance
               AND (r.next_min IS NULL OR b.eod_balance < r.next_min)
             WHERE b.eod_balance > 0;
        v_ids  t_num_tab;
        v_bal  t_num_tab;
        v_rate t_num_tab;
        v_amt  t_num_tab;
    BEGIN
        OPEN c;
        LOOP
            FETCH c BULK COLLECT INTO v_ids, v_bal, v_rate, v_amt LIMIT c_limit;
            EXIT WHEN v_ids.COUNT = 0;
            FORALL i IN 1 .. v_ids.COUNT
                INSERT INTO bench_accrual (accrual_date, account_id, eod_balance, annual_rate, accrued_amount)
                VALUES (v_day, v_ids(i), v_bal(i), v_rate(i), v_amt(i));
        END LOOP;
        CLOSE c;
        COMMIT;
    END run_bulk_forall;

    -- 3) Tek INSERT ... SELECT (APPEND yok, normal insert)
    PROCEDURE run_insert_select IS
    BEGIN
        INSERT INTO bench_accrual (accrual_date, account_id, eod_balance, annual_rate, accrued_amount)
        SELECT v_day,
               b.account_id,
               b.eod_balance,
               r.annual_rate,
               ROUND(b.eod_balance * r.annual_rate / 100 / r.day_basis, 6)
          FROM (SELECT a.account_id, a.account_type, a.currency_code,
                       a.balance
                       - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                                FROM ledger_entry le
                               WHERE le.account_id = a.account_id
                                 AND le.entry_at  >= v_next_ts), 0) AS eod_balance
                  FROM account a
                 WHERE a.account_type = 'S'
                   AND a.opened_at < v_next_ts
                   AND (a.closed_at IS NULL OR a.closed_at >= v_next_ts)) b
          LEFT JOIN (SELECT account_type, currency_code, min_balance, annual_rate, day_basis,
                            LEAD(min_balance) OVER (PARTITION BY account_type, currency_code
                                                    ORDER BY min_balance) AS next_min
                       FROM interest_rate
                      WHERE valid_from <= v_day
                        AND (valid_to IS NULL OR valid_to > v_day)) r
            ON  r.account_type  = b.account_type
           AND r.currency_code = b.currency_code
           AND b.eod_balance  >= r.min_balance
           AND (r.next_min IS NULL OR b.eod_balance < r.next_min)
         WHERE b.eod_balance > 0;
        COMMIT;
    END run_insert_select;

    -- Üç değerin ortancası
    FUNCTION median3(a NUMBER, b NUMBER, c NUMBER) RETURN NUMBER IS
    BEGIN
        RETURN a + b + c - GREATEST(a, b, c) - LEAST(a, b, c);
    END median3;

    -- Tek çalışma: öncesi/sonrası ölçüm, doğruluk, çıktı satırı
    PROCEDURE measure(p_round PLS_INTEGER, p_method PLS_INTEGER) IS
        v_key PLS_INTEGER := p_method * 10 + p_round;
    BEGIN
        IF p_method > 0 THEN
            reset_table;   -- ölçüme dahil değil
        END IF;

        snap(v_lr0, v_redo0, v_ex0);
        v_t0 := DBMS_UTILITY.GET_TIME;
        v_c0 := DBMS_UTILITY.GET_CPU_TIME;

        CASE p_method
            WHEN 0 THEN run_read_only;
            WHEN 1 THEN run_row_by_row;
            WHEN 2 THEN run_bulk_forall;
            WHEN 3 THEN run_insert_select;
        END CASE;

        r_ela(v_key) := (DBMS_UTILITY.GET_TIME     - v_t0) * 10;
        r_cpu(v_key) := (DBMS_UTILITY.GET_CPU_TIME - v_c0) * 10;
        snap(v_lr1, v_redo1, v_ex1);
        r_lr(v_key)   := v_lr1   - v_lr0;
        r_redo(v_key) := v_redo1 - v_redo0;
        r_ex(v_key)   := v_ex1   - v_ex0;

        -- Doğruluk (ölçüm dışı): yazma yöntemlerinde bench_accrual, okumada okunan değerler
        IF p_method > 0 THEN
            SELECT COUNT(*), ROUND(SUM(accrued_amount), 2)
              INTO v_cnt, v_sum
              FROM bench_accrual;
        ELSE
            v_sum := ROUND(v_sum, 2);
        END IF;
        IF v_cnt = v_ref_cnt AND v_sum = v_ref_sum THEN
            v_check := 'OK (' || v_cnt || ' satir, ' || TO_CHAR(v_sum, 'FM999G999G990D00',
                       'NLS_NUMERIC_CHARACTERS='',.''') || ')';
        ELSE
            v_check := 'HATA (' || v_cnt || ' satir, ' || v_sum || ')';
            v_all_ok := FALSE;
        END IF;

        DBMS_OUTPUT.PUT_LINE(
            RPAD(p_round, 5) || RPAD(v_names(p_method), 15)
            || LPAD(r_ela(v_key), 12) || LPAD(r_cpu(v_key), 10)
            || LPAD(r_lr(v_key), 14)  || LPAD(r_redo(v_key), 14)
            || LPAD(r_ex(v_key), 10)  || '  ' || v_check);
    END measure;

BEGIN
    v_names(0) := 'READ_ONLY';
    v_names(1) := 'ROW_BY_ROW';
    v_names(2) := 'BULK_FORALL';
    v_names(3) := 'INSERT_SELECT';

    -- Gerçek tablodaki referans (yalnız okuma)
    SELECT COUNT(*), ROUND(SUM(accrued_amount), 2)
      INTO v_ref_cnt, v_ref_sum
      FROM interest_accrual
     WHERE accrual_date = v_day;
    DBMS_OUTPUT.PUT_LINE('Referans (interest_accrual, 2026-11-27): '
        || v_ref_cnt || ' satir, toplam ' || v_ref_sum);

    -- Isınma: okuma sorgusunu bir kez çalıştır (ölçüme katılmaz)
    run_read_only;
    DBMS_OUTPUT.PUT_LINE('Isinma tamam: ' || v_cnt || ' satir okundu.');
    DBMS_OUTPUT.PUT_LINE(' ');

    DBMS_OUTPUT.PUT_LINE(RPAD('tur', 5) || RPAD('yontem', 15)
        || LPAD('elapsed_ms', 12) || LPAD('cpu_ms', 10)
        || LPAD('logical_reads', 14) || LPAD('redo_bytes', 14)
        || LPAD('executes', 10) || '  dogruluk');
    DBMS_OUTPUT.PUT_LINE(RPAD('-', 100, '-'));

    FOR t IN 1 .. c_rounds LOOP
        FOR m IN 0 .. 3 LOOP
            measure(t, m);
        END LOOP;
    END LOOP;

    -- Medyan özet
    DBMS_OUTPUT.PUT_LINE(' ');
    DBMS_OUTPUT.PUT_LINE('Ozet: 3 turun medyani');
    DBMS_OUTPUT.PUT_LINE(RPAD('yontem', 20)
        || LPAD('elapsed_ms', 12) || LPAD('cpu_ms', 10)
        || LPAD('logical_reads', 14) || LPAD('redo_bytes', 14)
        || LPAD('executes', 10));
    DBMS_OUTPUT.PUT_LINE(RPAD('-', 80, '-'));
    FOR m IN 0 .. 3 LOOP
        DBMS_OUTPUT.PUT_LINE(
            RPAD(v_names(m), 20)
            || LPAD(median3(r_ela(m*10+1),  r_ela(m*10+2),  r_ela(m*10+3)),  12)
            || LPAD(median3(r_cpu(m*10+1),  r_cpu(m*10+2),  r_cpu(m*10+3)),  10)
            || LPAD(median3(r_lr(m*10+1),   r_lr(m*10+2),   r_lr(m*10+3)),   14)
            || LPAD(median3(r_redo(m*10+1), r_redo(m*10+2), r_redo(m*10+3)), 14)
            || LPAD(median3(r_ex(m*10+1),   r_ex(m*10+2),   r_ex(m*10+3)),   10));
    END LOOP;

    DBMS_OUTPUT.PUT_LINE(' ');
    DBMS_OUTPUT.PUT_LINE('Genel dogruluk: ' || CASE WHEN v_all_ok THEN 'OK' ELSE 'HATA' END);
END;
/

-- 3) Temizlik
DROP TABLE bench_accrual PURGE;

SELECT 'bench_accrual tablo sayisi: ' || COUNT(*) AS kontrol
  FROM user_tables WHERE table_name = 'BENCH_ACCRUAL';
SELECT 'INVALID nesne sayisi: ' || COUNT(*) AS kontrol
  FROM user_objects WHERE status = 'INVALID';

SPOOL OFF
EXIT
