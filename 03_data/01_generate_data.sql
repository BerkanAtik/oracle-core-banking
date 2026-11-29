-- =====================================================================
-- Sentetik veri üretici
--   EXEC generate_data;                 -- 1M müşteri, ~1,5M hesap, ~10M işlem
--   EXEC generate_data(10000);          -- küçük deneme
--
-- * Müşteri, hesap, işlem ve muhasebe tablolarını boşaltıp baştan doldurur.
-- * Aynı parametreyle her çalıştırmada aynı veri çıkar: rastgelelik
--   DBMS_RANDOM değil ORA_HASH ile üretilir (ölçümler karşılaştırılabilsin).
-- * Kimlik no TCKN algoritmasına, IBAN mod-97 kontrolüne uygundur ama
--   hepsi sahtedir; e-postalar example.com, banka kodu 99999.
-- * Bakiyeler hiçbir anda eksiye düşmez: maaşlı hesaplarda ay içindeki
--   çıkışlar aynı ayın maaşından küçüktür; diğer hesaplarda toplam çıkış
--   açılış yatırımını geçmez.
-- =====================================================================

CREATE OR REPLACE PROCEDURE generate_data (
    p_customers IN PLS_INTEGER DEFAULT 1000000,
    p_months    IN PLS_INTEGER DEFAULT 24
) IS
    v_start_month DATE      := ADD_MONTHS(TRUNC(SYSDATE, 'MM'), -p_months);
    v_month       DATE;
    v_t0          TIMESTAMP := SYSTIMESTAMP;
    v_step        TIMESTAMP := SYSTIMESTAMP;
    v_txn_base    NUMBER    := 0;
    v_branch_cnt  PLS_INTEGER;
    v_fn_cnt      PLS_INTEGER;
    v_ln_cnt      PLS_INTEGER;
    v_dep_months  PLS_INTEGER := LEAST(12, p_months);   -- açılış yatırımı ilk yıl içinde

    v_cash_try  NUMBER;  v_cash_usd NUMBER;  v_cash_eur NUMBER;
    v_eft       NUMBER;  v_card     NUMBER;  v_bill     NUMBER;
    v_fee       NUMBER;  v_interest NUMBER;

    first_names CONSTANT sys.odcivarchar2list := sys.odcivarchar2list(
        'Ahmet', 'Mehmet', 'Mustafa', 'Ali', 'Hüseyin', 'Hasan', 'İbrahim', 'Murat', 'Emre', 'Burak',
        'Can', 'Kerem', 'Yusuf', 'Ömer', 'Furkan', 'Serkan', 'Okan', 'Tolga', 'Barış', 'Cem',
        'Ayşe', 'Fatma', 'Emine', 'Hatice', 'Zeynep', 'Elif', 'Merve', 'Esra', 'Büşra', 'Selin',
        'Derya', 'Gamze', 'Ebru', 'Özlem', 'Seda', 'Pınar', 'Gizem', 'Tuğba', 'Deniz', 'İrem');
    last_names CONSTANT sys.odcivarchar2list := sys.odcivarchar2list(
        'Yılmaz', 'Kaya', 'Demir', 'Şahin', 'Çelik', 'Yıldız', 'Yıldırım', 'Öztürk', 'Aydın', 'Özdemir',
        'Arslan', 'Doğan', 'Kılıç', 'Aslan', 'Çetin', 'Kara', 'Koç', 'Kurt', 'Özkan', 'Şimşek',
        'Polat', 'Korkmaz', 'Erdoğan', 'Güneş', 'Aksoy', 'Tekin', 'Ateş', 'Bulut', 'Keskin', 'Uçar');
    cities CONSTANT sys.odcivarchar2list := sys.odcivarchar2list(
        'İzmir', 'Bursa', 'Antalya', 'Adana', 'Konya', 'Gaziantep', 'Kayseri', 'Eskişehir', 'Samsun',
        'Trabzon', 'Diyarbakır', 'Erzurum', 'Mersin', 'Kocaeli', 'Denizli', 'Malatya', 'Sakarya',
        'Manisa', 'Aydın', 'Tekirdağ', 'Balıkesir', 'Muğla', 'Van', 'Hatay', 'Sivas', 'Edirne', 'Ankara');

    -- Bir adımın süresini yazar
    PROCEDURE log_step (p_msg IN VARCHAR2) IS
        v_now TIMESTAMP := SYSTIMESTAMP;
        FUNCTION secs (p_from TIMESTAMP) RETURN NUMBER IS
            d INTERVAL DAY TO SECOND := v_now - p_from;
        BEGIN
            RETURN EXTRACT(DAY FROM d) * 86400 + EXTRACT(HOUR FROM d) * 3600
                 + EXTRACT(MINUTE FROM d) * 60 + EXTRACT(SECOND FROM d);
        END;
    BEGIN
        DBMS_OUTPUT.PUT_LINE(RPAD(p_msg, 48, '.') || LPAD(TO_CHAR(secs(v_step), 'FM99990.0'), 8)
                             || ' sn  (toplam ' || TO_CHAR(secs(v_t0), 'FM99990') || ' sn)');
        v_step := v_now;
    END log_step;

    FUNCTION gl_id (p_code IN VARCHAR2, p_currency IN VARCHAR2) RETURN NUMBER IS
        v_id NUMBER;
    BEGIN
        SELECT gl_account_id INTO v_id
          FROM gl_account
         WHERE gl_code = p_code AND currency_code = p_currency;
        RETURN v_id;
    END gl_id;

    -- Toplu yüklemede FK'ler kapatılır: açık FK varken Oracle direct-path
    -- insert'i sessizce normal insert'e çevirir. Sonda ENABLE tüm satırları
    -- yeniden doğrular.
    PROCEDURE set_foreign_keys (p_action IN VARCHAR2) IS
    BEGIN
        FOR c IN (SELECT table_name, constraint_name
                    FROM user_constraints
                   WHERE constraint_type = 'R'
                     AND table_name IN ('CUSTOMER', 'ACCOUNT', 'TXN', 'LEDGER_ENTRY',
                                      'INTEREST_ACCRUAL', 'INTEREST_PAYMENT',
                                      'AML_ALERT', 'AML_SCENARIO', 'CLEARING_DIFF', 'CUSTOMER_LOGIN'))
        LOOP
            EXECUTE IMMEDIATE 'ALTER TABLE ' || c.table_name || ' ' || p_action
                           || ' CONSTRAINT ' || c.constraint_name;
        END LOOP;
    END set_foreign_keys;

    -- Aşama 5'teki denetim tetikleyicileri de kapatılır: açık tetikleyici
    -- direct-path insert'i engeller ve milyonlarca denetim satırı yazar.
    -- Toplu yükleme denetim kaydına değil, iş kaydına (bu betik) dayanır.
    PROCEDURE set_triggers (p_action IN VARCHAR2) IS
    BEGIN
        FOR t IN (SELECT DISTINCT table_name FROM user_triggers
                   WHERE table_name IN ('CUSTOMER', 'ACCOUNT'))
        LOOP
            EXECUTE IMMEDIATE 'ALTER TABLE ' || t.table_name || ' ' || p_action || ' ALL TRIGGERS';
        END LOOP;
    END set_triggers;

    -- Yükleme sırasında id'leri biz veririz (BY DEFAULT); sonra ALWAYS'e
    -- döner ve sayaç en büyük id'nin üstüne taşınır (START WITH LIMIT VALUE).
    PROCEDURE set_identity (p_mode IN VARCHAR2) IS
        TYPE t_list IS TABLE OF VARCHAR2(60);
        v_cols t_list := t_list('CUSTOMER.CUSTOMER_ID', 'ACCOUNT.ACCOUNT_ID',
                                'TXN.TXN_ID', 'LEDGER_ENTRY.ENTRY_ID');
    BEGIN
        FOR i IN 1 .. v_cols.COUNT LOOP
            EXECUTE IMMEDIATE 'ALTER TABLE ' || SUBSTR(v_cols(i), 1, INSTR(v_cols(i), '.') - 1)
                || ' MODIFY (' || SUBSTR(v_cols(i), INSTR(v_cols(i), '.') + 1)
                || ' GENERATED ' || p_mode || ' AS IDENTITY'
                || CASE WHEN p_mode = 'ALWAYS' THEN ' (START WITH LIMIT VALUE)' END || ')';
        END LOOP;
    END set_identity;

