-- =====================================================================
-- TRANSFER_PKG: para yatırma ve hesaplar arası havale
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE olduğu için
-- istenildiği kadar yeniden çalıştırılabilir.
--
-- Kurallar:
--   * Her işlem TXN'e bir başlık, LEDGER_ENTRY'ye en az bir D ve bir C yazar;
--     D toplamı = C toplamı.
--   * Prosedürler COMMIT yapmaz; işlemi çağıran bitirir (COMMIT/ROLLBACK).
--     Hata olursa prosedür kendi yaptığını savepoint'e geri alır.
--   * Aynı txn_ref ikinci kez gelirse yeni işlem açılmaz, ilk işlemin id'si
--     döner (idempotency).
--   * Hesap satırları SELECT ... FOR UPDATE ile, her zaman küçük
--     account_id'den büyüğe doğru kilitlenir (deadlock önleme).
-- =====================================================================

CREATE OR REPLACE PACKAGE transfer_pkg AS

    -- Çağıranın yakalayabileceği hata kodları
    c_err_amount       CONSTANT PLS_INTEGER := -20001;   -- tutar geçersiz
    c_err_not_found    CONSTANT PLS_INTEGER := -20002;   -- hesap yok
    c_err_not_active   CONSTANT PLS_INTEGER := -20003;   -- hesap aktif değil
    c_err_currency     CONSTANT PLS_INTEGER := -20004;   -- para birimleri farklı
    c_err_funds        CONSTANT PLS_INTEGER := -20005;   -- yetersiz bakiye
    c_err_same_account CONSTANT PLS_INTEGER := -20006;   -- gönderen = alıcı
    c_err_gl_missing   CONSTANT PLS_INTEGER := -20007;   -- iç hesap tanımlı değil

    -- Şubede nakit yatırma: kasa (GL 100) borçlanır, müşteri hesabı alacaklanır
    PROCEDURE deposit (
        p_txn_ref     IN  txn.txn_ref%TYPE,
        p_account_id  IN  account.account_id%TYPE,
        p_amount      IN  txn.amount%TYPE,
        p_channel     IN  txn.channel%TYPE     DEFAULT 'BRANCH',
        p_description IN  txn.description%TYPE DEFAULT NULL,
        p_txn_id      OUT txn.txn_id%TYPE
    );

    -- Havale: gönderen hesap borçlanır, alıcı hesap alacaklanır
    PROCEDURE transfer (
        p_txn_ref         IN  txn.txn_ref%TYPE,
        p_from_account_id IN  account.account_id%TYPE,
        p_to_account_id   IN  account.account_id%TYPE,
        p_amount          IN  txn.amount%TYPE,
        p_channel         IN  txn.channel%TYPE     DEFAULT 'MOBILE',
        p_description     IN  txn.description%TYPE DEFAULT NULL,
        p_txn_id          OUT txn.txn_id%TYPE
    );

END transfer_pkg;
/

