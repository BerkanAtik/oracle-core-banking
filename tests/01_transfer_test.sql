-- =====================================================================
-- TRANSFER_PKG elle testi
-- Önce 02_plsql/01_transfer_pkg.sql kurulmuş olmalı.
-- Yeniden çalıştırılabilir: test müşteri/hesapları yoksa eklenir; aynı
-- txn_ref'ler ikinci çalıştırmada yeni işlem açmaz (idempotency).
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

    PROCEDURE expect_error (p_label IN VARCHAR2) IS
    BEGIN
        DBMS_OUTPUT.PUT_LINE('  [TAMAM] ' || p_label || ' -> ' || SQLERRM);
    END expect_error;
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
    EXCEPTION WHEN OTHERS THEN expect_error('Yetersiz bakiye');
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-SAME', v_a1, v_a1, 10, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] aynı hesaba havale geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Aynı hesap');
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-CUR', v_a1, v_a3, 10, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] TRY -> USD havale geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Para birimi farklı');
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-CENT', v_a1, v_a2, 10.555, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] 3 haneli kuruş geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Kuruş hanesi');
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-NEG', v_a1, v_a2, -5, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] eksi tutar geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Eksi tutar');
    END;

    BEGIN
        transfer_pkg.transfer('TEST-ERR-NOACC', v_a1, -1, 10, p_txn_id => v_txn);
        DBMS_OUTPUT.PUT_LINE('  [HATA] olmayan hesaba havale geçti');
    EXCEPTION WHEN OTHERS THEN expect_error('Olmayan hesap');
    END;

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
