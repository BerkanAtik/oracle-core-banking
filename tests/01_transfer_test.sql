-- =====================================================================
-- TRANSFER_PKG elle testi
-- Önce 02_plsql/01_transfer_pkg.sql kurulmuş olmalı.
-- Yeniden çalıştırılabilir: test müşteri/hesapları yoksa eklenir; aynı
-- txn_ref'ler ikinci çalıştırmada yeni işlem açmaz (idempotency).
-- Çıktıda hiç [HATA] olmamalı. Beklenen hatalarda hata kodu da denetlenir.
-- Kimlik no ve IBAN'lar sahtedir.
-- =====================================================================

SET SERVEROUTPUT ON

-- 1) Test müşterileri (yoksa)
INSERT INTO customer (national_id, first_name, last_name, birth_date, branch_id)
SELECT '10000000146', 'Deneme', 'Bir', DATE '1990-01-01', b.branch_id
  FROM branch b
 WHERE b.branch_code = '0001'
   AND NOT EXISTS (SELECT 1 FROM customer WHERE national_id = '10000000146');

INSERT INTO customer (national_id, first_name, last_name, birth_date, branch_id)
SELECT '10000000214', 'Deneme', 'İki', DATE '1992-05-15', b.branch_id
  FROM branch b
 WHERE b.branch_code = '0003'
   AND NOT EXISTS (SELECT 1 FROM customer WHERE national_id = '10000000214');

-- 2) Test hesapları (yoksa): iki TRY, bir USD
INSERT INTO account (iban, customer_id, branch_id, currency_code, account_type)
SELECT 'TR000000000000000000000001', c.customer_id, c.branch_id, 'TRY', 'C'
  FROM customer c
 WHERE c.national_id = '10000000146'
   AND NOT EXISTS (SELECT 1 FROM account WHERE iban = 'TR000000000000000000000001');

INSERT INTO account (iban, customer_id, branch_id, currency_code, account_type)
SELECT 'TR000000000000000000000002', c.customer_id, c.branch_id, 'TRY', 'C'
  FROM customer c
 WHERE c.national_id = '10000000214'
   AND NOT EXISTS (SELECT 1 FROM account WHERE iban = 'TR000000000000000000000002');

INSERT INTO account (iban, customer_id, branch_id, currency_code, account_type)
SELECT 'TR000000000000000000000003', c.customer_id, c.branch_id, 'USD', 'C'
  FROM customer c
 WHERE c.national_id = '10000000214'
   AND NOT EXISTS (SELECT 1 FROM account WHERE iban = 'TR000000000000000000000003');

COMMIT;

-- 3) İşlemler
DECLARE
    v_a1   account.account_id%TYPE;   -- Deneme Bir, TRY
    v_a2   account.account_id%TYPE;   -- Deneme İki, TRY
    v_a3   account.account_id%TYPE;   -- Deneme İki, USD
    v_txn  txn.txn_id%TYPE;
    v_txn2 txn.txn_id%TYPE;
    v_orig txn.txn_id%TYPE;
    v_x1   txn.txn_id%TYPE;
    v_x2   txn.txn_id%TYPE;
    v_b1   account.balance%TYPE;      -- işlemlerden önceki bakiyeler
    v_b2   account.balance%TYPE;
    v_c1   account.balance%TYPE;      -- işlemlerden sonraki bakiyeler
    v_c2   account.balance%TYPE;
    v_st   txn.status%TYPE;
    v_tag  VARCHAR2(17) := TO_CHAR(SYSTIMESTAMP, 'YYYYMMDDHH24MISSFF3');

    -- Beklenen hata geldi mi? Kod da tutmalı: başka bir hata TAMAM sayılmaz.
    PROCEDURE expect_error (p_label IN VARCHAR2, p_code IN PLS_INTEGER) IS
    BEGIN
        DBMS_OUTPUT.PUT_LINE('  ' || CASE WHEN SQLCODE = p_code THEN '[TAMAM] '
                                          ELSE '[HATA] beklenen ' || p_code || ', gelen: ' END
                             || p_label || ' -> ' || SQLERRM);
    END expect_error;

    PROCEDURE balances (p_1 OUT NUMBER, p_2 OUT NUMBER) IS
    BEGIN
        SELECT balance INTO p_1 FROM account WHERE account_id = v_a1;
        SELECT balance INTO p_2 FROM account WHERE account_id = v_a2;
    END balances;
