-- =====================================================================
-- Aşama 7: AML senaryolarını sentetik veriye yerleştirir
-- BANKDB ile, proje kök klasöründen çalıştırılır (NLS_LANG UTF-8 şart).
-- Ön koşul: 01_aml_schema.sql
--
-- Dört şüpheli örüntü bugünün tarihiyle yazılır. Geçmiş günler kapalıdır
-- (gün sonu özeti, faiz tahakkuku); geçmişe tarihli kayıt yazılmaz. İşlemler
-- yalnız TRANSFER_PKG üzerinden yapılır: deposit/transfer defteri ve bakiyeleri
-- tutarlı tutar (tests/02_ledger_checks.sql hâlâ 4/4 temiz olmalı).
--
--   S1 STRUCTURING : 2 hesap eşiğin hemen altında 5 ve 4 nakit yatırma yapar.
--                    1 tuzak hesap yalnız 2 yatırma yapar (kural yakalamamalı).
--   S2 CIRCULAR    : 4 hesaplık halka (300.000 -> 291.000) ve 3 hesaplık halka.
--   S3 PASS_THROUGH: 2 geçiş hesabı: büyük havale girer, 6 / 5 farklı hesaba çıkar.
--   S4 PROFILE     : 2 maaşlı hesap, geçmiş ortalamasının çok üstünde tek havale yapar.
--
-- Yeniden çalıştırılabilir (idempotent):
--   * Hesaplar ilk çalıştırmada deterministik seçilip AML_SCENARIO'ya yazılır;
--     sonraki çalıştırmalar aynı hesapları oradan okur.
--   * İşlemlerin referansı sabittir (AML-S1A-D1 gibi); TRANSFER_PKG aynı
--     referansla gelen isteği yeniden işlemez. İkinci çalıştırmada yeni işlem açılmaz.
--   * Tek COMMIT, sonda. Bir hata olursa hesap kaydı ve işlemler birlikte geri alınır.
--
-- Hesap seçimi: yalnız vadesiz (C), TRY, aktif hesaplar ('S' hesaplar faiz
-- hesabını etkiler). Yardımcı ve halka hesapları "uyuyan" hesaplardır: son 12
-- ayda hiç hareketi yok (uyuyan hesapta ani büyük hareket de gerçek bir
-- uyarı işaretidir; ayrıca PROFILE kuralına takılmazlar). S4 hesapları ise
-- tersine, son 12 ayda en az 40 çıkışı olan maaşlı hesaplardır.
-- =====================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE ROLLBACK

DECLARE
    TYPE t_ids IS TABLE OF account.account_id%TYPE INDEX BY PLS_INTEGER;

    c_err_pool CONSTANT PLS_INTEGER := -20409;   -- yeterli uygun hesap bulunamadı

    v_date    DATE := TRUNC(SYSDATE);
    v_dorm    t_ids;                -- uyuyan hesap havuzu
    v_rich    t_ids;                -- hareketli (S4) hesap havuzu
    v_next    PLS_INTEGER := 0;
    v_cnt     PLS_INTEGER;
    v_txn     txn.txn_id%TYPE;
    v_before  PLS_INTEGER;
    v_after   PLS_INTEGER;

    -- Havuzdan sıradaki uyuyan hesap
    FUNCTION nxt RETURN account.account_id%TYPE IS
    BEGIN
        v_next := v_next + 1;
        RETURN v_dorm(v_next);
    END nxt;

    -- Senaryo kaydı (cevap anahtarı)
    PROCEDURE reg (p_code IN VARCHAR2, p_prefix IN VARCHAR2, p_rule IN VARCHAR2,
                   p_role IN VARCHAR2, p_expected IN VARCHAR2, p_account IN NUMBER, p_note IN VARCHAR2) IS
    BEGIN
        INSERT INTO aml_scenario (scenario_code, account_id, role, rule_code, expected_alert,
                                  planted_date, txn_ref_prefix, note)
        VALUES (p_code, p_account, p_role, p_rule, p_expected, v_date, p_prefix, p_note);
    END reg;

    -- Kayıtlı senaryo hesabı
    FUNCTION acc (p_code IN VARCHAR2, p_role IN VARCHAR2) RETURN account.account_id%TYPE IS
        v_id account.account_id%TYPE;
    BEGIN
        SELECT account_id INTO v_id FROM aml_scenario WHERE scenario_code = p_code AND role = p_role;
        RETURN v_id;
    END acc;

    PROCEDURE dep (p_ref IN VARCHAR2, p_account IN NUMBER, p_amount IN NUMBER, p_desc IN VARCHAR2) IS
    BEGIN
        transfer_pkg.deposit(p_ref, p_account, p_amount, 'BRANCH', p_desc, v_txn);
    END dep;

    PROCEDURE xfer (p_ref IN VARCHAR2, p_from IN NUMBER, p_to IN NUMBER, p_amount IN NUMBER,
                    p_channel IN VARCHAR2, p_desc IN VARCHAR2) IS
    BEGIN
        transfer_pkg.transfer(p_ref, p_from, p_to, p_amount, p_channel, p_desc, v_txn);
    END xfer;
