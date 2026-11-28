-- =====================================================================
-- INTEREST_PKG: vadeli hesaplarda günlük faiz tahakkuku ve dönem sonu ödemesi
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE: yeniden çalıştırılabilir.
-- Ön koşul: 01_schema/08_interest.sql
--
-- Toplu iş (batch) tasarımı:
--   * Vadeli hesaplar satır sayısına göre (varsayılan 10.000'lik) account_id
--     aralıklarına bölünür. Sabit genişlikte id aralığı kullanılmaz: veride
--     vadeli hesaplar id'lerin son üçte birinde toplandığı için (data skew)
--     parçaların çoğu boş, kalanı çok büyük olurdu. Sınırlar ROW_NUMBER ile
--     tek sorguda bulunur (DBMS_PARALLEL_EXECUTE.CREATE_CHUNKS_BY_SQL fikri).
--   * Her parça: BULK COLLECT ile oku -> FORALL ile yaz -> checkpoint
--     güncelle -> COMMIT. Parça ve checkpoint aynı COMMIT'le kalıcı olur.
--   * Yarıda kesilirse (hata, Ctrl+C, elektrik) tekrar çağırmak yeter:
--     BATCH_RUN.last_key'den devam eder, biten parçalar yeniden yapılmaz.
--     PK (accrual_date, account_id) ikinci bir güvencedir: aynı güne iki kez
--     faiz yazılamaz.
--   * Açık bir cursor'dan okurken arada COMMIT yapılmaz (fetch across commit):
--     uzun işte ORA-01555 "snapshot too old" riskini doğurur. Her parça kendi
--     kısa sorgusunu çalıştırır.
--   * Ödeme adımı checkpoint'e ek olarak iş listesi (INTEREST_PAYMENT) kullanır:
--     tutarlar başta bir kez hesaplanır; txn_id NULL olan satır ödenmemiştir.
--   * Gün sonu bakiyesi = bugünkü bakiye - o günden SONRAKİ hareketler.
--     Gece işi 00:30'da da çalışsa, günler sonradan toplu da işlense aynı
--     sonucu verir.
--
-- Hata kodları -202xx (TRANSFER_PKG -200xx, EOD_PKG -201xx kullanır).
-- =====================================================================

CREATE OR REPLACE PACKAGE interest_pkg AS

    c_err_open_day    CONSTANT PLS_INTEGER := -20201;  -- bugün/gelecek gün işlenemez
    c_err_no_rate     CONSTANT PLS_INTEGER := -20202;  -- hesaba uyan faiz dilimi yok
    c_err_not_period  CONSTANT PLS_INTEGER := -20203;  -- dönem sonu değil
    c_err_accrual_gap CONSTANT PLS_INTEGER := -20204;  -- dönemde tahakkuku eksik gün var
    c_err_test_fail   CONSTANT PLS_INTEGER := -20209;  -- bilerek üretilen hata (fault injection)

    c_chunk_rows CONSTANT PLS_INTEGER := 10000;        -- parça başına hesap sayısı

    -- Ödeme günü mü? (Ocak, Nisan, Temmuz, Ekim'in son günü)
    FUNCTION is_period_end (p_date IN DATE) RETURN BOOLEAN;

    -- p_date'in içinde bulunduğu faiz döneminin ilk günü (son ödeme gününün ertesi)
    FUNCTION period_start (p_date IN DATE) RETURN DATE;

    -- Tek günün tahakkuku. Kendi COMMIT'lerini yapar. Zaten tamamsa hiçbir şey yapmaz.
    -- p_fail_after_chunk: test için; o parça COMMIT edildikten sonra hata fırlatır.
    PROCEDURE accrue_day (p_date             IN DATE,
                          p_chunk_rows       IN PLS_INTEGER DEFAULT c_chunk_rows,
                          p_fail_after_chunk IN PLS_INTEGER DEFAULT NULL);

    -- p_from..p_to (dahil) her günün tahakkuku, sırayla
    PROCEDURE accrue_range (p_from IN DATE, p_to IN DATE);

    -- Dönem sonu faiz ödemesi: brüt tahakkuk -> stopaj kesilir -> net bakiyeye.
    -- p_commit => FALSE: deneme modu. Dönem sonu şartı aranmaz, hiç COMMIT
    -- yapılmaz; çağıran ROLLBACK ile her şeyi geri alır.
    PROCEDURE pay_interest (p_period_end       IN DATE,
                            p_commit           IN BOOLEAN     DEFAULT TRUE,
                            p_chunk_rows       IN PLS_INTEGER DEFAULT c_chunk_rows,
                            p_fail_after_chunk IN PLS_INTEGER DEFAULT NULL);

END interest_pkg;
/

CREATE OR REPLACE PACKAGE BODY interest_pkg AS

    TYPE t_num IS TABLE OF NUMBER INDEX BY PLS_INTEGER;

    -- Bu projede vadeli hesaplar ve faiz GL hesapları yalnız TL
    c_currency CONSTANT CHAR(3) := 'TRY';

    -- ---------------------------------------------------------------
    -- Yardımcılar (pakete özel)
    -- ---------------------------------------------------------------

    FUNCTION gl_id (p_code IN gl_account.gl_code%TYPE) RETURN gl_account.gl_account_id%TYPE IS
        v_id gl_account.gl_account_id%TYPE;
    BEGIN
        SELECT gl_account_id INTO v_id
          FROM gl_account
         WHERE gl_code = p_code AND currency_code = c_currency;
        RETURN v_id;
    END gl_id;

    -- Günün son saniyesi: kayıtlar o günün partition'ına ve gün sonu özetine düşer
    FUNCTION end_of_day (p_day IN DATE) RETURN TIMESTAMP IS
    BEGIN
        RETURN CAST(p_day AS TIMESTAMP) + INTERVAL '0 23:59:59' DAY TO SECOND;
    END end_of_day;

    -- GL bakiyesini kayıt yönüne göre günceller (tests/02_ledger_checks.sql kuralı):
    -- varlık (A) ve gider (E) hesaplarında D artırır, diğerlerinde C artırır
    PROCEDURE move_gl (p_gl_id  IN gl_account.gl_account_id%TYPE,
                       p_dc     IN CHAR,
                       p_amount IN NUMBER) IS
    BEGIN
        UPDATE gl_account
           SET balance = balance
                       + CASE WHEN gl_type IN ('A', 'E')
                              THEN CASE p_dc WHEN 'D' THEN p_amount ELSE -p_amount END
                              ELSE CASE p_dc WHEN 'C' THEN p_amount ELSE -p_amount END
                         END
         WHERE gl_account_id = p_gl_id;
    END move_gl;

    -- Yalnız iç hesaplar arasında iki bacaklı kayıt (günlük tahakkuk, kuruş farkı)
    PROCEDURE post_gl_txn (p_ref       IN txn.txn_ref%TYPE,
                           p_day       IN DATE,
                           p_amount    IN NUMBER,
                           p_debit_gl  IN gl_account.gl_account_id%TYPE,
                           p_credit_gl IN gl_account.gl_account_id%TYPE,
                           p_descr     IN VARCHAR2) IS
        v_txn_id txn.txn_id%TYPE;
        v_ts     TIMESTAMP := end_of_day(p_day);
    BEGIN
        INSERT INTO txn (txn_ref, txn_type, channel, amount, currency_code, description, value_date)
        VALUES (p_ref, 'INTEREST', 'SYSTEM', p_amount, c_currency, p_descr, p_day)
        RETURNING txn_id INTO v_txn_id;

        INSERT INTO ledger_entry (txn_id, gl_account_id, dc_flag, amount, currency_code, entry_at)
        VALUES (v_txn_id, p_debit_gl, 'D', p_amount, c_currency, v_ts);
        INSERT INTO ledger_entry (txn_id, gl_account_id, dc_flag, amount, currency_code, entry_at)
        VALUES (v_txn_id, p_credit_gl, 'C', p_amount, c_currency, v_ts);

        move_gl(p_debit_gl,  'D', p_amount);
        move_gl(p_credit_gl, 'C', p_amount);
    END post_gl_txn;

    -- Checkpoint satırını açar ya da devralır.
    -- Dönüş: 'SKIP' zaten tamam | 'NEW' ilk kez | 'RESUME' yarıda kalmıştı
    FUNCTION start_run (p_batch IN batch_run.batch_name%TYPE, p_day IN DATE) RETURN VARCHAR2 IS
        v_status batch_run.status%TYPE;
    BEGIN
        SELECT status INTO v_status
          FROM batch_run
         WHERE batch_name = p_batch AND business_date = p_day;

        IF v_status = 'OK' THEN
            RETURN 'SKIP';
        END IF;

        -- RUNNING (oturum öldü) ya da FAILED: kaldığı yerden devam.
        -- Son hata metni saklanır; iş bitince de ne olduğu görülebilsin.
        UPDATE batch_run
           SET status = 'RUNNING', restarts = restarts + 1, finished_at = NULL
         WHERE batch_name = p_batch AND business_date = p_day;
        RETURN 'RESUME';
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            -- Aynı anda iki oturum aynı günü başlatırsa ikincisi PK hatası alır
            INSERT INTO batch_run (batch_name, business_date, status, started_at)
            VALUES (p_batch, p_day, 'RUNNING', SYSTIMESTAMP);
            RETURN 'NEW';
    END start_run;

    -- FAILED kaydı ana işlem geri alınsa da kalsın: AUTONOMOUS_TRANSACTION.
    -- Çağıran önce ROLLBACK yapar; yoksa ana işlemin tuttuğu satır kilidi
    -- yüzünden bu işlem kendini bekler (ORA-00060).
    PROCEDURE mark_failed (p_batch IN batch_run.batch_name%TYPE,
                           p_day   IN DATE,
                           p_msg   IN VARCHAR2) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        -- Satır ilk COMMIT'ten önce geri alınmış olabilir: MERGE ile yine de yazılır
        MERGE INTO batch_run br
        USING (SELECT p_batch AS batch_name, p_day AS business_date FROM dual) s
           ON (br.batch_name = s.batch_name AND br.business_date = s.business_date)
         WHEN MATCHED THEN
              UPDATE SET br.status = 'FAILED', br.finished_at = SYSTIMESTAMP, br.error_text = p_msg
         WHEN NOT MATCHED THEN
              INSERT (batch_name, business_date, status, started_at, finished_at, error_text)
              VALUES (s.batch_name, s.business_date, 'FAILED', SYSTIMESTAMP, SYSTIMESTAMP, p_msg);
        COMMIT;
    END mark_failed;

    -- ---------------------------------------------------------------
    -- Dönem hesapları
    -- ---------------------------------------------------------------

    FUNCTION is_period_end (p_date IN DATE) RETURN BOOLEAN IS
        v_day DATE := TRUNC(p_date);
    BEGIN
        RETURN v_day = LAST_DAY(v_day) AND MOD(EXTRACT(MONTH FROM v_day), 3) = 1;
    END is_period_end;

    FUNCTION period_start (p_date IN DATE) RETURN DATE IS
        v_day DATE := TRUNC(p_date);
        v_end DATE;
    BEGIN
        -- Günün çeyreğindeki ödeme ayının (Ocak/Nisan/Temmuz/Ekim) son günü
        v_end := LAST_DAY(ADD_MONTHS(TRUNC(v_day, 'MM'), -MOD(EXTRACT(MONTH FROM v_day) - 1, 3)));
        -- Bu ödeme günü henüz gelmediyse bir önceki ödeme günü
        -- (ADD_MONTHS ay sonunu ay sonuna taşır: 31 Ocak -> 31 Ekim)
        IF v_end >= v_day THEN
            v_end := ADD_MONTHS(v_end, -3);
        END IF;
        RETURN v_end + 1;
    END period_start;

    -- ---------------------------------------------------------------
    -- Günlük tahakkuk
    -- ---------------------------------------------------------------

    PROCEDURE accrue_day (p_date             IN DATE,
                          p_chunk_rows       IN PLS_INTEGER DEFAULT c_chunk_rows,
                          p_fail_after_chunk IN PLS_INTEGER DEFAULT NULL) IS
        v_day     DATE := TRUNC(p_date);
        v_next_ts TIMESTAMP;
        v_started BOOLEAN := FALSE;
        v_lo      NUMBER;
        v_hi      NUMBER;
        v_last    NUMBER;
        v_bounds  t_num;
        v_chunks  PLS_INTEGER;
        v_rows    PLS_INTEGER;      -- SQL içinde koleksiyon.COUNT kullanılamaz
        v_total   NUMBER;
        v_ids     t_num;
        v_bal     t_num;
        v_rate    t_num;
        v_amt     t_num;
    BEGIN
        IF v_day IS NULL OR v_day >= TRUNC(SYSDATE) THEN
            RAISE_APPLICATION_ERROR(c_err_open_day,
                'Gün henüz bitmedi, tahakkuk yapılamaz: ' || TO_CHAR(p_date, 'YYYY-MM-DD'));
        END IF;
        v_next_ts := CAST(v_day + 1 AS TIMESTAMP);

        IF start_run('ACCRUAL', v_day) = 'SKIP' THEN
            DBMS_OUTPUT.PUT_LINE('Tahakkuk ' || TO_CHAR(v_day, 'YYYY-MM-DD') || ': zaten tamam, atlandı.');
            RETURN;
        END IF;
        v_started := TRUE;
        COMMIT;   -- RUNNING kaydı başka oturumdan izlenebilsin

        SELECT NVL(last_key, 0) INTO v_last
          FROM batch_run
         WHERE batch_name = 'ACCRUAL' AND business_date = v_day;

        -- Kalan vadeli hesapların parça üst sınırları (her biri p_chunk_rows hesap)
        SELECT MAX(account_id)
          BULK COLLECT INTO v_bounds
          FROM (SELECT account_id,
                       CEIL(ROW_NUMBER() OVER (ORDER BY account_id) / p_chunk_rows) AS grp
                  FROM account
                 WHERE account_type = 'S'
                   AND account_id   > v_last)
         GROUP BY grp
         ORDER BY grp;

        FOR k IN 1 .. v_bounds.COUNT LOOP
            v_lo   := v_last + 1;
            v_hi   := v_bounds(k);
            v_last := v_hi;

            SELECT b.account_id,
                   b.eod_balance,
                   r.annual_rate,
                   ROUND(b.eod_balance * r.annual_rate / 100 / r.day_basis, 6)
              BULK COLLECT INTO v_ids, v_bal, v_rate, v_amt
              FROM (SELECT a.account_id, a.account_type, a.currency_code,
                           a.balance
                           - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                                    FROM ledger_entry le
                                   WHERE le.account_id = a.account_id
                                     AND le.entry_at  >= v_next_ts), 0) AS eod_balance
                      FROM account a
                     WHERE a.account_id BETWEEN v_lo AND v_hi
                       AND a.account_type = 'S'
                       AND a.opened_at < v_next_ts                                -- o gün açıktı
                       AND (a.closed_at IS NULL OR a.closed_at >= v_next_ts)) b  -- o gün kapanmamıştı
              LEFT JOIN (SELECT account_type, currency_code, min_balance, annual_rate, day_basis,
                                LEAD(min_balance) OVER (PARTITION BY account_type, currency_code
                                                        ORDER BY min_balance) AS next_min
                           FROM interest_rate
                          WHERE valid_from <= v_day
                            AND (valid_to IS NULL OR valid_to > v_day)) r        -- o gün geçerli tarife
                ON  r.account_type  = b.account_type
               AND r.currency_code = b.currency_code
               AND b.eod_balance  >= r.min_balance
               AND (r.next_min IS NULL OR b.eod_balance < r.next_min)
             WHERE b.eod_balance > 0;

            -- LEFT JOIN: tarifesi olmayan hesap sessizce faizsiz kalmasın, iş dursun
            FOR i IN 1 .. v_ids.COUNT LOOP
                IF v_rate(i) IS NULL THEN
                    RAISE_APPLICATION_ERROR(c_err_no_rate,
                        'Faiz dilimi bulunamadı: hesap ' || v_ids(i) || ', gün ' || TO_CHAR(v_day, 'YYYY-MM-DD'));
                END IF;
            END LOOP;

            -- Tek tek INSERT yerine tek çağrıda bütün parça (SQL-PL/SQL geçişi bir kez)
            FORALL i IN 1 .. v_ids.COUNT
                INSERT INTO interest_accrual (accrual_date, account_id, eod_balance, annual_rate, accrued_amount)
                VALUES (v_day, v_ids(i), v_bal(i), v_rate(i), v_amt(i));

            v_rows := v_ids.COUNT;
            UPDATE batch_run
               SET last_key    = v_hi,
                   chunks_done = chunks_done + 1,
                   rows_done   = rows_done + v_rows
             WHERE batch_name = 'ACCRUAL' AND business_date = v_day
            RETURNING chunks_done INTO v_chunks;

            COMMIT;   -- parça + checkpoint birlikte kalıcı

            IF v_chunks = p_fail_after_chunk THEN
                RAISE_APPLICATION_ERROR(c_err_test_fail,
                    'Test: ' || v_chunks || '. parçadan sonra bilerek durduruldu (fault injection).');
            END IF;

        END LOOP;

        -- GL'ye günde tek toplam kayıt. Toplam tablodan yeniden hesaplanır:
        -- iş kaç kez yarıda kalıp devam etmiş olursa olsun doğru tutar.
        -- GL kaydı ve OK durumu aynı COMMIT'te: ya ikisi birden ya hiçbiri.
        SELECT ROUND(NVL(SUM(accrued_amount), 0), 2) INTO v_total
          FROM interest_accrual
         WHERE accrual_date = v_day;

        IF v_total > 0 THEN
            post_gl_txn('ACR-' || TO_CHAR(v_day, 'YYYYMMDD'), v_day, v_total,
                        gl_id('780'), gl_id('381'), 'Günlük faiz tahakkuku (vadeli hesaplar)');
        END IF;

        UPDATE batch_run
           SET status = 'OK', finished_at = SYSTIMESTAMP
         WHERE batch_name = 'ACCRUAL' AND business_date = v_day;
        COMMIT;

        DBMS_OUTPUT.PUT_LINE('Tahakkuk ' || TO_CHAR(v_day, 'YYYY-MM-DD') || ': '
                             || TO_CHAR(v_total, 'FM999G999G999G990D00') || ' TL');
    EXCEPTION
        WHEN OTHERS THEN
            -- Açık gün hatasında henüz bir şey yazılmadı: çağıranın işlemine dokunulmaz
            IF v_started THEN
                DECLARE
                    v_msg VARCHAR2(4000) := SUBSTR(SQLERRM, 1, 4000);  -- ROLLBACK'ten önce alınır
                BEGIN
                    ROLLBACK;
                    mark_failed('ACCRUAL', v_day, v_msg);
                END;
            END IF;
            RAISE;
    END accrue_day;

    PROCEDURE accrue_range (p_from IN DATE, p_to IN DATE) IS
        v_day DATE := TRUNC(p_from);
    BEGIN
        WHILE v_day <= TRUNC(p_to) LOOP
            accrue_day(v_day);
            v_day := v_day + 1;
        END LOOP;
    END accrue_range;

    -- ---------------------------------------------------------------
    -- Dönem sonu ödeme
    -- ---------------------------------------------------------------

    PROCEDURE pay_interest (p_period_end       IN DATE,
                            p_commit           IN BOOLEAN     DEFAULT TRUE,
                            p_chunk_rows       IN PLS_INTEGER DEFAULT c_chunk_rows,
                            p_fail_after_chunk IN PLS_INTEGER DEFAULT NULL) IS
        v_end        DATE := TRUNC(p_period_end);
        v_start      DATE;
        v_ts         TIMESTAMP;
        v_started    BOOLEAN := FALSE;
        v_mode       VARCHAR2(6);
        v_gl_381     gl_account.gl_account_id%TYPE;
        v_gl_360     gl_account.gl_account_id%TYPE;
        v_gl_780     gl_account.gl_account_id%TYPE;
        v_missing    PLS_INTEGER;
        v_lo         NUMBER;
        v_hi         NUMBER;
        v_last       NUMBER;
        v_bounds     t_num;
        v_chunks     PLS_INTEGER;
        v_rows       PLS_INTEGER;   -- SQL içinde koleksiyon.COUNT kullanılamaz
        v_sum_gross  NUMBER;
        v_sum_tax    NUMBER;
        v_accrued_gl NUMBER;
        v_paid_cnt   PLS_INTEGER;
        v_paid       NUMBER;
        v_tax_total  NUMBER;
        v_diff       NUMBER;
        v_acc        t_num;
        v_gross      t_num;
        v_tax        t_num;
        v_net        t_num;
        v_txn        t_num;
    BEGIN
        IF v_end IS NULL OR v_end >= TRUNC(SYSDATE) THEN
            RAISE_APPLICATION_ERROR(c_err_open_day,
                'Gün henüz bitmedi, faiz ödenemez: ' || TO_CHAR(p_period_end, 'YYYY-MM-DD'));
        END IF;
        IF p_commit AND NOT is_period_end(v_end) THEN
            RAISE_APPLICATION_ERROR(c_err_not_period,
                'Dönem sonu değil (Ocak/Nisan/Temmuz/Ekim son günü): ' || TO_CHAR(v_end, 'YYYY-MM-DD')
                || '. Deneme için p_commit => FALSE.');
        END IF;

        v_start  := period_start(v_end);
        v_ts     := end_of_day(v_end);
        v_gl_381 := gl_id('381');
        v_gl_360 := gl_id('360');
        v_gl_780 := gl_id('780');

        -- Dönemin her günü tahakkuk etmiş olmalı: eksik günle eksik faiz ödenmez
        SELECT COUNT(*) INTO v_missing
          FROM (SELECT v_start + LEVEL - 1 AS d FROM dual CONNECT BY LEVEL <= v_end - v_start + 1) days
         WHERE NOT EXISTS (SELECT 1 FROM batch_run br
                            WHERE br.batch_name    = 'ACCRUAL'
                              AND br.business_date = days.d
                              AND br.status        = 'OK');
        IF v_missing > 0 THEN
            RAISE_APPLICATION_ERROR(c_err_accrual_gap,
                TO_CHAR(v_start, 'YYYY-MM-DD') || ' - ' || TO_CHAR(v_end, 'YYYY-MM-DD')
                || ' döneminde tahakkuku tamamlanmamış ' || v_missing || ' gün var.');
        END IF;

        v_mode := start_run('PAYOUT', v_end);
        IF v_mode = 'SKIP' THEN
            DBMS_OUTPUT.PUT_LINE('Faiz ödemesi ' || TO_CHAR(v_end, 'YYYY-MM-DD') || ': zaten tamam, atlandı.');
            RETURN;
        END IF;
        v_started := TRUE;

        IF v_mode = 'NEW' THEN
            -- İş listesi: tutarlar burada bir kez hesaplanır, sonra değişmez.
            -- Brüt = dönemin 6 haneli tahakkukları toplamı, 2 haneye yuvarlanır.
            -- Stopaj oranı bulunamazsa withholding_rate NOT NULL kısıtı işi durdurur.
            -- RESUME'da iş listesi önceki çalışmadan hazırdır.
            INSERT INTO interest_payment
                   (period_end, account_id, period_start, gross_amount, withholding_rate, tax_amount, net_amount)
            SELECT v_end, g.account_id, v_start, g.gross, r.withholding_rate,
                   ROUND(g.gross * r.withholding_rate / 100, 2),
                   g.gross - ROUND(g.gross * r.withholding_rate / 100, 2)
              FROM (SELECT account_id, ROUND(SUM(accrued_amount), 2) AS gross
                      FROM interest_accrual
                     WHERE accrual_date BETWEEN v_start AND v_end
                     GROUP BY account_id) g
              JOIN account a ON a.account_id = g.account_id
              LEFT JOIN interest_rate r
                     ON  r.account_type  = a.account_type
                    AND r.currency_code = a.currency_code
                    AND r.min_balance   = 0
                    AND r.valid_from   <= v_end
                    AND (r.valid_to IS NULL OR r.valid_to > v_end)
             WHERE g.gross > 0
               AND a.status <> 'C';   -- kapanan hesabın faizi kapanışta ödenir (kapsam dışı)
        END IF;
        IF p_commit THEN
            COMMIT;   -- iş listesi + RUNNING birlikte kalıcı
        END IF;

        SELECT NVL(last_key, 0) INTO v_last
          FROM batch_run
         WHERE batch_name = 'PAYOUT' AND business_date = v_end;

        SELECT MAX(account_id)
          BULK COLLECT INTO v_bounds
          FROM (SELECT account_id,
                       CEIL(ROW_NUMBER() OVER (ORDER BY account_id) / p_chunk_rows) AS grp
                  FROM interest_payment
                 WHERE period_end = v_end
                   AND account_id > v_last)
         GROUP BY grp
         ORDER BY grp;

        FOR k IN 1 .. v_bounds.COUNT LOOP
            v_lo   := v_last + 1;
            v_hi   := v_bounds(k);
            v_last := v_hi;

            -- Artan account_id sırası: hesap kilitleri TRANSFER_PKG ile aynı
            -- sırada alınır, gündüz işlemleriyle çakışsa da deadlock olmaz
            SELECT account_id, gross_amount, tax_amount, net_amount
              BULK COLLECT INTO v_acc, v_gross, v_tax, v_net
              FROM interest_payment
             WHERE period_end = v_end
               AND account_id BETWEEN v_lo AND v_hi
               AND txn_id IS NULL
             ORDER BY account_id;

            IF v_acc.COUNT > 0 THEN
                -- txn_ref = idempotency anahtarı: bir hesaba aynı dönem iki kez ödenemez
                FORALL i IN 1 .. v_acc.COUNT
                    INSERT INTO txn (txn_ref, txn_type, channel, amount, currency_code, description, value_date)
                    VALUES ('INT-' || TO_CHAR(v_end, 'YYYYMMDD') || '-' || v_acc(i),
                            'INTEREST', 'SYSTEM', v_gross(i), c_currency,
                            'Vadeli hesap faizi (stopaj kesildi)', v_end)
                    RETURNING txn_id BULK COLLECT INTO v_txn;

                -- Üç bacak: D 381 brüt = C müşteri net + C 360 stopaj
                FORALL i IN 1 .. v_acc.COUNT
                    INSERT INTO ledger_entry (txn_id, gl_account_id, dc_flag, amount, currency_code, entry_at)
                    VALUES (v_txn(i), v_gl_381, 'D', v_gross(i), c_currency, v_ts);

                FORALL i IN 1 .. v_acc.COUNT
                    INSERT INTO ledger_entry (txn_id, account_id, dc_flag, amount, currency_code, entry_at)
                    VALUES (v_txn(i), v_acc(i), 'C', v_net(i), c_currency, v_ts);

                -- Çok küçük faizde stopaj 0 kuruşa yuvarlanabilir: 0 tutarlı satır yazılmaz
                FORALL i IN 1 .. v_acc.COUNT
                    INSERT INTO ledger_entry (txn_id, gl_account_id, dc_flag, amount, currency_code, entry_at)
                    SELECT v_txn(i), v_gl_360, 'C', v_tax(i), c_currency, v_ts
                      FROM dual
                     WHERE v_tax(i) > 0;

                FORALL i IN 1 .. v_acc.COUNT
                    UPDATE account
                       SET balance = balance + v_net(i)
                     WHERE account_id = v_acc(i);

                FORALL i IN 1 .. v_acc.COUNT
                    UPDATE interest_payment
                       SET txn_id = v_txn(i)
                     WHERE period_end = v_end AND account_id = v_acc(i);

                -- GL bakiyeleri parça başına tek güncelleme (satır başına değil):
                -- 150 bin kez aynı GL satırını güncellemek hem yavaş hem kilit noktası olur
                v_sum_gross := 0;
                v_sum_tax   := 0;
                FOR i IN 1 .. v_acc.COUNT LOOP
                    v_sum_gross := v_sum_gross + v_gross(i);
                    v_sum_tax   := v_sum_tax   + v_tax(i);
                END LOOP;
                move_gl(v_gl_381, 'D', v_sum_gross);
                move_gl(v_gl_360, 'C', v_sum_tax);
            END IF;

            v_rows := v_acc.COUNT;
            UPDATE batch_run
               SET last_key    = v_hi,
                   chunks_done = chunks_done + 1,
                   rows_done   = rows_done + v_rows
             WHERE batch_name = 'PAYOUT' AND business_date = v_end
            RETURNING chunks_done INTO v_chunks;

            IF p_commit THEN
                COMMIT;
            END IF;

            IF v_chunks = p_fail_after_chunk THEN
                RAISE_APPLICATION_ERROR(c_err_test_fail,
                    'Test: ' || v_chunks || '. parçadan sonra bilerek durduruldu (fault injection).');
            END IF;

        END LOOP;

        -- Kuruş farkı: GL'ye her gün günün toplamı yuvarlanarak, müşteriye
        -- dönem toplamı hesap hesap yuvarlanarak geçti. Aradaki birkaç kuruş
        -- 381'de asılı kalmasın diye tek düzeltme kaydı atılır.
        SELECT NVL(SUM(amount), 0) INTO v_accrued_gl
          FROM txn
         WHERE txn_ref BETWEEN 'ACR-' || TO_CHAR(v_start, 'YYYYMMDD')
                           AND 'ACR-' || TO_CHAR(v_end,   'YYYYMMDD');

        SELECT COUNT(*), NVL(SUM(gross_amount), 0), NVL(SUM(tax_amount), 0)
          INTO v_paid_cnt, v_paid, v_tax_total
          FROM interest_payment
         WHERE period_end = v_end;

        v_diff := v_accrued_gl - v_paid;
        IF v_diff > 0 THEN        -- tahakkuk fazla kalmış: gider azaltılır
            post_gl_txn('INT-ADJ-' || TO_CHAR(v_end, 'YYYYMMDD'), v_end, v_diff,
                        v_gl_381, v_gl_780, 'Faiz tahakkuku kuruş farkı');
        ELSIF v_diff < 0 THEN     -- tahakkuk eksik kalmış: gider artırılır
            post_gl_txn('INT-ADJ-' || TO_CHAR(v_end, 'YYYYMMDD'), v_end, -v_diff,
                        v_gl_780, v_gl_381, 'Faiz tahakkuku kuruş farkı');
        END IF;

        UPDATE batch_run
           SET status = 'OK', finished_at = SYSTIMESTAMP
         WHERE batch_name = 'PAYOUT' AND business_date = v_end;
        IF p_commit THEN
            COMMIT;
        END IF;

        DBMS_OUTPUT.PUT_LINE('Faiz ödemesi ' || TO_CHAR(v_start, 'YYYY-MM-DD') || ' - '
                             || TO_CHAR(v_end, 'YYYY-MM-DD') || ': ' || v_paid_cnt || ' hesap, brüt '
                             || TO_CHAR(v_paid, 'FM999G999G999G990D00') || ', stopaj '
                             || TO_CHAR(v_tax_total, 'FM999G999G999G990D00') || ', kuruş farkı '
                             || TO_CHAR(v_diff, 'FM999G990D00')
                             || CASE WHEN NOT p_commit THEN ' (DENEME: COMMIT yok)' END);
    EXCEPTION
        WHEN OTHERS THEN
            -- Deneme modunda çağıranın işlemi geri alınmaz: ROLLBACK'i çağıran yapar
            IF p_commit AND v_started THEN
                DECLARE
                    v_msg VARCHAR2(4000) := SUBSTR(SQLERRM, 1, 4000);
                BEGIN
                    ROLLBACK;
                    mark_failed('PAYOUT', v_end, v_msg);
                END;
            END IF;
            RAISE;
    END pay_interest;

END interest_pkg;
/

SHOW ERRORS PACKAGE interest_pkg
SHOW ERRORS PACKAGE BODY interest_pkg