BEGIN
    DBMS_OUTPUT.PUT_LINE('Müşteri: ' || p_customers || ', ay: ' || p_months
                         || ', başlangıç: ' || TO_CHAR(v_start_month, 'YYYY-MM'));

    v_cash_try := gl_id('100', 'TRY');  v_cash_usd := gl_id('100', 'USD');
    v_cash_eur := gl_id('100', 'EUR');  v_eft      := gl_id('102', 'TRY');
    v_card     := gl_id('336', 'TRY');  v_bill     := gl_id('337', 'TRY');
    v_fee      := gl_id('640', 'TRY');  v_interest := gl_id('780', 'TRY');

    -- 1) Temizlik
    set_foreign_keys('DISABLE');
    set_triggers('DISABLE');
    -- Veriden türetilen tablolar (Aşama 4 gün sonu, Aşama 6 faiz ve kart takas
    -- farkları, Aşama 7 AML senaryo/alarm, internet şubesi giriş durumu): veri
    -- baştan üretilince eskileri anlamsızdır ve eski müşteri/hesap/işlem
    -- id'lerini gösterir. İlk kurulumda bu tablolar henüz yoksa döngü boş geçer.
    FOR t IN (SELECT table_name FROM user_tables
               WHERE table_name IN ('BRANCH_DAILY_SUMMARY', 'EOD_RUN_LOG', 'INTEREST_ACCRUAL',
                                    'INTEREST_PAYMENT', 'BATCH_RUN', 'CLEARING_DIFF',
                                    'AML_ALERT', 'AML_SCENARIO', 'CUSTOMER_LOGIN'))
    LOOP
        EXECUTE IMMEDIATE 'TRUNCATE TABLE ' || t.table_name;
    END LOOP;
    EXECUTE IMMEDIATE 'TRUNCATE TABLE ledger_entry';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE txn';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE account';
    EXECUTE IMMEDIATE 'TRUNCATE TABLE customer';
    DELETE FROM branch WHERE branch_code > '0003';
    UPDATE gl_account SET balance = 0;
    COMMIT;
    set_identity('BY DEFAULT');
    log_step('Temizlik');

    -- 2) Şubeler: başlangıçtaki 3 şubeye ek olarak her ile bir şube
    INSERT INTO branch (branch_code, branch_name, city)
    SELECT LPAD(3 + ROWNUM, 4, '0'),
           CASE WHEN COLUMN_VALUE = 'Ankara' THEN 'Çankaya Şube' ELSE 'Merkez Şube' END,
           COLUMN_VALUE
      FROM TABLE(cities);
    COMMIT;
    SELECT COUNT(*) INTO v_branch_cnt FROM branch;
    v_fn_cnt := first_names.COUNT;
    v_ln_cnt := last_names.COUNT;
    log_step('Şubeler (' || v_branch_cnt || ')');

    -- 3) Müşteriler
    INSERT /*+ APPEND */ INTO customer
           (customer_id, national_id, first_name, last_name, birth_date, phone, email,
            branch_id, risk_level, status, created_at)
    SELECT g.n,
           -- TCKN: 10. hane = (tek hanelerin toplamı * 7 - çift hanelerin toplamı) mod 10,
           --       11. hane = ilk 10 hanenin toplamı mod 10
           g.s || g.d10 || MOD(g.sum9 + g.d10, 10),
           fn.name, ln.name,
           TRUNC(g.created) - 18 * 365 - ORA_HASH(g.n, 50 * 365, 6),
           CASE WHEN ORA_HASH(g.n, 9, 7) > 0 THEN '0599' || LPAD(ORA_HASH(g.n, 9999999, 8), 7, '0') END,
           CASE WHEN ORA_HASH(g.n, 9, 9) < 6 THEN 'musteri' || g.n || '@example.com' END,
           br.branch_id,
           CASE WHEN ORA_HASH(g.n, 99, 10) < 85 THEN 'L'
                WHEN ORA_HASH(g.n, 99, 10) < 97 THEN 'M' ELSE 'H' END,
           CASE WHEN ORA_HASH(g.n, 99, 11) < 2 THEN 'P' ELSE 'A' END,
           CAST(g.created AS TIMESTAMP)
      FROM (SELECT n, s, created,
                   d1 + d2 + d3 + d4 + d5 + d6 + d7 + d8 + d9 AS sum9,
                   MOD(MOD(7 * (d1 + d3 + d5 + d7 + d9) - (d2 + d4 + d6 + d8), 10) + 10, 10) AS d10
              FROM (SELECT n, s,
                           TO_NUMBER(SUBSTR(s, 1, 1)) d1, TO_NUMBER(SUBSTR(s, 2, 1)) d2,
                           TO_NUMBER(SUBSTR(s, 3, 1)) d3, TO_NUMBER(SUBSTR(s, 4, 1)) d4,
                           TO_NUMBER(SUBSTR(s, 5, 1)) d5, TO_NUMBER(SUBSTR(s, 6, 1)) d6,
                           TO_NUMBER(SUBSTR(s, 7, 1)) d7, TO_NUMBER(SUBSTR(s, 8, 1)) d8,
                           TO_NUMBER(SUBSTR(s, 9, 1)) d9,
                           DATE '2012-01-01' + ORA_HASH(n, 4500, 4) + ORA_HASH(n, 86399, 5) / 86400 AS created
                      FROM (SELECT n,
                                   -- n -> 9 hane: 7919 ile çarpıp 900M'a göre mod almak birebir
                                   -- eşleme verir, kimlik no'lar tekrar etmez
                                   TO_CHAR(100000000 + MOD(n * 7919, 900000000)) AS s
                              FROM (SELECT (a.n - 1) * 1000 + b.n AS n
                                      FROM (SELECT LEVEL n FROM dual CONNECT BY LEVEL <= CEIL(p_customers / 1000)) a
                                     CROSS JOIN (SELECT LEVEL n FROM dual CONNECT BY LEVEL <= 1000) b)
                             WHERE n <= p_customers))) g
      JOIN (SELECT ROWNUM rn, COLUMN_VALUE name FROM TABLE(first_names)) fn
        ON fn.rn = 1 + ORA_HASH(g.n, v_fn_cnt - 1, 1)
      JOIN (SELECT ROWNUM rn, COLUMN_VALUE name FROM TABLE(last_names)) ln
        ON ln.rn = 1 + ORA_HASH(g.n, v_ln_cnt - 1, 2)
      JOIN (SELECT branch_id, ROW_NUMBER() OVER (ORDER BY branch_code) rn FROM branch) br
        ON br.rn = 1 + ORA_HASH(g.n, v_branch_cnt - 1, 3);
    log_step('Müşteriler (' || SQL%ROWCOUNT || ')');
    COMMIT;

    -- 4) Hesaplar: her müşteriye bir TRY vadesiz hesap (id = müşteri id);
    --    müşterilerin yarısına ikinci hesap (vadeli TRY, vadesiz TRY, USD ya da EUR)
    INSERT /*+ APPEND */ INTO account
           (account_id, iban, customer_id, branch_id, currency_code, account_type,
            balance, status, opened_at)
    SELECT a.account_id,
           -- TR + 2 kontrol hanesi + 5 banka kodu + 1 rezerv + 16 hesap no;
           -- kontrol = 98 - (BBAN || 'TR00' rakamsal hali) mod 97
           'TR' || LPAD(98 - MOD(TO_NUMBER(a.bban || '292700'), 97), 2, '0') || a.bban,
           a.customer_id, a.branch_id, a.currency_code, a.account_type, 0, 'A', a.opened_at
      FROM (SELECT x.*, '999990' || LPAD(x.account_id, 16, '0') AS bban
              FROM (SELECT c.customer_id AS account_id, c.customer_id, c.branch_id,
                           'TRY' AS currency_code, 'C' AS account_type,
                           c.created_at + NUMTODSINTERVAL(ORA_HASH(c.customer_id, 3600, 12), 'SECOND') AS opened_at
                      FROM customer c
                    UNION ALL
                    SELECT p_customers + ROW_NUMBER() OVER (ORDER BY c.customer_id),
                           c.customer_id, c.branch_id,
                           CASE WHEN ORA_HASH(c.customer_id, 99, 13) < 70 THEN 'TRY'
                                WHEN ORA_HASH(c.customer_id, 99, 13) < 90 THEN 'USD' ELSE 'EUR' END,
                           CASE WHEN ORA_HASH(c.customer_id, 99, 13) < 30 THEN 'S' ELSE 'C' END,
                           c.created_at + NUMTODSINTERVAL(ORA_HASH(c.customer_id, 120, 14), 'DAY')
                      FROM customer c
                     WHERE ORA_HASH(c.customer_id, 1, 15) = 0) x) a;
    log_step('Hesaplar (' || SQL%ROWCOUNT || ')');
    COMMIT;

    -- 5) İşlemler: ay ay. Her ay tek INSERT ALL ile TXN'e başlık, LEDGER_ENTRY'ye
    --    D ve C satırı yazılır. txn_id zaman sırasıyla artar.
    FOR m IN 0 .. p_months - 1 LOOP
        v_month := ADD_MONTHS(v_start_month, m);

        INSERT /*+ APPEND */ ALL
          INTO txn (txn_id, txn_ref, txn_type, channel, amount, currency_code,
                    description, value_date, created_at)
          VALUES (txn_id, 'GEN-' || LPAD(txn_id, 12, '0'), txn_type, channel, amount, cur,
                  descr, TRUNC(ts), ts)
          INTO ledger_entry (entry_id, txn_id, account_id, gl_account_id, dc_flag, amount,
                             currency_code, entry_at)
          VALUES (txn_id * 2 - 1, txn_id, d_acc, d_gl, 'D', amount, cur, ts)
          INTO ledger_entry (entry_id, txn_id, account_id, gl_account_id, dc_flag, amount,
                             currency_code, entry_at)
          VALUES (txn_id * 2, txn_id, c_acc, c_gl, 'C', amount, cur, ts)
        SELECT v_txn_base + ROW_NUMBER() OVER (ORDER BY ts, src_acc, slot) AS txn_id, t.*
          FROM (
            -- 5a) Maaşlı hesaplar (vadesiz TRY hesapların ~%4,5'i): her ay maaş,
            --     işletim ücreti, 2 kart harcaması, fatura; yarı yarıya havale ve ATM.
            --     Ay içi çıkışlar en fazla maaşın %95'i.
            SELECT src_acc, slot, 'TRY' AS cur,
                   CASE slot WHEN 1 THEN 'SALARY' WHEN 2 THEN 'FEE' WHEN 3 THEN 'CARD' WHEN 4 THEN 'CARD'
                             WHEN 5 THEN 'BILL' WHEN 6 THEN 'TRANSFER' ELSE 'WITHDRAW' END AS txn_type,
                   CASE slot WHEN 1 THEN 'SYSTEM' WHEN 2 THEN 'SYSTEM'
                             WHEN 5 THEN CASE MOD(h, 2) WHEN 0 THEN 'MOBILE' ELSE 'INTERNET' END
                             WHEN 6 THEN CASE WHEN MOD(h, 10) < 7 THEN 'MOBILE'
                                              WHEN MOD(h, 10) < 9 THEN 'INTERNET' ELSE 'BRANCH' END
                             WHEN 7 THEN CASE WHEN MOD(h, 10) < 9 THEN 'ATM' ELSE 'BRANCH' END
                             ELSE CASE WHEN MOD(h, 10) < 3 THEN 'INTERNET' ELSE 'SYSTEM' END END AS channel,
                   CASE slot WHEN 1 THEN salary
                             WHEN 2 THEN 4.90
                             WHEN 5 THEN ROUND(salary * (2 + MOD(h, 9)) / 100 + MOD(h, 89) / 100, 2)
                             WHEN 6 THEN ROUND(salary * (5 + MOD(h, 21)) / 100, 2)
                             WHEN 7 THEN 100 * (1 + MOD(h, salary / 1000))
                             ELSE ROUND(salary * (5 + MOD(h, 21)) / 100 + MOD(h, 97) / 100, 2) END AS amount,
                   CAST(CASE slot WHEN 1 THEN v_month + 9 / 24 + MOD(h, 3600) / 86400
                                  WHEN 2 THEN v_month + 1 + 2 / 24
                                  ELSE v_month + 1 + MOD(TRUNC(h / 7), 27)
                                       + (8 * 3600 + MOD(TRUNC(h / 13), 14 * 3600)) / 86400 END AS TIMESTAMP) AS ts,
                   CASE WHEN slot = 1 THEN NULL ELSE src_acc END AS d_acc,
                   CASE WHEN slot = 1 THEN v_eft END AS d_gl,
                   CASE slot WHEN 1 THEN src_acc
                             WHEN 6 THEN MOD(src_acc + ORA_HASH(src_acc * 1000 + m * 10 + slot, p_customers - 2, 16),
                                             p_customers) + 1 END AS c_acc,
                   CASE slot WHEN 2 THEN v_fee WHEN 3 THEN v_card WHEN 4 THEN v_card
                             WHEN 5 THEN v_bill WHEN 7 THEN v_cash_try END AS c_gl,
                   CASE slot WHEN 1 THEN 'Maaş ödemesi' WHEN 2 THEN 'Hesap işletim ücreti'
                             WHEN 5 THEN 'Fatura ödemesi - ' || CASE MOD(h, 5) WHEN 0 THEN 'Elektrik'
                                         WHEN 1 THEN 'Su' WHEN 2 THEN 'Doğalgaz' WHEN 3 THEN 'İnternet' ELSE 'GSM' END
                             WHEN 6 THEN 'Havale' WHEN 7 THEN 'Para çekme' ELSE 'Kart harcaması' END AS descr
              FROM (SELECT a.account_id AS src_acc, s.slot,
                           17000 + ORA_HASH(a.account_id, 60, 17) * 1000 AS salary,
                           ORA_HASH(a.account_id * 1000 + m * 10 + s.slot, 999999, 18) AS h
                      FROM account a
                     CROSS JOIN (SELECT LEVEL AS slot FROM dual CONNECT BY LEVEL <= 7) s
                     WHERE a.account_id <= p_customers
                       AND ORA_HASH(a.account_id, 999, 19) < 45)
             WHERE slot <= 5 OR MOD(h, 2) = 0

            UNION ALL

            -- 5b) Diğer hesaplar: ilk yıl içinde bir kez açılış yatırımı (X);
            --     sonra vadesiz TRY'de ara sıra harcama/havale, vadelide 3 ayda bir faiz,
            --     döviz hesabında ara sıra para çekme. Her çıkış <= X / ay sayısı.
            SELECT src_acc, 0 AS slot, cur,
                   CASE kind WHEN 'DEP' THEN 'DEPOSIT' WHEN 'INT' THEN 'INTEREST' WHEN 'FXW' THEN 'WITHDRAW'
                             ELSE CASE MOD(h, 4) WHEN 0 THEN 'CARD' WHEN 1 THEN 'BILL'
                                                 WHEN 2 THEN 'WITHDRAW' ELSE 'TRANSFER' END END AS txn_type,
                   CASE kind WHEN 'DEP' THEN 'BRANCH' WHEN 'INT' THEN 'SYSTEM' WHEN 'FXW' THEN 'BRANCH'
                             ELSE CASE MOD(h, 4) WHEN 0 THEN 'SYSTEM' WHEN 1 THEN 'MOBILE'
                                                 WHEN 2 THEN 'ATM' ELSE 'MOBILE' END END AS channel,
                   CASE kind WHEN 'DEP' THEN x
                             WHEN 'INT' THEN ROUND(x * 0.025, 2)
                             ELSE ROUND(x / p_months * (20 + MOD(h, 81)) / 100, 2) END AS amount,
                   CAST(CASE kind WHEN 'DEP' THEN v_month + MOD(h, 5) + (9 * 3600 + MOD(TRUNC(h / 5), 8 * 3600)) / 86400
                                  WHEN 'INT' THEN LAST_DAY(v_month) + 23 / 24
                                  ELSE v_month + 5 + MOD(TRUNC(h / 7), 23)
                                       + (8 * 3600 + MOD(TRUNC(h / 13), 14 * 3600)) / 86400 END AS TIMESTAMP) AS ts,
                   CASE WHEN kind IN ('DEP', 'INT') THEN NULL ELSE src_acc END AS d_acc,
                   CASE kind WHEN 'DEP' THEN CASE cur WHEN 'TRY' THEN v_cash_try WHEN 'USD' THEN v_cash_usd ELSE v_cash_eur END
                             WHEN 'INT' THEN v_interest END AS d_gl,
                   CASE WHEN kind IN ('DEP', 'INT') THEN src_acc
                        WHEN kind = 'OUT' AND MOD(h, 4) = 3
                             THEN MOD(src_acc + ORA_HASH(src_acc * 1000 + m * 10, p_customers - 2, 20), p_customers) + 1
                   END AS c_acc,
                   CASE WHEN kind = 'FXW' THEN CASE cur WHEN 'USD' THEN v_cash_usd ELSE v_cash_eur END
                        WHEN kind = 'OUT' THEN CASE MOD(h, 4) WHEN 0 THEN v_card WHEN 1 THEN v_bill
                                                              WHEN 2 THEN v_cash_try END
                   END AS c_gl,
                   CASE kind WHEN 'DEP' THEN 'Nakit yatırma' WHEN 'INT' THEN 'Vadeli hesap faizi'
                             WHEN 'FXW' THEN 'Döviz çekme'
                             ELSE CASE MOD(h, 4) WHEN 0 THEN 'Kart harcaması' WHEN 1 THEN 'Fatura ödemesi'
                                                 WHEN 2 THEN 'Para çekme' ELSE 'Havale' END END AS descr
              FROM (SELECT src_acc, cur, x, h,
                           CASE WHEN m = dm THEN 'DEP'
                                WHEN cls = 'SAV' THEN 'INT'
                                WHEN cls = 'FX'  THEN 'FXW'
                                ELSE 'OUT' END AS kind
                      FROM (SELECT a.account_id AS src_acc, a.currency_code AS cur,
                                   CASE WHEN a.account_type = 'S' THEN 'SAV'
                                        WHEN a.currency_code <> 'TRY' THEN 'FX' ELSE 'CUR' END AS cls,
                                   MOD(ORA_HASH(a.account_id, 999, 21), v_dep_months) AS dm,
                                   CASE WHEN a.account_type = 'S' THEN 10000 + ORA_HASH(a.account_id, 99, 22) * 2000
                                        WHEN a.currency_code <> 'TRY' THEN 100 + ORA_HASH(a.account_id, 99, 22) * 50
                                        ELSE 1000 + ORA_HASH(a.account_id, 99, 22) * 500
                                             + ORA_HASH(a.account_id, 99, 23) / 100 END AS x,
                                   ORA_HASH(a.account_id * 1000 + m * 10, 999999, 24) AS h
                              FROM account a
                             WHERE NOT (a.account_id <= p_customers AND ORA_HASH(a.account_id, 999, 19) < 45))
                     WHERE m = dm
                        OR (m > dm AND cls = 'SAV' AND MOD(m, 3) = 2)
                        OR (m > dm AND cls IN ('CUR', 'FX') AND MOD(h, 100) < 3))
          ) t;

        v_txn_base := v_txn_base + SQL%ROWCOUNT / 3;
        COMMIT;   -- direct-path yazılan tablo commit'ten önce okunamaz (ORA-12838)
        log_step('İşlemler ' || TO_CHAR(v_month, 'YYYY-MM') || ' (toplam ' || v_txn_base || ')');
    END LOOP;

    -- 6) Bakiyeler defterden hesaplanır
    MERGE INTO account a
    USING (SELECT account_id,
                  SUM(CASE dc_flag WHEN 'C' THEN amount ELSE -amount END) AS bal
             FROM ledger_entry
            WHERE account_id IS NOT NULL
            GROUP BY account_id) l
       ON (a.account_id = l.account_id)
     WHEN MATCHED THEN UPDATE SET a.balance = l.bal;

    MERGE INTO gl_account g
    USING (SELECT gl_account_id,
                  SUM(CASE dc_flag WHEN 'D' THEN amount ELSE -amount END) AS debit_minus_credit
             FROM ledger_entry
            WHERE gl_account_id IS NOT NULL
            GROUP BY gl_account_id) l
       ON (g.gl_account_id = l.gl_account_id)
     WHEN MATCHED THEN UPDATE
          SET g.balance = CASE WHEN g.gl_type IN ('A', 'E') THEN l.debit_minus_credit
                               ELSE -l.debit_minus_credit END;

    -- Hesapların %1'i dondurulmuş (geçmiş işlemleri durur, yeni işlem yapamaz)
    UPDATE account SET status = 'F' WHERE ORA_HASH(account_id, 99, 25) = 0;
    COMMIT;
    log_step('Bakiyeler');

    -- 7) Kısıtları geri aç (tüm satırlar doğrulanır), id sayaçlarını ilerlet
    set_identity('ALWAYS');
    set_foreign_keys('ENABLE');
    set_triggers('ENABLE');
    log_step('FK doğrulama ve identity');

    -- 8) Optimizer istatistikleri
    DBMS_STATS.GATHER_SCHEMA_STATS(ownname => USER);
    log_step('İstatistikler');

EXCEPTION
    WHEN OTHERS THEN
        DBMS_OUTPUT.PUT_LINE('HATA: ' || SQLERRM);
        DBMS_OUTPUT.PUT_LINE('FK''ler ve tetikleyiciler kapalı kalmış olabilir; generate_data yeniden çalıştırılınca düzelir.');
        RAISE;
END generate_data;
/

SHOW ERRORS PROCEDURE generate_data