BEGIN
    SELECT COUNT(*) INTO v_before FROM txn WHERE txn_ref LIKE 'AML-%';

    -- -----------------------------------------------------------------
    -- 1) Hesap seçimi: yalnız hiç senaryo kaydı yoksa
    -- -----------------------------------------------------------------
    SELECT COUNT(*) INTO v_cnt FROM aml_scenario;
    IF v_cnt = 0 THEN
        -- Uyuyan hesaplar: önce hash ile ~1/500 örneklem (hesap tablosunu bir kez tarar),
        -- sonra yalnız örneklemde son 12 ay hareket yok mu diye (account_id, entry_at)
        -- index'ine bakılır; 19M satırlık defter taranmaz. Her müşteriden en çok bir hesap.
        SELECT account_id BULK COLLECT INTO v_dorm
          FROM (SELECT x.account_id
                  FROM (SELECT a.account_id,
                               ROW_NUMBER() OVER (PARTITION BY a.customer_id ORDER BY a.account_id) AS rn
                          FROM account a
                         WHERE a.account_type = 'C' AND a.currency_code = 'TRY' AND a.status = 'A'
                           AND ORA_HASH(a.account_id, 499, 11) = 3
                           AND NOT EXISTS (SELECT 1 FROM ledger_entry l
                                            WHERE l.account_id = a.account_id
                                              AND l.entry_at >= ADD_MONTHS(v_date, -12)
                                              AND l.entry_at <  v_date)) x
                 WHERE x.rn = 1
                 ORDER BY ORA_HASH(x.account_id, 4294967295, 29))
         WHERE ROWNUM <= 27;

        -- Hareketli maaşlı hesaplar (S4): son 12 ayda en az 40 çıkış, ortalama en çok 7.500 TL,
        -- bakiye en az 150.000 TL (yatırma gerekmesin), hesap en az 12 aylık.
        SELECT account_id BULK COLLECT INTO v_rich
          FROM (SELECT a.account_id
                  FROM account a
                  JOIN (SELECT account_id, COUNT(*) AS cnt, AVG(amount) AS av
                          FROM ledger_entry
                         WHERE account_id IN (SELECT account_id FROM account
                                               WHERE account_type = 'C' AND currency_code = 'TRY'
                                                 AND status = 'A' AND ORA_HASH(account_id, 499, 11) = 5)
                           AND dc_flag = 'D'
                           AND entry_at >= ADD_MONTHS(v_date, -12) AND entry_at < v_date
                         GROUP BY account_id) h
                    ON h.account_id = a.account_id
                 WHERE h.cnt >= 40 AND h.av <= 7500
                   AND a.balance >= 150000
                   AND a.opened_at < ADD_MONTHS(v_date, -12)
                 ORDER BY ORA_HASH(a.account_id, 4294967295, 31))
         WHERE ROWNUM <= 2;

        IF v_dorm.COUNT < 27 OR v_rich.COUNT < 2 THEN
            RAISE_APPLICATION_ERROR(c_err_pool, 'Yeterli uygun hesap bulunamadı: uyuyan ' || v_dorm.COUNT ||
                                    '/27, hareketli ' || v_rich.COUNT || '/2');
        END IF;

        -- S1: bölünmüş nakit yatırma
        reg('S1_STRUCT_1', 'AML-S1A-', 'STRUCTURING', 'DEPOSITOR', 'Y', nxt, '24 saatte 5 yatırma, hepsi 75.000 altında');
        reg('S1_STRUCT_2', 'AML-S1B-', 'STRUCTURING', 'DEPOSITOR', 'Y', nxt, '24 saatte 4 yatırma, hepsi 75.000 altında');
        reg('S1_TRAP',     'AML-S1T-', 'STRUCTURING', 'TRAP',      'N', nxt, 'Tuzak: yalnız 2 yatırma (en az 3 gerekir)');

        -- S2: döngüsel havale
        reg('S2_RING_4', 'AML-S2A-', 'CIRCULAR', 'RING_1', 'Y', nxt, 'Halka 4: A->B->C->D->A, 300.000 -> 291.000');
        reg('S2_RING_4', 'AML-S2A-', 'CIRCULAR', 'RING_2', 'N', nxt, 'Halka 4 üyesi');
        reg('S2_RING_4', 'AML-S2A-', 'CIRCULAR', 'RING_3', 'N', nxt, 'Halka 4 üyesi');
        reg('S2_RING_4', 'AML-S2A-', 'CIRCULAR', 'RING_4', 'N', nxt, 'Halka 4 üyesi');
        reg('S2_RING_3', 'AML-S2B-', 'CIRCULAR', 'RING_1', 'Y', nxt, 'Halka 3: A->B->C->A, 250.000 -> 240.000');
        reg('S2_RING_3', 'AML-S2B-', 'CIRCULAR', 'RING_2', 'N', nxt, 'Halka 3 üyesi');
        reg('S2_RING_3', 'AML-S2B-', 'CIRCULAR', 'RING_3', 'N', nxt, 'Halka 3 üyesi');

        -- S3: geçiş (mule) hesapları: kaynak -> mule -> 6 / 5 alıcı
        reg('S3_MULE_1', 'AML-S3A-', 'PASS_THROUGH', 'MULE',   'Y', nxt, '200.000 girer, 6 hesaba 31.000 çıkar (%93)');
        reg('S3_MULE_1', 'AML-S3A-', 'PASS_THROUGH', 'SOURCE', 'N', nxt, 'Mule 1 kaynağı');
        FOR i IN 1 .. 6 LOOP
            reg('S3_MULE_1', 'AML-S3A-', 'PASS_THROUGH', 'RECIPIENT_' || i, 'N', nxt, 'Mule 1 alıcısı');
        END LOOP;
        reg('S3_MULE_2', 'AML-S3B-', 'PASS_THROUGH', 'MULE',   'Y', nxt, '180.000 girer, 5 hesaba 33.000 çıkar (%91,7)');
        reg('S3_MULE_2', 'AML-S3B-', 'PASS_THROUGH', 'SOURCE', 'N', nxt, 'Mule 2 kaynağı');
        FOR i IN 1 .. 5 LOOP
            reg('S3_MULE_2', 'AML-S3B-', 'PASS_THROUGH', 'RECIPIENT_' || i, 'N', nxt, 'Mule 2 alıcısı');
        END LOOP;

        -- S4: profil dışı tutar: hareketli hesap + alıcı (alıcı uyuyan havuzdan)
        reg('S4_PROFILE_1', 'AML-S4A-', 'PROFILE', 'SPENDER',  'Y', v_rich(1), 'Maaşlı hesap: tek havale 120.000');
        reg('S4_PROFILE_1', 'AML-S4A-', 'PROFILE', 'RECEIVER', 'N', nxt,       'S4-1 alıcısı');
        reg('S4_PROFILE_2', 'AML-S4B-', 'PROFILE', 'SPENDER',  'Y', v_rich(2), 'Maaşlı hesap: tek havale 90.000');
        reg('S4_PROFILE_2', 'AML-S4B-', 'PROFILE', 'RECEIVER', 'N', nxt,       'S4-2 alıcısı');
        DBMS_OUTPUT.PUT_LINE('Senaryo hesapları seçildi ve AML_SCENARIO''ya yazıldı.');
    ELSE
        DBMS_OUTPUT.PUT_LINE('Senaryo hesapları zaten kayıtlı, AML_SCENARIO''dan okunacak.');
    END IF;

    -- -----------------------------------------------------------------
    -- 2) İşlemler (sabit referanslar: ikinci çalıştırmada yenisi açılmaz)
    -- -----------------------------------------------------------------

    -- S1: eşik 75.000; hepsi 67.500 (eşiğin %90'ı) ile 75.000 arasında
    dep('AML-S1A-D1', acc('S1_STRUCT_1', 'DEPOSITOR'), 74000, 'AML S1 bölünmüş yatırma');
    dep('AML-S1A-D2', acc('S1_STRUCT_1', 'DEPOSITOR'), 73500, 'AML S1 bölünmüş yatırma');
    dep('AML-S1A-D3', acc('S1_STRUCT_1', 'DEPOSITOR'), 72000, 'AML S1 bölünmüş yatırma');
    dep('AML-S1A-D4', acc('S1_STRUCT_1', 'DEPOSITOR'), 74900, 'AML S1 bölünmüş yatırma');
    dep('AML-S1A-D5', acc('S1_STRUCT_1', 'DEPOSITOR'), 71000, 'AML S1 bölünmüş yatırma');
    dep('AML-S1B-D1', acc('S1_STRUCT_2', 'DEPOSITOR'), 69000, 'AML S1 bölünmüş yatırma');
    dep('AML-S1B-D2', acc('S1_STRUCT_2', 'DEPOSITOR'), 70000, 'AML S1 bölünmüş yatırma');
    dep('AML-S1B-D3', acc('S1_STRUCT_2', 'DEPOSITOR'), 68500, 'AML S1 bölünmüş yatırma');
    dep('AML-S1B-D4', acc('S1_STRUCT_2', 'DEPOSITOR'), 73000, 'AML S1 bölünmüş yatırma');
    dep('AML-S1T-D1', acc('S1_TRAP', 'TRAP'), 74000, 'AML S1 tuzak');
    dep('AML-S1T-D2', acc('S1_TRAP', 'TRAP'), 73000, 'AML S1 tuzak');

    -- S2: halka 4. A'ya 300.000 yatırılır (eşiğin üstünde: tek büyük yatırma, S1 bandında değil)
    dep('AML-S2A-DEP', acc('S2_RING_4', 'RING_1'), 300000, 'AML S2 başlangıç parası');
    xfer('AML-S2A-T1', acc('S2_RING_4', 'RING_1'), acc('S2_RING_4', 'RING_2'), 300000, 'MOBILE', 'AML S2 halka');
    xfer('AML-S2A-T2', acc('S2_RING_4', 'RING_2'), acc('S2_RING_4', 'RING_3'), 297000, 'MOBILE', 'AML S2 halka');
    xfer('AML-S2A-T3', acc('S2_RING_4', 'RING_3'), acc('S2_RING_4', 'RING_4'), 294000, 'MOBILE', 'AML S2 halka');
    xfer('AML-S2A-T4', acc('S2_RING_4', 'RING_4'), acc('S2_RING_4', 'RING_1'), 291000, 'MOBILE', 'AML S2 halka');
    -- halka 3
    dep('AML-S2B-DEP', acc('S2_RING_3', 'RING_1'), 250000, 'AML S2 başlangıç parası');
    xfer('AML-S2B-T1', acc('S2_RING_3', 'RING_1'), acc('S2_RING_3', 'RING_2'), 250000, 'INTERNET', 'AML S2 halka');
    xfer('AML-S2B-T2', acc('S2_RING_3', 'RING_2'), acc('S2_RING_3', 'RING_3'), 245000, 'INTERNET', 'AML S2 halka');
    xfer('AML-S2B-T3', acc('S2_RING_3', 'RING_3'), acc('S2_RING_3', 'RING_1'), 240000, 'INTERNET', 'AML S2 halka');

    -- S3: kaynağa yatırma, kaynaktan mule'a büyük havale, mule'dan farklı alıcılara dağıtım
    dep('AML-S3A-DEP', acc('S3_MULE_1', 'SOURCE'), 200000, 'AML S3 kaynak parası');
    xfer('AML-S3A-IN', acc('S3_MULE_1', 'SOURCE'), acc('S3_MULE_1', 'MULE'), 200000, 'MOBILE', 'AML S3 büyük giriş');
    FOR i IN 1 .. 6 LOOP
        xfer('AML-S3A-O' || i, acc('S3_MULE_1', 'MULE'), acc('S3_MULE_1', 'RECIPIENT_' || i), 31000, 'MOBILE', 'AML S3 dağıtım');
    END LOOP;
    dep('AML-S3B-DEP', acc('S3_MULE_2', 'SOURCE'), 180000, 'AML S3 kaynak parası');
    xfer('AML-S3B-IN', acc('S3_MULE_2', 'SOURCE'), acc('S3_MULE_2', 'MULE'), 180000, 'INTERNET', 'AML S3 büyük giriş');
    FOR i IN 1 .. 5 LOOP
        xfer('AML-S3B-O' || i, acc('S3_MULE_2', 'MULE'), acc('S3_MULE_2', 'RECIPIENT_' || i), 33000, 'INTERNET', 'AML S3 dağıtım');
    END LOOP;

    -- S4: geçmişi ~5.000 TL'lik hareketlerden oluşan hesaplardan tek büyük havale
    xfer('AML-S4A-T1', acc('S4_PROFILE_1', 'SPENDER'), acc('S4_PROFILE_1', 'RECEIVER'), 120000, 'INTERNET', 'AML S4 profil dışı');
    xfer('AML-S4B-T1', acc('S4_PROFILE_2', 'SPENDER'), acc('S4_PROFILE_2', 'RECEIVER'),  90000, 'MOBILE',   'AML S4 profil dışı');

    COMMIT;

    SELECT COUNT(*) INTO v_after FROM txn WHERE txn_ref LIKE 'AML-%';
    DBMS_OUTPUT.PUT_LINE('AML işlemleri: önce ' || v_before || ', sonra ' || v_after ||
                         ', bu çalıştırmada yeni ' || (v_after - v_before));
    SELECT MIN(planted_date) INTO v_date FROM aml_scenario;
    DBMS_OUTPUT.PUT_LINE('Senaryo tarihi: ' || TO_CHAR(v_date, 'YYYY-MM-DD'));
END;
/

SET LINESIZE 120 PAGESIZE 100
COLUMN scenario_code FORMAT A14
COLUMN role          FORMAT A12
COLUMN rule_code     FORMAT A13
COLUMN expected_alert HEADING 'EXP' FORMAT A3
SELECT scenario_code, role, account_id, rule_code, expected_alert
  FROM aml_scenario
 ORDER BY scenario_code, role;
