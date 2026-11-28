-- =====================================================================
-- CLEARING_PKG: kart takası (card clearing) mutabakatı
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE: yeniden çalıştırılabilir.
-- Ön koşul: 00_setup/04_clearing_directory.sql (SYS), 01_schema/09_clearing.sql
--
-- İki parça:
--   simulate_network_file : kart şemasından (network) gelmiş gibi takas dosyası
--                           yazar (UTL_FILE). Bankanın CARD işlemlerinden üretir,
--                           DETERMİNİSTİK farklar ekler (ORA_HASH): aynı gün
--                           için her çalıştırmada aynı dosya çıkar.
--   reconcile             : dosyayı external table ile okur, bankanın CARD
--                           işlemleriyle karşılaştırır, farkları CLEARING_DIFF'e yazar.
--
-- Tasarım:
--   * Dosya adı her çağrıda farklıdır; external table'ın LOCATION'ı ALTER
--     edilmez, sorguda EXTERNAL MODIFY (LOCATION ('...')) verilir (12.2+).
--     LOCATION bağ değişkeni (bind) kabul etmez, ad SQL metnine yazılır:
--     bu yüzden dosya adı sıkı bir desenle doğrulanır (SQL/yol enjeksiyonu yok).
--   * Önce dosya bütünlüğü (header/trailer) denetlenir. Bütünlüğü bozuk dosya
--     REJECTED yazılır, fark üretilmez: yarım inmiş bir dosyayla mutabakat
--     yapmak yüzlerce sahte fark üretirdi.
--   * Eşleştirme anahtarı auth_ref = txn.txn_ref (unique). FULL OUTER JOIN:
--     yalnız dosyada olan, yalnız bankada olan ve ikisinde de olup tutarı
--     farklı olan satırlar tek sorguda bulunur. Aynı auth_ref dosyada birden
--     çok kez varsa ilk satır (network_ref sırasına göre) eşleşir, fazlalar
--     DUPLICATE_IN_FILE olur.
--   * Banka tarafı value_date = p_date koşuluyla okunur: TXN aylık partition'lı,
--     yalnız ilgili ayın partition'ı taranır (partition pruning).
--   * Yeniden çalıştırma (idempotent): aynı (iş günü, dosya adı) için eski run
--     silinip (fark satırları ON DELETE CASCADE ile gider) yenisi yazılır; hepsi
--     tek COMMIT'te. "Eskisini işaretle" yerine "değiştir" seçildi: tablo
--     şişmez, "son durum" tek satırdır. Güvenlik: eski run'ın farklarından biri
--     operasyon tarafından işlenmişse (status <> 'OPEN') yeniden çalıştırma
--     reddedilir (-20307); ekibin notları sessizce silinmez.
--   * Dosya okunamıyorsa (yok, izin yok) hiçbir satır yazılmaz, yalnız hata
--     verilir (-20303): yanlış yazılmış bir ad önceki iyi sonucu silmesin.
--
-- Kontrol toplamı (control total): her fark türünün bank_amount - file_amount
-- etkisi toplanır:
--   MISSING_IN_FILE  +bank_amount        MISSING_IN_BANK   -file_amount
--   AMOUNT_MISMATCH   bank - file        DUPLICATE_IN_FILE -file_amount
-- Toplam, run'ın (bank_amount - file_amount) değerine eşit olmalıdır.
-- Ayrıca bank_amount, GL 336 (Kart takas hesabı) o günkü C hareket
-- toplamıyla karşılaştırılıp gösterilir.
--
-- Hata kodları -203xx (TRANSFER_PKG -200xx, EOD_PKG -201xx, INTEREST_PKG -202xx kullanır).
-- =====================================================================

CREATE OR REPLACE PACKAGE clearing_pkg AS

    c_err_bad_name       CONSTANT PLS_INTEGER := -20301;  -- geçersiz dosya adı
    c_err_bad_date       CONSTANT PLS_INTEGER := -20302;  -- tarih boş
    c_err_file_read      CONSTANT PLS_INTEGER := -20303;  -- dosya okunamadı (yok, izin yok)
    c_err_header         CONSTANT PLS_INTEGER := -20304;  -- header hatalı: dosya REJECTED
    c_err_trailer        CONSTANT PLS_INTEGER := -20305;  -- trailer/detay hatalı: dosya REJECTED
    c_err_checksum       CONSTANT PLS_INTEGER := -20306;  -- kontrol toplamı tutmadı (iç tutarsızlık)
    c_err_rerun_blocked  CONSTANT PLS_INTEGER := -20307;  -- eski run'ın farkları işlenmiş
    c_err_no_card_txn    CONSTANT PLS_INTEGER := -20308;  -- simülasyon için yeterli CARD işlemi yok
    c_err_bad_param      CONSTANT PLS_INTEGER := -20309;  -- geçersiz parametre

    c_directory CONSTANT VARCHAR2(30) := 'CLEARING_DIR';

    -- Varsayılan dosya adı: CARD_CLR_YYYYMMDD.csv
    FUNCTION default_file_name (p_date IN DATE) RETURN VARCHAR2;

    -- Takas dosyası üretir (varsa üzerine yazar). Farklar deterministiktir:
    -- her türden 3-15 adet. p_corrupt (test için) dosyayı bozar:
    --   TRAILER_COUNT  trailer'daki satır sayısı 1 fazla
    --   TRAILER_AMOUNT trailer'daki toplam 10.00 fazla
    --   HEADER_DATE    header'daki tarih bir gün önce
    PROCEDURE simulate_network_file (p_date      IN DATE,
                                     p_file_name IN VARCHAR2 DEFAULT NULL,
                                     p_corrupt   IN VARCHAR2 DEFAULT NULL);

    -- Dosyayı okur, bankayla karşılaştırır, sonucu CLEARING_RUN/CLEARING_DIFF'e yazar.
    -- Dosya bütünlüğü bozuksa REJECTED kaydı yazılır ve -20304/-20305 fırlatılır.
    PROCEDURE reconcile (p_date      IN DATE,
                         p_file_name IN VARCHAR2 DEFAULT NULL);