CREATE OR REPLACE PACKAGE BODY transfer_pkg AS

    c_gl_cash CONSTANT gl_account.gl_code%TYPE := '100';   -- Kasa

    -- ---------------------------------------------------------------
    -- Yardımcılar (pakete özel, dışarıdan çağrılamaz)
    -- ---------------------------------------------------------------

    -- Bu referansla işlem daha önce yapıldıysa id'sini, yapılmadıysa NULL döndürür
    FUNCTION find_txn (p_txn_ref IN txn.txn_ref%TYPE) RETURN txn.txn_id%TYPE IS
        v_txn_id txn.txn_id%TYPE;
    BEGIN
        SELECT txn_id INTO v_txn_id FROM txn WHERE txn_ref = p_txn_ref;
        RETURN v_txn_id;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RETURN NULL;
    END find_txn;

    -- Parametrelerde NUMBER(18,2) sınırı uygulanmaz: 10.555 gelirse tabloya
    -- sessizce 10.56 yazılırdı. Bu yüzden kuruş hanesini burada denetliyoruz.
    PROCEDURE check_amount (p_amount IN NUMBER) IS
    BEGIN
        IF p_amount IS NULL OR p_amount <= 0 OR p_amount <> ROUND(p_amount, 2) THEN
            RAISE_APPLICATION_ERROR(c_err_amount, 'Tutar geçersiz: ' || p_amount);
        END IF;
    END check_amount;

    -- Hesap satırını kilitleyerek okur; başka oturum kilitliyse bekler
    FUNCTION lock_account (p_account_id IN account.account_id%TYPE) RETURN account%ROWTYPE IS
        v_acc account%ROWTYPE;
    BEGIN
        SELECT * INTO v_acc
          FROM account
         WHERE account_id = p_account_id
           FOR UPDATE;
        RETURN v_acc;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(c_err_not_found, 'Hesap bulunamadı: ' || p_account_id);
    END lock_account;

    PROCEDURE check_active (p_acc IN account%ROWTYPE) IS
    BEGIN
        IF p_acc.status <> 'A' THEN
            RAISE_APPLICATION_ERROR(c_err_not_active,
                'Hesap aktif değil: ' || p_acc.account_id || ' (durum ' || p_acc.status || ')');
        END IF;
    END check_active;

    -- İç hesabı (ör. kasa) kilitleyerek okur
    FUNCTION lock_gl (p_gl_code  IN gl_account.gl_code%TYPE,
                      p_currency IN gl_account.currency_code%TYPE) RETURN gl_account%ROWTYPE IS
        v_gl gl_account%ROWTYPE;
    BEGIN
        SELECT * INTO v_gl
          FROM gl_account
         WHERE gl_code = p_gl_code
           AND currency_code = p_currency
           AND is_active = 'Y'
           FOR UPDATE;
        RETURN v_gl;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(c_err_gl_missing,
                'İç hesap tanımlı değil: ' || p_gl_code || ' ' || p_currency);
    END lock_gl;

    -- İşlem başlığını yazar, yeni txn_id'yi döndürür
    FUNCTION create_txn (p_txn_ref     IN txn.txn_ref%TYPE,
                         p_txn_type    IN txn.txn_type%TYPE,
                         p_channel     IN txn.channel%TYPE,
                         p_amount      IN txn.amount%TYPE,
                         p_currency    IN txn.currency_code%TYPE,
                         p_description IN txn.description%TYPE) RETURN txn.txn_id%TYPE IS
        v_txn_id txn.txn_id%TYPE;
    BEGIN
        INSERT INTO txn (txn_ref, txn_type, channel, amount, currency_code, description)
        VALUES (p_txn_ref, p_txn_type, p_channel, p_amount, p_currency, p_description)
        RETURNING txn_id INTO v_txn_id;
        RETURN v_txn_id;
    END create_txn;

    -- Tek muhasebe satırı yazar (müşteri hesabı ya da iç hesap, biri NULL)
    PROCEDURE add_entry (p_txn_id        IN ledger_entry.txn_id%TYPE,
                         p_account_id    IN ledger_entry.account_id%TYPE,
                         p_gl_account_id IN ledger_entry.gl_account_id%TYPE,
                         p_dc_flag       IN ledger_entry.dc_flag%TYPE,
                         p_amount        IN ledger_entry.amount%TYPE,
                         p_currency      IN ledger_entry.currency_code%TYPE) IS
    BEGIN
        INSERT INTO ledger_entry (txn_id, account_id, gl_account_id, dc_flag, amount, currency_code)
        VALUES (p_txn_id, p_account_id, p_gl_account_id, p_dc_flag, p_amount, p_currency);
    END add_entry;

    -- ---------------------------------------------------------------
    -- Para yatırma
    -- ---------------------------------------------------------------
    PROCEDURE deposit (
        p_txn_ref     IN  txn.txn_ref%TYPE,
        p_account_id  IN  account.account_id%TYPE,
        p_amount      IN  txn.amount%TYPE,
        p_channel     IN  txn.channel%TYPE     DEFAULT 'BRANCH',
        p_description IN  txn.description%TYPE DEFAULT NULL,
        p_txn_id      OUT txn.txn_id%TYPE
    ) IS
        v_acc account%ROWTYPE;
        v_gl  gl_account%ROWTYPE;
    BEGIN
        SAVEPOINT before_deposit;

        -- Aynı istek ikinci kez geldiyse ilk işlemi döndür
        p_txn_id := find_txn(p_txn_ref);
        IF p_txn_id IS NOT NULL THEN
            RETURN;
        END IF;

        check_amount(p_amount);

        -- Kilit sırası: önce müşteri hesabı, sonra iç hesap
        v_acc := lock_account(p_account_id);
        check_active(v_acc);
        v_gl := lock_gl(c_gl_cash, v_acc.currency_code);

        p_txn_id := create_txn(p_txn_ref, 'DEPOSIT', p_channel, p_amount,
                               v_acc.currency_code, p_description);

        add_entry(p_txn_id, NULL, v_gl.gl_account_id, 'D', p_amount, v_acc.currency_code);   -- kasaya para girdi
        add_entry(p_txn_id, v_acc.account_id, NULL, 'C', p_amount, v_acc.currency_code);    -- bankanın müşteriye borcu arttı

        UPDATE gl_account SET balance = balance + p_amount WHERE gl_account_id = v_gl.gl_account_id;
        UPDATE account    SET balance = balance + p_amount WHERE account_id    = v_acc.account_id;

    EXCEPTION
        WHEN DUP_VAL_ON_INDEX THEN
            -- Aynı txn_ref'i başka oturum biz beklerken işledi
            ROLLBACK TO before_deposit;
            p_txn_id := find_txn(p_txn_ref);
            IF p_txn_id IS NULL THEN
                RAISE;
            END IF;
        WHEN OTHERS THEN
            ROLLBACK TO before_deposit;
            RAISE;
    END deposit;

    -- ---------------------------------------------------------------
    -- Havale
    -- ---------------------------------------------------------------
    PROCEDURE transfer (
        p_txn_ref         IN  txn.txn_ref%TYPE,
        p_from_account_id IN  account.account_id%TYPE,
        p_to_account_id   IN  account.account_id%TYPE,
        p_amount          IN  txn.amount%TYPE,
        p_channel         IN  txn.channel%TYPE     DEFAULT 'MOBILE',
        p_description     IN  txn.description%TYPE DEFAULT NULL,
        p_txn_id          OUT txn.txn_id%TYPE
    ) IS
        v_first  account%ROWTYPE;
        v_second account%ROWTYPE;
        v_from   account%ROWTYPE;
        v_to     account%ROWTYPE;
    BEGIN
        SAVEPOINT before_transfer;

        p_txn_id := find_txn(p_txn_ref);
        IF p_txn_id IS NOT NULL THEN
            RETURN;
        END IF;

        check_amount(p_amount);

        IF p_from_account_id = p_to_account_id THEN
            RAISE_APPLICATION_ERROR(c_err_same_account,
                'Gönderen ve alıcı aynı hesap: ' || p_from_account_id);
        END IF;

        -- Kilitler her zaman küçük id'den büyüğe alınır. A->B ve B->A
        -- havaleleri aynı anda gelse de ikisi de önce aynı satırı ister,
        -- biri bekler; birbirini sonsuza kadar bekleme (deadlock) olmaz.
        v_first  := lock_account(LEAST(p_from_account_id, p_to_account_id));
        v_second := lock_account(GREATEST(p_from_account_id, p_to_account_id));

        IF v_first.account_id = p_from_account_id THEN
            v_from := v_first;
            v_to   := v_second;
        ELSE
            v_from := v_second;
            v_to   := v_first;
        END IF;

        -- Denetimler kilitten SONRA yapılır: okuduğumuz bakiye artık değişemez
        check_active(v_from);
        check_active(v_to);

        IF v_from.currency_code <> v_to.currency_code THEN
            RAISE_APPLICATION_ERROR(c_err_currency,
                'Para birimleri farklı: ' || v_from.currency_code || ' -> ' || v_to.currency_code);
        END IF;

        IF v_from.balance < p_amount THEN
            RAISE_APPLICATION_ERROR(c_err_funds,
                'Yetersiz bakiye: hesap ' || v_from.account_id ||
                ', bakiye ' || v_from.balance || ', istenen ' || p_amount);
        END IF;

        p_txn_id := create_txn(p_txn_ref, 'TRANSFER', p_channel, p_amount,
                               v_from.currency_code, p_description);

        add_entry(p_txn_id, v_from.account_id, NULL, 'D', p_amount, v_from.currency_code);   -- gönderenin bakiyesi azalır
        add_entry(p_txn_id, v_to.account_id,   NULL, 'C', p_amount, v_to.currency_code);     -- alıcının bakiyesi artar

        UPDATE account SET balance = balance - p_amount WHERE account_id = v_from.account_id;
        UPDATE account SET balance = balance + p_amount WHERE account_id = v_to.account_id;

    EXCEPTION
        WHEN DUP_VAL_ON_INDEX THEN
            ROLLBACK TO before_transfer;
            p_txn_id := find_txn(p_txn_ref);
            IF p_txn_id IS NULL THEN
                RAISE;
            END IF;
        WHEN OTHERS THEN
            ROLLBACK TO before_transfer;
            RAISE;
    END transfer;

END transfer_pkg;
/

SHOW ERRORS PACKAGE transfer_pkg
SHOW ERRORS PACKAGE BODY transfer_pkg
