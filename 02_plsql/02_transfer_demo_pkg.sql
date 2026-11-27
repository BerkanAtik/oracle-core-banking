-- =====================================================================
-- TRANSFER_DEMO_PKG: eşzamanlılık hatalarını göstermek için BİLEREK
-- yanlış yazılmış iki havale. Yalnız tests/concurrency testinde kullanılır.
-- Doğru sürüm: TRANSFER_PKG.transfer
--
--   transfer_no_lock        kilitsiz oku-hesapla-yaz   -> kaybolan güncelleme
--   transfer_unordered_lock kilitler gönderen->alıcı   -> deadlock (ORA-00060)
--
-- p_think_ms: okuma ile yazma arasındaki süre (gerçek uygulamada iş
-- kuralları, ağ gecikmesi). Çakışmayı görünür kılmak için.
-- =====================================================================

CREATE OR REPLACE PACKAGE transfer_demo_pkg AS

    PROCEDURE transfer_no_lock (
        p_txn_ref         IN txn.txn_ref%TYPE,
        p_from_account_id IN account.account_id%TYPE,
        p_to_account_id   IN account.account_id%TYPE,
        p_amount          IN txn.amount%TYPE,
        p_think_ms        IN PLS_INTEGER DEFAULT 10
    );

    PROCEDURE transfer_unordered_lock (
        p_txn_ref         IN txn.txn_ref%TYPE,
        p_from_account_id IN account.account_id%TYPE,
        p_to_account_id   IN account.account_id%TYPE,
        p_amount          IN txn.amount%TYPE,
        p_think_ms        IN PLS_INTEGER DEFAULT 10
    );

END transfer_demo_pkg;
/

CREATE OR REPLACE PACKAGE BODY transfer_demo_pkg AS

    PROCEDURE check_transfer (p_from IN account%ROWTYPE, p_to IN account%ROWTYPE,
                              p_amount IN NUMBER) IS
    BEGIN
        IF p_from.status <> 'A' OR p_to.status <> 'A' THEN
            RAISE_APPLICATION_ERROR(transfer_pkg.c_err_not_active, 'Hesap aktif değil');
        END IF;
        IF p_from.currency_code <> p_to.currency_code THEN
            RAISE_APPLICATION_ERROR(transfer_pkg.c_err_currency, 'Para birimleri farklı');
        END IF;
        IF p_from.balance < p_amount THEN
            RAISE_APPLICATION_ERROR(transfer_pkg.c_err_funds, 'Yetersiz bakiye');
        END IF;
    END check_transfer;

    -- Muhasebe kaydı her iki sürümde de doğru yazılır; bozulan yalnız
    -- ACCOUNT.balance olur. Mutabakat sorgusu farkı böyle yakalar.
    PROCEDURE write_txn (p_txn_ref IN VARCHAR2, p_from IN account%ROWTYPE,
                         p_to IN account%ROWTYPE, p_amount IN NUMBER) IS
        v_txn_id txn.txn_id%TYPE;
    BEGIN
        INSERT INTO txn (txn_ref, txn_type, channel, amount, currency_code, description)
        VALUES (p_txn_ref, 'TRANSFER', 'MOBILE', p_amount, p_from.currency_code, 'Eşzamanlılık testi')
        RETURNING txn_id INTO v_txn_id;

        INSERT INTO ledger_entry (txn_id, account_id, dc_flag, amount, currency_code)
        VALUES (v_txn_id, p_from.account_id, 'D', p_amount, p_from.currency_code);
        INSERT INTO ledger_entry (txn_id, account_id, dc_flag, amount, currency_code)
        VALUES (v_txn_id, p_to.account_id, 'C', p_amount, p_to.currency_code);
    END write_txn;

    -- HATA: bakiye kilitsiz okunur, uygulamada hesaplanır, mutlak değer
    -- olarak geri yazılır. İki oturum aynı eski bakiyeyi okursa ikincinin
    -- yazdığı, birincinin yazdığını ezer: para kaybolur ya da yoktan çıkar.
    PROCEDURE transfer_no_lock (
        p_txn_ref         IN txn.txn_ref%TYPE,
        p_from_account_id IN account.account_id%TYPE,
        p_to_account_id   IN account.account_id%TYPE,
        p_amount          IN txn.amount%TYPE,
        p_think_ms        IN PLS_INTEGER DEFAULT 10
    ) IS
        v_from account%ROWTYPE;
        v_to   account%ROWTYPE;
    BEGIN
        SELECT * INTO v_from FROM account WHERE account_id = p_from_account_id;
        SELECT * INTO v_to   FROM account WHERE account_id = p_to_account_id;
        check_transfer(v_from, v_to, p_amount);

        DBMS_SESSION.SLEEP(p_think_ms / 1000);

        -- Yazma sırası küçük id'den büyüğe: bu sürümde deadlock değil yalnız
        -- kaybolan güncelleme görünsün
        IF v_from.account_id < v_to.account_id THEN
            UPDATE account SET balance = v_from.balance - p_amount WHERE account_id = v_from.account_id;
            UPDATE account SET balance = v_to.balance   + p_amount WHERE account_id = v_to.account_id;
        ELSE
            UPDATE account SET balance = v_to.balance   + p_amount WHERE account_id = v_to.account_id;
            UPDATE account SET balance = v_from.balance - p_amount WHERE account_id = v_from.account_id;
        END IF;
        write_txn(p_txn_ref, v_from, v_to, p_amount);
    END transfer_no_lock;

    -- HATA: kilit var ama sıra yok. A->B önce A'yı, B->A önce B'yi kilitler;
    -- ikisi de diğerinin kilidini bekler. Oracle birini ORA-00060 ile durdurur.
    PROCEDURE transfer_unordered_lock (
        p_txn_ref         IN txn.txn_ref%TYPE,
        p_from_account_id IN account.account_id%TYPE,
        p_to_account_id   IN account.account_id%TYPE,
        p_amount          IN txn.amount%TYPE,
        p_think_ms        IN PLS_INTEGER DEFAULT 10
    ) IS
        v_from account%ROWTYPE;
        v_to   account%ROWTYPE;
    BEGIN
        SELECT * INTO v_from FROM account WHERE account_id = p_from_account_id FOR UPDATE;
        DBMS_SESSION.SLEEP(p_think_ms / 1000);
        SELECT * INTO v_to   FROM account WHERE account_id = p_to_account_id   FOR UPDATE;
        check_transfer(v_from, v_to, p_amount);

        UPDATE account SET balance = balance - p_amount WHERE account_id = v_from.account_id;
        UPDATE account SET balance = balance + p_amount WHERE account_id = v_to.account_id;
        write_txn(p_txn_ref, v_from, v_to, p_amount);
    END transfer_unordered_lock;

END transfer_demo_pkg;
/

SHOW ERRORS PACKAGE BODY transfer_demo_pkg