END clearing_pkg;
/

CREATE OR REPLACE PACKAGE BODY clearing_pkg AS

    TYPE t_names IS VARRAY(8) OF VARCHAR2(40);
    TYPE t_mccs  IS VARRAY(8) OF VARCHAR2(4);
    TYPE t_lines IS TABLE OF VARCHAR2(300) INDEX BY PLS_INTEGER;

    -- Sahte işyeri türleri ve MCC (merchant category code) kodları: gerçek marka yok
    c_merchants CONSTANT t_names := t_names('Örnek Market', 'Deneme Akaryakıt', 'Sahte Kafe', 'Test Restoran',
                                            'Kurgusal Giyim', 'Örnek Eczane', 'Deneme Elektronik', 'Sahte Kitabevi');
    c_mccs      CONSTANT t_mccs  := t_mccs('5411', '5541', '5814', '5812', '5651', '5912', '5732', '5942');

    -- ---------------------------------------------------------------
    -- Yardımcılar (pakete özel)
    -- ---------------------------------------------------------------

    FUNCTION default_file_name (p_date IN DATE) RETURN VARCHAR2 IS
    BEGIN
        RETURN 'CARD_CLR_' || TO_CHAR(p_date, 'YYYYMMDD') || '.csv';
    END default_file_name;

    -- Dosya adı: yalnız harf, rakam, _ . - ; yol ayracı ve .. yok
    PROCEDURE check_file_name (p_name IN VARCHAR2) IS
    BEGIN
        IF p_name IS NULL
           OR NOT REGEXP_LIKE(p_name, '^[A-Za-z0-9_.-]{1,100}$')
           OR INSTR(p_name, '..') > 0 THEN
            RAISE_APPLICATION_ERROR(c_err_bad_name,
                'Geçersiz dosya adı (yalnız harf, rakam, _ . - ve en çok 100 karakter): ' || SUBSTR(p_name, 1, 120));
        END IF;
    END check_file_name;

    -- Tutar metni: nokta ondalıklı, her zaman 2 hane (NLS'ten bağımsız)
    FUNCTION fmt_file (p_amount IN NUMBER) RETURN VARCHAR2 IS
    BEGIN
        RETURN TO_CHAR(p_amount, 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''');
    END fmt_file;

    -- Ekrana yazılacak tutar: binlik ayraçlı
    FUNCTION fmt_money (p_amount IN NUMBER) RETURN VARCHAR2 IS
    BEGIN
        RETURN TO_CHAR(p_amount, 'FM999G999G999G990D00', 'NLS_NUMERIC_CHARACTERS=''.,''');
    END fmt_money;

    -- ---------------------------------------------------------------
    -- Takas dosyası üretimi
    -- ---------------------------------------------------------------
    PROCEDURE simulate_network_file (p_date      IN DATE,
                                     p_file_name IN VARCHAR2 DEFAULT NULL,
                                     p_corrupt   IN VARCHAR2 DEFAULT NULL) IS
        v_date     DATE := TRUNC(p_date);
        v_name     VARCHAR2(100);
        v_corrupt  VARCHAR2(20) := UPPER(p_corrupt);
        v_bank_cnt PLS_INTEGER;
        n_mif      PLS_INTEGER;   -- bankada var, dosyada yok
        n_amt      PLS_INTEGER;   -- tutarı değişik
        n_dup      PLS_INTEGER;   -- iki kez yazılan
        n_mib      PLS_INTEGER;   -- dosyada var, bankada yok
        v_file     UTL_FILE.FILE_TYPE;
        v_seq      NUMBER;
        v_net_no   PLS_INTEGER := 0;
        v_det_cnt  PLS_INTEGER := 0;
        v_det_sum  NUMBER := 0;
        v_tr_cnt   PLS_INTEGER;
        v_tr_sum   NUMBER;
        v_hdr_date DATE;
        v_rep      t_lines;
        v_rep_n    PLS_INTEGER := 0;
        v_file_amt NUMBER;

        -- Bankanın o günkü CARD işlemleri; hash sırasına göre ilk n1 işlem dosyadan
        -- çıkarılır, sonraki n2 işlemin tutarı değişir, sonraki n3 işlem iki kez yazılır.
        -- Kümeler ayrıktır (bir işlem tek tür bozulur) ve her gün aynı çıkar.
        CURSOR c_txn (p_n_mif IN PLS_INTEGER, p_n_amt IN PLS_INTEGER, p_n_dup IN PLS_INTEGER) IS
            SELECT x.txn_id, x.txn_ref, x.amount, x.currency_code,
                   CASE WHEN x.r <= p_n_mif                       THEN 'MIF'
                        WHEN x.r <= p_n_mif + p_n_amt             THEN 'AMT'
                        WHEN x.r <= p_n_mif + p_n_amt + p_n_dup   THEN 'DUP'
                   END AS cat,
                   ORA_HASH(x.txn_id, 7, 5)   AS m_kind,
                   ORA_HASH(x.txn_id, 899, 6) + 1 AS m_no,
                   ORA_HASH(x.txn_id, 14, 3) + 1  AS tip_pct
              FROM (SELECT t.txn_id, t.txn_ref, t.amount, t.currency_code,
                           ROW_NUMBER() OVER (ORDER BY ORA_HASH(t.txn_id, 4294967295, 7), t.txn_id) AS r
                      FROM txn t
                     WHERE t.txn_type = 'CARD' AND t.status = 'C' AND t.value_date = v_date) x
             ORDER BY x.txn_id;

        -- Bankada olmayan kayıtlar (offline işlem gibi): ref 'OFF-' ile başlar, GEN- ile çakışmaz
        CURSOR c_mib (p_n IN PLS_INTEGER) IS
            SELECT LEVEL AS i,
                   ORA_HASH(TO_CHAR(v_date, 'YYYYMMDD') || '-' || LEVEL, 7, 5)      AS m_kind,
                   ORA_HASH(TO_CHAR(v_date, 'YYYYMMDD') || '-' || LEVEL, 899, 6) + 1 AS m_no,
                   (2500 + ORA_HASH(TO_CHAR(v_date, 'YYYYMMDD') || '-' || LEVEL, 49975, 11)) / 100 AS amount
              FROM dual
           CONNECT BY LEVEL <= p_n;

        FUNCTION pick (p_kind IN VARCHAR2) RETURN PLS_INTEGER IS
            v_n PLS_INTEGER;
        BEGIN
            -- 3..15 arası, gün + türe göre sabit; küçük günlerde sayıyı orantılı kıs
            SELECT 3 + ORA_HASH(TO_CHAR(v_date, 'YYYYMMDD') || p_kind, 12) INTO v_n FROM dual;
            RETURN v_n;
        END pick;

        PROCEDURE put_detail (p_net      IN VARCHAR2, p_auth IN VARCHAR2, p_amount IN NUMBER,
                              p_currency IN VARCHAR2, p_kind IN PLS_INTEGER, p_no IN PLS_INTEGER) IS
        BEGIN
            UTL_FILE.PUT_LINE(v_file,
                'D;' || p_net || ';' || p_auth || ';' || TO_CHAR(v_date, 'YYYYMMDD') || ';' ||
                fmt_file(p_amount) || ';' || p_currency || ';' ||
                c_merchants(p_kind + 1) || ' ' || LPAD(p_no, 3, '0') || ';' || c_mccs(p_kind + 1));
            v_det_cnt := v_det_cnt + 1;
            v_det_sum := v_det_sum + p_amount;
        END put_detail;

        PROCEDURE note (p_text IN VARCHAR2) IS
        BEGIN
            v_rep_n := v_rep_n + 1;
            v_rep(v_rep_n) := p_text;
        END note;
    BEGIN
        IF p_date IS NULL THEN
            RAISE_APPLICATION_ERROR(c_err_bad_date, 'Tarih boş olamaz.');
        END IF;
        v_name := NVL(p_file_name, default_file_name(v_date));
        check_file_name(v_name);
        IF v_corrupt IS NOT NULL AND v_corrupt NOT IN ('TRAILER_COUNT', 'TRAILER_AMOUNT', 'HEADER_DATE') THEN
            RAISE_APPLICATION_ERROR(c_err_bad_param,
                'p_corrupt TRAILER_COUNT, TRAILER_AMOUNT ya da HEADER_DATE olmalı: ' || SUBSTR(p_corrupt, 1, 40));
        END IF;

        SELECT COUNT(*) INTO v_bank_cnt
          FROM txn
         WHERE txn_type = 'CARD' AND status = 'C' AND value_date = v_date;
        IF v_bank_cnt < 100 THEN
            RAISE_APPLICATION_ERROR(c_err_no_card_txn,
                TO_CHAR(v_date, 'YYYY-MM-DD') || ' için simülasyona yetecek CARD işlemi yok (' || v_bank_cnt || ').');
        END IF;

        n_mif := pick('MIF');
        n_amt := pick('AMT');
        n_dup := pick('DUP');
        n_mib := pick('MIB');

        v_seq      := v_date - DATE '2020-01-01' + 1;   -- dosya sıra no: her gün 1 artar
        v_hdr_date := CASE WHEN v_corrupt = 'HEADER_DATE' THEN v_date - 1 ELSE v_date END;

        v_file := UTL_FILE.FOPEN(c_directory, v_name, 'w', 32767);
        UTL_FILE.PUT_LINE(v_file, 'H;' || TO_CHAR(v_hdr_date, 'YYYYMMDD') || ';' || v_seq);

        FOR r IN c_txn(n_mif, n_amt, n_dup) LOOP
            v_net_no := v_net_no + 1;
            DECLARE
                v_net VARCHAR2(20) := 'NW' || TO_CHAR(v_date, 'YYMMDD') || LPAD(v_net_no, 6, '0');
            BEGIN
                IF r.cat = 'MIF' THEN
                    -- dosyaya hiç yazılmaz (örn. sunulmamış provizyon)
                    note('MISSING_IN_FILE   ' || r.txn_ref || '  banka tutarı ' || fmt_money(r.amount));
                ELSIF r.cat = 'AMT' THEN
                    -- tutar %1-15 farklı (örn. bahşiş / kur farkı)
                    v_file_amt := ROUND(r.amount * (1 + r.tip_pct / 100), 2);
                    IF v_file_amt = r.amount THEN
                        v_file_amt := v_file_amt + 0.01;
                    END IF;
                    put_detail(v_net, r.txn_ref, v_file_amt, r.currency_code, r.m_kind, r.m_no);
                    note('AMOUNT_MISMATCH   ' || r.txn_ref || '  banka ' || fmt_money(r.amount) ||
                         ' / dosya ' || fmt_money(v_file_amt));
                ELSE
                    put_detail(v_net, r.txn_ref, r.amount, r.currency_code, r.m_kind, r.m_no);
                    IF r.cat = 'DUP' THEN
                        -- aynı satır ikinci kez gelir
                        put_detail(v_net, r.txn_ref, r.amount, r.currency_code, r.m_kind, r.m_no);
                        note('DUPLICATE_IN_FILE ' || r.txn_ref || '  tutar ' || fmt_money(r.amount));
                    END IF;
                END IF;
            END;
        END LOOP;

        FOR m IN c_mib(n_mib) LOOP
            v_net_no := v_net_no + 1;
            put_detail('NW' || TO_CHAR(v_date, 'YYMMDD') || LPAD(v_net_no, 6, '0'),
                       'OFF-' || TO_CHAR(v_date, 'YYYYMMDD') || '-' || LPAD(m.i, 4, '0'),
                       m.amount, 'TRY', m.m_kind, m.m_no);
            note('MISSING_IN_BANK   OFF-' || TO_CHAR(v_date, 'YYYYMMDD') || '-' || LPAD(m.i, 4, '0') ||
                 '  dosya tutarı ' || fmt_money(m.amount));
        END LOOP;

        v_tr_cnt := v_det_cnt + CASE WHEN v_corrupt = 'TRAILER_COUNT'  THEN 1     ELSE 0 END;
        v_tr_sum := v_det_sum + CASE WHEN v_corrupt = 'TRAILER_AMOUNT' THEN 10.00 ELSE 0 END;
        UTL_FILE.PUT_LINE(v_file, 'T;' || v_tr_cnt || ';' || fmt_file(v_tr_sum));
        UTL_FILE.FCLOSE(v_file);

        DBMS_OUTPUT.PUT_LINE('Takas dosyası yazıldı: ' || c_directory || '/' || v_name ||
                             CASE WHEN v_corrupt IS NOT NULL THEN '  (BOZUK: ' || v_corrupt || ')' END);
        DBMS_OUTPUT.PUT_LINE('  iş günü ' || TO_CHAR(v_date, 'YYYY-MM-DD') || ', banka CARD işlemi ' || v_bank_cnt ||
                             ', dosyadaki detay ' || v_det_cnt || ', toplam ' || fmt_money(v_det_sum));
        DBMS_OUTPUT.PUT_LINE('  bilerek eklenen farklar: MISSING_IN_FILE=' || n_mif || ', AMOUNT_MISMATCH=' || n_amt ||
                             ', DUPLICATE_IN_FILE=' || n_dup || ', MISSING_IN_BANK=' || n_mib);
        FOR i IN 1 .. v_rep_n LOOP
            DBMS_OUTPUT.PUT_LINE('    ' || v_rep(i));
        END LOOP;
    EXCEPTION
        WHEN OTHERS THEN
            -- yarım kalan dosya açık kalmasın
            IF UTL_FILE.IS_OPEN(v_file) THEN
                UTL_FILE.FCLOSE(v_file);
            END IF;
            RAISE;
    END simulate_network_file;

    -- ---------------------------------------------------------------
    -- Mutabakat
    -- ---------------------------------------------------------------

    -- Aynı (gün, dosya) için önceki run'ı siler; operasyon işlediyse engeller
    PROCEDURE prepare_rerun (p_date IN DATE, p_name IN VARCHAR2) IS
        v_id   clearing_run.run_id%TYPE;
        v_busy PLS_INTEGER;
    BEGIN
        BEGIN
            SELECT run_id INTO v_id
              FROM clearing_run
             WHERE business_date = p_date AND file_name = p_name
               FOR UPDATE;
        EXCEPTION
            WHEN NO_DATA_FOUND THEN
                RETURN;
        END;

        SELECT COUNT(*) INTO v_busy
          FROM clearing_diff
         WHERE run_id = v_id AND status <> 'OPEN';
        IF v_busy > 0 THEN
            RAISE_APPLICATION_ERROR(c_err_rerun_blocked,
                'Önceki run (' || v_id || ') için operasyonun işlediği ' || v_busy ||
                ' fark var; yeniden çalıştırılamaz.');
        END IF;

        -- fark satırları ON DELETE CASCADE ile birlikte gider
        DELETE FROM clearing_run WHERE run_id = v_id;
    END prepare_rerun;

    PROCEDURE reconcile (p_date      IN DATE,
                         p_file_name IN VARCHAR2 DEFAULT NULL) IS

        TYPE t_stat IS RECORD (
            h_cnt     PLS_INTEGER,   -- header satır sayısı
            h_line    PLS_INTEGER,   -- header'ın satır no'su
            h_date    DATE,
            h_seq     NUMBER,
            t_cnt     PLS_INTEGER,   -- trailer satır sayısı
            t_line    PLS_INTEGER,
            t_count   NUMBER,        -- trailer'daki detay sayısı
            t_amount  NUMBER,        -- trailer'daki tutar
            d_cnt     PLS_INTEGER,   -- okunan detay sayısı
            d_bad     PLS_INTEGER,   -- tutar/tarih/ref okunamayan detay
            other_cnt PLS_INTEGER,   -- H/D/T dışı kayıt türü
            last_line PLS_INTEGER,
            d_amount  NUMBER         -- okunan detay tutar toplamı
        );
        v_st        t_stat;

        v_date      DATE := TRUNC(p_date);
        v_name      VARCHAR2(100);
        v_loc       VARCHAR2(400);   -- EXTERNAL MODIFY (...) parçası
        v_sql       VARCHAR2(8000);
        v_run_id    clearing_run.run_id%TYPE;
        v_started   TIMESTAMP := SYSTIMESTAMP;

        v_bank_cnt  NUMBER;
        v_bank_amt  NUMBER;
        v_gl_amt    NUMBER;

        v_msg       VARCHAR2(4000);
        v_code      PLS_INTEGER;
        v_header_ok CHAR(1) := 'Y';
        v_trailer_ok CHAR(1) := 'Y';

        n_mif PLS_INTEGER := 0;
        n_mib PLS_INTEGER := 0;
        n_amt PLS_INTEGER := 0;
        n_dup PLS_INTEGER := 0;
        v_diff_cnt  PLS_INTEGER;
        v_matched   PLS_INTEGER;
        v_impact    NUMBER := 0;
        v_impact_t  NUMBER;
        v_status    VARCHAR2(10);

        PROCEDURE add_msg (p_code IN PLS_INTEGER, p_text IN VARCHAR2) IS
        BEGIN
            v_msg  := v_msg || CASE WHEN v_msg IS NOT NULL THEN '; ' END || p_text;
            v_code := NVL(v_code, p_code);
        END add_msg;
    BEGIN
        IF p_date IS NULL THEN
            RAISE_APPLICATION_ERROR(c_err_bad_date, 'Tarih boş olamaz.');
        END IF;
        v_name := NVL(p_file_name, default_file_name(v_date));
        check_file_name(v_name);
        v_loc := 'card_clearing_ext EXTERNAL MODIFY (LOCATION (''' || v_name || '''))';

        -- 1) Dosya bütünlüğü: tek geçişte header/trailer/detay istatistikleri.
        --    Çevirme hataları NULL döner (DEFAULT NULL ON CONVERSION ERROR, 12.2+):
        --    bozuk satır sorguyu düşürmez, d_bad'e sayılır.
        v_sql :=
            'SELECT COUNT(CASE WHEN rec_type = ''H'' THEN 1 END),
                    MIN(CASE WHEN rec_type = ''H'' THEN line_no END),
                    MAX(CASE WHEN rec_type = ''H'' THEN TO_DATE(f2 DEFAULT NULL ON CONVERSION ERROR, ''YYYYMMDD'') END),
                    MAX(CASE WHEN rec_type = ''H'' THEN TO_NUMBER(f3 DEFAULT NULL ON CONVERSION ERROR) END),
                    COUNT(CASE WHEN rec_type = ''T'' THEN 1 END),
                    MIN(CASE WHEN rec_type = ''T'' THEN line_no END),
                    MAX(CASE WHEN rec_type = ''T'' THEN TO_NUMBER(f2 DEFAULT NULL ON CONVERSION ERROR) END),
                    MAX(CASE WHEN rec_type = ''T'' THEN TO_NUMBER(f3 DEFAULT NULL ON CONVERSION ERROR, ''999999999990.99'') END),
                    COUNT(CASE WHEN rec_type = ''D'' THEN 1 END),
                    COUNT(CASE WHEN rec_type = ''D''
                                AND (f2 IS NULL OR f3 IS NULL OR f6 IS NULL
                                     OR TO_DATE(f4 DEFAULT NULL ON CONVERSION ERROR, ''YYYYMMDD'') IS NULL
                                     OR TO_NUMBER(f5 DEFAULT NULL ON CONVERSION ERROR, ''999999999990.99'') IS NULL)
                               THEN 1 END),
                    COUNT(CASE WHEN rec_type IS NOT NULL AND rec_type NOT IN (''H'', ''D'', ''T'') THEN 1 END),
                    MAX(line_no),
                    SUM(CASE WHEN rec_type = ''D'' THEN TO_NUMBER(f5 DEFAULT 0 ON CONVERSION ERROR, ''999999999990.99'') END)
               FROM ' || v_loc;
        BEGIN
            EXECUTE IMMEDIATE v_sql INTO v_st;
        EXCEPTION
            WHEN OTHERS THEN
                -- ORA-29913 (external table hatası), ORA-29400/KUP: dosya yok ya da okunamıyor
                IF SQLCODE IN (-29913, -29400) THEN
                    RAISE_APPLICATION_ERROR(c_err_file_read,
                        'Takas dosyası okunamadı (' || v_name || '): ' || SUBSTR(REPLACE(DBMS_UTILITY.FORMAT_ERROR_STACK, CHR(10), ' '), 1, 600));
                END IF;
                RAISE;
        END;
        v_st.d_amount := NVL(v_st.d_amount, 0);

        -- banka tarafı: value_date koşulu TXN'in aylık partition'ına indirger
        SELECT COUNT(*), NVL(SUM(amount), 0)
          INTO v_bank_cnt, v_bank_amt
          FROM txn
         WHERE txn_type = 'CARD' AND status = 'C' AND value_date = v_date;

        -- GL 336 (Kart takas hesabı) o günkü alacak hareketleri; ledger_entry entry_at'e göre partition'lı
        SELECT NVL(SUM(le.amount), 0)
          INTO v_gl_amt
          FROM ledger_entry le
          JOIN gl_account g ON g.gl_account_id = le.gl_account_id
         WHERE g.gl_code = '336' AND g.currency_code = 'TRY'
           AND le.dc_flag = 'C'
           AND le.entry_at >= CAST(v_date AS TIMESTAMP)
           AND le.entry_at <  CAST(v_date + 1 AS TIMESTAMP);

        -- 2) Header / trailer denetimi
        IF v_st.h_cnt <> 1 THEN
            v_header_ok := 'N';
            add_msg(c_err_header, 'Header satırı ' || v_st.h_cnt || ' adet (1 olmalı)');
        ELSIF v_st.h_line <> 1 THEN
            v_header_ok := 'N';
            add_msg(c_err_header, 'Header ilk satırda değil (satır ' || v_st.h_line || ')');
        ELSIF v_st.h_date IS NULL THEN
            v_header_ok := 'N';
            add_msg(c_err_header, 'Header tarihi okunamadı');
        ELSIF v_st.h_date <> v_date THEN
            v_header_ok := 'N';
            add_msg(c_err_header, 'Header tarihi (' || TO_CHAR(v_st.h_date, 'YYYY-MM-DD') ||
                                  ') iş gününe (' || TO_CHAR(v_date, 'YYYY-MM-DD') || ') uymuyor');
        END IF;

        IF v_st.t_cnt <> 1 THEN
            v_trailer_ok := 'N';
            add_msg(c_err_trailer, 'Trailer satırı ' || v_st.t_cnt || ' adet (1 olmalı)');
        ELSIF v_st.t_line <> v_st.last_line THEN
            v_trailer_ok := 'N';
            add_msg(c_err_trailer, 'Trailer son satırda değil (satır ' || v_st.t_line || ' / ' || v_st.last_line || ')');
        ELSIF v_st.t_count IS NULL OR v_st.t_amount IS NULL THEN
            v_trailer_ok := 'N';
            add_msg(c_err_trailer, 'Trailer sayı/tutar okunamadı');
        ELSE
            IF v_st.t_count <> v_st.d_cnt THEN
                v_trailer_ok := 'N';
                add_msg(c_err_trailer, 'Trailer sayısı ' || v_st.t_count || ', okunan detay ' || v_st.d_cnt);
            END IF;
            IF v_st.t_amount <> v_st.d_amount THEN
                v_trailer_ok := 'N';
                add_msg(c_err_trailer, 'Trailer toplamı ' || fmt_money(v_st.t_amount) ||
                                       ', okunan toplam ' || fmt_money(v_st.d_amount));
            END IF;
        END IF;
        IF v_st.d_bad > 0 THEN
            v_trailer_ok := 'N';
            add_msg(c_err_trailer, v_st.d_bad || ' detay satırı okunamadı (tutar/tarih/ref bozuk)');
        END IF;
        IF v_st.other_cnt > 0 THEN
            v_trailer_ok := 'N';
            add_msg(c_err_trailer, v_st.other_cnt || ' satırın kayıt türü H/D/T değil');
        END IF;

        -- 3) Reddedilen dosya: yalnız run kaydı yazılır, fark üretilmez
        IF v_msg IS NOT NULL THEN
            prepare_rerun(v_date, v_name);
            INSERT INTO clearing_run (file_name, business_date, file_seq, header_date, header_ok,
                                      trailer_count, trailer_amount, trailer_ok,
                                      file_count, file_amount, bank_count, bank_amount, gl_amount,
                                      matched_count, diff_count, status, started_at, finished_at, error_text)
            VALUES (v_name, v_date, v_st.h_seq, v_st.h_date, v_header_ok,
                    v_st.t_count, v_st.t_amount, v_trailer_ok,
                    v_st.d_cnt, v_st.d_amount, v_bank_cnt, v_bank_amt, v_gl_amt,
                    NULL, NULL, 'REJECTED', v_started, SYSTIMESTAMP, SUBSTR(v_msg, 1, 4000));
            COMMIT;
            DBMS_OUTPUT.PUT_LINE('Mutabakat REJECTED: ' || v_name);
            DBMS_OUTPUT.PUT_LINE('  neden: ' || v_msg);
            RAISE_APPLICATION_ERROR(v_code, 'Takas dosyası reddedildi (' || v_name || '): ' || SUBSTR(v_msg, 1, 1500));
        END IF;

        -- 4) Run kaydı + farklar; hepsi tek işlemde, sonda tek COMMIT
        prepare_rerun(v_date, v_name);
        INSERT INTO clearing_run (file_name, business_date, file_seq, header_date, header_ok,
                                  trailer_count, trailer_amount, trailer_ok,
                                  file_count, file_amount, bank_count, bank_amount, gl_amount,
                                  status, started_at)
        VALUES (v_name, v_date, v_st.h_seq, v_st.h_date, v_header_ok,
                v_st.t_count, v_st.t_amount, v_trailer_ok,
                v_st.d_cnt, v_st.d_amount, v_bank_cnt, v_bank_amt, v_gl_amt,
                'OK', v_started)    -- geçici; fark sayımından sonra güncellenir
        RETURNING run_id INTO v_run_id;

        -- FULL OUTER JOIN: dosyada ilk görülen satır banka işlemiyle eşleşir;
        -- aynı auth_ref'in sonraki satırları DUPLICATE_IN_FILE olur (bank_amount NULL:
        -- bankanın tutarı eşleşen ilk satırda taşınır, kontrol toplamı çift saymaz).
        v_sql :=
            'INSERT INTO clearing_diff (run_id, diff_type, auth_ref, txn_id, bank_amount, file_amount, network_ref)
             WITH s AS (
                    SELECT line_no, f2 AS network_ref, f3 AS auth_ref, f6 AS currency_code,
                           TO_NUMBER(f5, ''999999999990.99'') AS amount
                      FROM ' || v_loc || '
                     WHERE rec_type = ''D''),
                  f AS (
                    SELECT s.*, ROW_NUMBER() OVER (PARTITION BY auth_ref ORDER BY network_ref, amount, line_no) AS rn
                      FROM s),
                  b AS (
                    SELECT txn_id, txn_ref AS auth_ref, amount, currency_code
                      FROM txn
                     WHERE txn_type = ''CARD'' AND status = ''C''
                       AND value_date = DATE ''' || TO_CHAR(v_date, 'YYYY-MM-DD') || ''')
             SELECT ' || v_run_id || ',
                    CASE WHEN b.txn_id IS NULL THEN ''MISSING_IN_BANK''
                         WHEN fr.auth_ref IS NULL THEN ''MISSING_IN_FILE''
                         ELSE ''AMOUNT_MISMATCH'' END,
                    NVL(b.auth_ref, fr.auth_ref), b.txn_id, b.amount, fr.amount, fr.network_ref
               FROM (SELECT * FROM f WHERE rn = 1) fr
               FULL OUTER JOIN b ON b.auth_ref = fr.auth_ref
              WHERE b.txn_id IS NULL OR fr.auth_ref IS NULL
                 OR b.amount <> fr.amount OR b.currency_code <> fr.currency_code
             UNION ALL
             SELECT ' || v_run_id || ', ''DUPLICATE_IN_FILE'', f.auth_ref, b.txn_id, NULL, f.amount, f.network_ref
               FROM f LEFT JOIN b ON b.auth_ref = f.auth_ref
              WHERE f.rn > 1';
        EXECUTE IMMEDIATE v_sql;

        -- 5) Sayımlar, kontrol toplamı
        DBMS_OUTPUT.PUT_LINE('Mutabakat: ' || v_name || '  iş günü ' || TO_CHAR(v_date, 'YYYY-MM-DD') ||
                             '  (run ' || v_run_id || ')');
        FOR r IN (SELECT diff_type, COUNT(*) AS cnt,
                         NVL(SUM(CASE diff_type
                                     WHEN 'MISSING_IN_FILE'   THEN bank_amount
                                     WHEN 'MISSING_IN_BANK'   THEN -file_amount
                                     WHEN 'AMOUNT_MISMATCH'   THEN bank_amount - file_amount
                                     WHEN 'DUPLICATE_IN_FILE' THEN -file_amount
                                 END), 0) AS impact
                    FROM clearing_diff
                   WHERE run_id = v_run_id
                   GROUP BY diff_type
                   ORDER BY diff_type) LOOP
            CASE r.diff_type
                WHEN 'MISSING_IN_FILE'   THEN n_mif := r.cnt;
                WHEN 'MISSING_IN_BANK'   THEN n_mib := r.cnt;
                WHEN 'AMOUNT_MISMATCH'   THEN n_amt := r.cnt;
                WHEN 'DUPLICATE_IN_FILE' THEN n_dup := r.cnt;
            END CASE;
            v_impact := v_impact + r.impact;
            DBMS_OUTPUT.PUT_LINE('  ' || RPAD(r.diff_type, 18) || LPAD(r.cnt, 5) || '  tutar etkisi ' || LPAD(fmt_money(r.impact), 14));
        END LOOP;
        v_diff_cnt := n_mif + n_mib + n_amt + n_dup;
        v_matched  := v_bank_cnt - n_mif - n_amt;
        v_status   := CASE WHEN v_diff_cnt = 0 THEN 'OK' ELSE 'DIFF' END;

        UPDATE clearing_run
           SET matched_count = v_matched,
               diff_count    = v_diff_cnt,
               status        = v_status,
               finished_at   = SYSTIMESTAMP
         WHERE run_id = v_run_id;

        DBMS_OUTPUT.PUT_LINE('  banka CARD ' || v_bank_cnt || ' adet / ' || fmt_money(v_bank_amt) ||
                             ';  dosya detay ' || v_st.d_cnt || ' adet / ' || fmt_money(v_st.d_amount));
        DBMS_OUTPUT.PUT_LINE('  eşleşen ' || v_matched || ' + MISSING_IN_FILE ' || n_mif || ' + AMOUNT_MISMATCH ' || n_amt ||
                             ' = ' || (v_matched + n_mif + n_amt) || ' (banka sayısı ' || v_bank_cnt || ')');

        v_impact_t := v_bank_amt - v_st.d_amount;
        DBMS_OUTPUT.PUT_LINE('  kontrol toplamı: banka - dosya = ' || fmt_money(v_impact_t) ||
                             ';  farkların etkisi = ' || fmt_money(v_impact) ||
                             ';  fark = ' || fmt_money(v_impact_t - v_impact));
        IF v_impact_t <> v_impact THEN
            ROLLBACK;
            RAISE_APPLICATION_ERROR(c_err_checksum,
                'Kontrol toplamı tutmadı: banka-dosya ' || fmt_money(v_impact_t) ||
                ', farkların etkisi ' || fmt_money(v_impact));
        END IF;

        DBMS_OUTPUT.PUT_LINE('  GL 336 o günkü C toplamı = ' || fmt_money(v_gl_amt) || ';  banka CARD toplamı = ' ||
                             fmt_money(v_bank_amt) || ';  ' ||
                             CASE WHEN v_gl_amt = v_bank_amt THEN 'TUTUYOR' ELSE 'TUTMUYOR (fark ' || fmt_money(v_bank_amt - v_gl_amt) || ')' END);
        DBMS_OUTPUT.PUT_LINE('  sonuç: ' || v_status || ', ' || v_diff_cnt || ' fark');
        COMMIT;
    END reconcile;

END clearing_pkg;
/

SHOW ERRORS

SELECT object_name, object_type, status FROM user_objects WHERE object_name = 'CLEARING_PKG' ORDER BY object_type;