BEGIN
    SELECT account_id INTO v_a1 FROM account WHERE iban = 'TR000000000000000000000001';
    SELECT account_id INTO v_a2 FROM account WHERE iban = 'TR000000000000000000000002';
    SELECT account_id INTO v_a3 FROM account WHERE iban = 'TR000000000000000000000003';

    DBMS_OUTPUT.PUT_LINE('Başarılı işlemler:');

    transfer_pkg.deposit('TEST-DEP-0001', v_a1, 5000, p_txn_id => v_txn);
    DBMS_OUTPUT.PUT_LINE('  Para yatırma 5000 TRY, txn_id = ' || v_txn);

    -- Aynı referans tekrar: yeni işlem açılmamalı, aynı id dönmeli
    transfer_pkg.deposit('TEST-DEP-0001', v_a1, 5000, p_txn_id => v_txn2);
    DBMS_OUTPUT.PUT_LINE('  Aynı referans tekrar, txn_id = ' || v_txn2 ||
                         CASE WHEN v_txn = v_txn2 THEN '  [TAMAM] tekrar işlenmedi'
                              ELSE '  [HATA] iki kez işlendi' END);

    transfer_pkg.transfer('TEST-TRF-0001', v_a1, v_a2, 1250.50,
                          p_description => 'Kira', p_txn_id => v_txn);
    DBMS_OUTPUT.PUT_LINE('  Havale 1250.50 TRY, txn_id = ' || v_txn);

    DBMS_OUTPUT.PUT_LINE('Reddedilmesi gereken işlemler:');

    BEGIN
        transfer_pkg.transfer('TEST-ERR-FUNDS', v_a1, v_a2, 1000000, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] yetersiz bakiye geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Yetersiz bakiye', transfer_pkg.c_err_funds);
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-SAME', v_a1, v_a1, 10, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] aynı hesaba havale geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Aynı hesap', transfer_pkg.c_err_same_account);
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-CUR', v_a1, v_a3, 10, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] TRY -> USD havale geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Para birimi farklı', transfer_pkg.c_err_currency);
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-CENT', v_a1, v_a2, 10.555, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] 3 haneli kuruş geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Kuruş hanesi', transfer_pkg.c_err_amount);
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-NEG', v_a1, v_a2, -5, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] eksi tutar geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Eksi tutar', transfer_pkg.c_err_amount);
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-NOACC', v_a1, -1, 10, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] olmayan hesaba havale geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Olmayan hesap', transfer_pkg.c_err_not_found);
    END;

    -- Kayıtlı bir referans farklı bir istekle gelirse "zaten yapıldı" denmez
    DBMS_OUTPUT.PUT_LINE('Aynı referans, farklı istek (reddedilmeli):');

    BEGIN
        transfer_pkg.transfer('TEST-TRF-0001', v_a1, v_a2, 999, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] farklı tutar kabul edildi');
    EXCEPTION WHEN OTHERS THEN expect_error('Farklı tutar', transfer_pkg.c_err_ref_conflict);
    END;

    BEGIN
        transfer_pkg.transfer('TEST-TRF-0001', v_a2, v_a1, 1250.50, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] ters yön kabul edildi');
    EXCEPTION WHEN OTHERS THEN expect_error('Ters yön', transfer_pkg.c_err_ref_conflict);
    END;

    BEGIN
        transfer_pkg.deposit('TEST-TRF-0001', v_a2, 1250.50, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] başka işlem türü kabul edildi');
    EXCEPTION WHEN OTHERS THEN expect_error('Başka işlem türü', transfer_pkg.c_err_ref_conflict);
    END;

    -- Ters kayıt: yanlış havale silinmez, satırları ters yönde yeniden yazılır
    DBMS_OUTPUT.PUT_LINE('Ters kayıt:');
    balances(v_b1, v_b2);
    transfer_pkg.transfer('TEST-TRF-0002', v_a1, v_a2, 100,
                          p_description => 'Yanlış alıcı', p_txn_id => v_orig);
    transfer_pkg.reverse_txn('TEST-REV-0002', v_orig, p_txn_id => v_txn);
    SELECT status INTO v_st FROM txn WHERE txn_id = v_orig;
    balances(v_c1, v_c2);
    DBMS_OUTPUT.PUT_LINE('  Havale ' || v_orig || ' iptal edildi, ters kayıt ' || v_txn
                         || ', asıl işlemin durumu ' || v_st
                         || CASE WHEN v_st = 'R' THEN '  [TAMAM]' ELSE '  [HATA]' END);
    DBMS_OUTPUT.PUT_LINE('  Bakiyeler havaleden önceki gibi: '
                         || CASE WHEN v_c1 = v_b1 AND v_c2 = v_b2 THEN '[TAMAM]' ELSE '[HATA]' END);

    transfer_pkg.reverse_txn('TEST-REV-0002', v_orig, p_txn_id => v_txn2);
    DBMS_OUTPUT.PUT_LINE('  Aynı iptal isteği tekrar, txn_id = ' || v_txn2 ||
                         CASE WHEN v_txn = v_txn2 THEN '  [TAMAM] tekrar işlenmedi'
                              ELSE '  [HATA] iki kez işlendi' END);

    BEGIN
        transfer_pkg.reverse_txn('TEST-REV-0002B', v_orig, p_txn_id => v_txn2);
        DBMS_OUTPUT.PUT_LINE('  [HATA] işlem ikinci kez iptal edildi');
    EXCEPTION WHEN OTHERS THEN expect_error('İkinci iptal, başka referans', transfer_pkg.c_err_not_reversible);
    END;

    BEGIN
        transfer_pkg.reverse_txn('TEST-REV-0002C', v_txn, p_txn_id => v_txn2);
        DBMS_OUTPUT.PUT_LINE('  [HATA] ters kaydın tersi yazıldı');
    EXCEPTION WHEN OTHERS THEN expect_error('Ters kaydın iptali', transfer_pkg.c_err_not_reversible);
    END;

    BEGIN
        SELECT txn_id INTO v_x1 FROM txn WHERE txn_ref = 'TEST-TRF-0001';
        transfer_pkg.reverse_txn('TEST-REV-0002', v_x1, p_txn_id => v_txn2);
        DBMS_OUTPUT.PUT_LINE('  [HATA] iptal referansı başka işlem için kabul edildi');
    EXCEPTION WHEN OTHERS THEN expect_error('İptal referansı başka işlemde', transfer_pkg.c_err_ref_conflict);
    END;

    BEGIN
        transfer_pkg.reverse_txn('TEST-ERR-NOTXN', -1, p_txn_id => v_txn2);
        DBMS_OUTPUT.PUT_LINE('  [HATA] olmayan işlem iptal edildi');
    EXCEPTION WHEN OTHERS THEN expect_error('Olmayan işlem', transfer_pkg.c_err_txn_not_found);
    END;

    -- Alıcı parayı harcadıysa iptal reddedilir (bakiye eksiye düşmez).
    -- Referanslar her çalıştırmada yeni; sonda iki işlem de iptal edilir,
    -- net etki 0.
    balances(v_b1, v_b2);
    transfer_pkg.transfer('TEST-T-' || v_tag || '-1', v_a1, v_a2, 50, p_txn_id => v_x1);
    balances(v_c1, v_c2);
    transfer_pkg.transfer('TEST-T-' || v_tag || '-2', v_a2, v_a1, v_c2, p_txn_id => v_x2);   -- alıcı hesap boşalır
    BEGIN
        transfer_pkg.reverse_txn('TEST-R-' || v_tag || '-1', v_x1, p_txn_id => v_txn2);
        DBMS_OUTPUT.PUT_LINE('  [HATA] harcanmış para geri alındı');
    EXCEPTION WHEN OTHERS THEN expect_error('Alıcıda para kalmamış', transfer_pkg.c_err_funds);
    END;
    transfer_pkg.reverse_txn('TEST-R-' || v_tag || '-2', v_x2, p_txn_id => v_txn2);
    transfer_pkg.reverse_txn('TEST-R-' || v_tag || '-1', v_x1, p_txn_id => v_txn2);
    balances(v_c1, v_c2);
    DBMS_OUTPUT.PUT_LINE('  Önce harcanan, sonra asıl havale iptal edildi; bakiyeler baştaki gibi: '
                         || CASE WHEN v_c1 = v_b1 AND v_c2 = v_b2 THEN '[TAMAM]' ELSE '[HATA]' END);

    COMMIT;
END;
/

-- 4) Sonuç: Deneme Bir 3749.50, Deneme İki (TRY) 1250.50, USD 0 olmalı
SELECT a.iban, c.first_name || ' ' || c.last_name AS customer_name,
       a.currency_code, a.balance
  FROM account a
  JOIN customer c ON c.customer_id = a.customer_id
 WHERE a.iban LIKE 'TR0000000000000000000000%'
 ORDER BY a.iban;
