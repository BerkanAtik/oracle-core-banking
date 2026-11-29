-- =====================================================================
-- TRANSFER_PKG: para yatırma, hesaplar arası havale ve ters kayıt
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE olduğu için
-- istenildiği kadar yeniden çalıştırılabilir.
--
-- Kurallar:
--   * Her işlem TXN'e bir başlık, LEDGER_ENTRY'ye en az bir D ve bir C yazar;
--     D toplamı = C toplamı.
--   * Prosedürler COMMIT yapmaz; işlemi çağıran bitirir (COMMIT/ROLLBACK).
--     Hata olursa prosedür kendi yaptığını savepoint'e geri alır.
--   * Aynı txn_ref ikinci kez gelirse yeni işlem açılmaz, ilk işlemin id'si
--     döner (idempotency). Referans aynı ama istek farklıysa (başka tutar,
--     başka hesap) reddedilir: farklı bir isteğe "yapıldı" denmemeli.
--   * Hesap satırları SELECT ... FOR UPDATE ile, her zaman küçük
--     account_id'den büyüğe doğru kilitlenir (deadlock önleme).
--   * Muhasebe kaydı silinmez ve değiştirilmez. Hatalı işlem ters kayıtla
--     (reverse_txn) iptal edilir: satırlar ters yönde yeniden yazılır.
-- =====================================================================

CREATE OR REPLACE PACKAGE transfer_pkg AS

    -- Çağıranın yakalayabileceği hata kodları
    c_err_amount         CONSTANT PLS_INTEGER := -20001;   -- tutar geçersiz
    c_err_not_found      CONSTANT PLS_INTEGER := -20002;   -- hesap yok
    c_err_not_active     CONSTANT PLS_INTEGER := -20003;   -- hesap aktif değil
    c_err_currency       CONSTANT PLS_INTEGER := -20004;   -- para birimleri farklı
    c_err_funds          CONSTANT PLS_INTEGER := -20005;   -- yetersiz bakiye
    c_err_same_account   CONSTANT PLS_INTEGER := -20006;   -- gönderen = alıcı
    c_err_gl_missing     CONSTANT PLS_INTEGER := -20007;   -- iç hesap tanımlı değil
    c_err_txn_not_found  CONSTANT PLS_INTEGER := -20008;   -- iptal edilecek işlem yok
    c_err_not_reversible CONSTANT PLS_INTEGER := -20009;   -- işlem iptal edilemez
    c_err_ref_conflict   CONSTANT PLS_INTEGER := -20010;   -- referans başka bir istekte kullanılmış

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

    -- Ters kayıt (reversal): tamamlanmış bir işlemi silmeden iptal eder.
    -- Asıl işlemin her muhasebe satırı ters yönde (D <-> C) yeniden yazılır,
    -- bakiyeler geri döner, asıl işlemin durumu 'R' olur. Ters kayıt bugünün
    -- tarihine yazılır: kapanmış günlerin özeti ve faiz tahakkuku değişmez.
    -- p_txn_ref ters kaydın kendi referansıdır (idempotency).
    PROCEDURE reverse_txn (
        p_txn_ref     IN  txn.txn_ref%TYPE,
        p_original_id IN  txn.txn_id%TYPE,
        p_channel     IN  txn.channel%TYPE     DEFAULT 'SYSTEM',
        p_description IN  txn.description%TYPE DEFAULT NULL,
        p_txn_id      OUT txn.txn_id%TYPE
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

    -- Referans daha önce kullanılmışsa, kayıtlı işlem bu istekle aynı mı?
    -- Tür, tutar ve hesaplar (borç ve alacak bacağı) tutmalı. Tutmuyorsa istek
    -- reddedilir: örneğin istemci aynı referansla başka bir tutar gönderdiyse
    -- "zaten yapıldı" cevabı yanlış olurdu.
    PROCEDURE check_same_request (p_txn_ref        IN txn.txn_ref%TYPE,
                                  p_txn_id         IN txn.txn_id%TYPE,
                                  p_txn_type       IN txn.txn_type%TYPE,
                                  p_amount         IN NUMBER,
                                  p_debit_account  IN account.account_id%TYPE,
                                  p_credit_account IN account.account_id%TYPE) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt
          FROM txn t
         WHERE t.txn_id   = p_txn_id
           AND t.txn_type = p_txn_type
           AND t.amount   = p_amount
           AND (p_debit_account IS NULL
                OR EXISTS (SELECT 1 FROM ledger_entry l
                            WHERE l.txn_id = t.txn_id AND l.dc_flag = 'D'
                              AND l.account_id = p_debit_account))
           AND (p_credit_account IS NULL
                OR EXISTS (SELECT 1 FROM ledger_entry l
                            WHERE l.txn_id = t.txn_id AND l.dc_flag = 'C'
                              AND l.account_id = p_credit_account));
        IF v_cnt = 0 THEN
            RAISE_APPLICATION_ERROR(c_err_ref_conflict,
                'Referans ' || p_txn_ref || ' daha önce farklı bir istekte kullanılmış (işlem ' || p_txn_id || ')');
        END IF;
    END check_same_request;

    -- Aynı kural ters kayıt için: kayıtlı işlem bu asıl işlemin ters kaydı mı?
    PROCEDURE check_same_reversal (p_txn_ref     IN txn.txn_ref%TYPE,
                                   p_txn_id      IN txn.txn_id%TYPE,
                                   p_original_id IN txn.txn_id%TYPE) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt
          FROM txn
         WHERE txn_id      = p_txn_id
           AND txn_type    = 'REVERSAL'
           AND reversal_of = p_original_id;
        IF v_cnt = 0 THEN
            RAISE_APPLICATION_ERROR(c_err_ref_conflict,
                'Referans ' || p_txn_ref || ' daha önce farklı bir istekte kullanılmış (işlem ' || p_txn_id || ')');
        END IF;
    END check_same_reversal;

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

    -- İç hesap bakiyesi kayıt yönüne göre değişir (tests/02_ledger_checks.sql kuralı):
    -- varlık (A) ve gider (E) hesaplarında borç (D) artırır, diğerlerinde alacak (C) artırır
    PROCEDURE move_gl (p_gl_account_id IN gl_account.gl_account_id%TYPE,
                       p_dc_flag       IN ledger_entry.dc_flag%TYPE,
                       p_amount        IN NUMBER) IS
    BEGIN
        UPDATE gl_account
           SET balance = balance
                       + CASE WHEN gl_type IN ('A', 'E') AND p_dc_flag = 'D' THEN  p_amount
                              WHEN gl_type IN ('A', 'E')                     THEN -p_amount
                              WHEN p_dc_flag = 'C'                           THEN  p_amount
                              ELSE -p_amount
                         END
         WHERE gl_account_id = p_gl_account_id;
    END move_gl;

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
            check_same_request(p_txn_ref, p_txn_id, 'DEPOSIT', p_amount, NULL, p_account_id);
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
            check_same_request(p_txn_ref, p_txn_id, 'DEPOSIT', p_amount, NULL, p_account_id);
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
            check_same_request(p_txn_ref, p_txn_id, 'TRANSFER', p_amount, p_from_account_id, p_to_account_id);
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
            check_same_request(p_txn_ref, p_txn_id, 'TRANSFER', p_amount, p_from_account_id, p_to_account_id);
        WHEN OTHERS THEN
            ROLLBACK TO before_transfer;
            RAISE;
    END transfer;

    -- ---------------------------------------------------------------
    -- Ters kayıt
    -- ---------------------------------------------------------------
    PROCEDURE reverse_txn (
        p_txn_ref     IN  txn.txn_ref%TYPE,
        p_original_id IN  txn.txn_id%TYPE,
        p_channel     IN  txn.channel%TYPE     DEFAULT 'SYSTEM',
        p_description IN  txn.description%TYPE DEFAULT NULL,
        p_txn_id      OUT txn.txn_id%TYPE
    ) IS
        TYPE t_entries IS TABLE OF ledger_entry%ROWTYPE;
        v_orig    txn%ROWTYPE;
        v_entries t_entries;
        v_acc     account%ROWTYPE;
        v_dc      ledger_entry.dc_flag%TYPE;
    BEGIN
        SAVEPOINT before_reverse;

        p_txn_id := find_txn(p_txn_ref);
        IF p_txn_id IS NOT NULL THEN
            check_same_reversal(p_txn_ref, p_txn_id, p_original_id);
            RETURN;
        END IF;

        -- Asıl işlem satırı kilitlenir: aynı işlemi aynı anda iptal etmek
        -- isteyen ikinci oturum burada bekler
        BEGIN
            SELECT * INTO v_orig FROM txn WHERE txn_id = p_original_id FOR UPDATE;
        EXCEPTION
            WHEN NO_DATA_FOUND THEN
                RAISE_APPLICATION_ERROR(c_err_txn_not_found,
                    'İptal edilecek işlem bulunamadı: ' || p_original_id);
        END;

        -- Kilidi beklerken aynı istek başka oturumda tamamlanmış olabilir:
        -- o zaman ilk ters kayıt döner, ikinci kez iptal edilmez
        p_txn_id := find_txn(p_txn_ref);
        IF p_txn_id IS NOT NULL THEN
            check_same_reversal(p_txn_ref, p_txn_id, p_original_id);
            RETURN;
        END IF;

        IF v_orig.status <> 'C' THEN
            RAISE_APPLICATION_ERROR(c_err_not_reversible,
                'İşlem iptal edilemez: ' || p_original_id || ' (durum ' || v_orig.status
                || CASE v_orig.status WHEN 'R' THEN ', zaten iptal edilmiş' END || ')');
        END IF;
        -- Ters kaydın tersi yazılmaz: iptal yanlışsa işlem yeniden yapılır.
        -- Faiz kayıtları toplu işe aittir (tahakkuk ve ödeme tablolarıyla
        -- eşleşir); düzeltmeleri INTEREST_PKG üzerinden yapılır.
        IF v_orig.txn_type IN ('REVERSAL', 'INTEREST') THEN
            RAISE_APPLICATION_ERROR(c_err_not_reversible,
                'Bu türdeki işlem ters kayıtla iptal edilmez: ' || p_original_id || ' (' || v_orig.txn_type || ')');
        END IF;

        -- Kilit sırası TRANSFER_PKG ile aynı: müşteri hesapları küçük
        -- account_id'den büyüğe. Denetimler kilitten sonra yapılır.
        FOR a IN (SELECT account_id,
                         SUM(CASE dc_flag WHEN 'C' THEN amount ELSE -amount END) AS net_credit
                    FROM ledger_entry
                   WHERE txn_id = p_original_id AND account_id IS NOT NULL
                   GROUP BY account_id
                   ORDER BY account_id)
        LOOP
            v_acc := lock_account(a.account_id);
            -- Kapalı hesaba kayıt atılmaz. Dondurulmuş hesapta iptal yapılabilir:
            -- dondurma müşterinin işlemlerini durdurur, bankanın düzeltmesini değil.
            IF v_acc.status = 'C' THEN
                RAISE_APPLICATION_ERROR(c_err_not_active,
                    'Hesap kapalı, ters kayıt yapılamaz: ' || a.account_id);
            END IF;
            -- Asıl işlem bu hesaba para getirdiyse iptal o parayı geri alır;
            -- para artık hesapta yoksa iptal reddedilir (bakiye eksiye düşmez)
            IF a.net_credit > 0 AND v_acc.balance < a.net_credit THEN
                RAISE_APPLICATION_ERROR(c_err_funds,
                    'Ters kayıt için bakiye yetersiz: hesap ' || a.account_id ||
                    ', bakiye ' || v_acc.balance || ', geri alınacak ' || a.net_credit);
            END IF;
        END LOOP;

        INSERT INTO txn (txn_ref, txn_type, channel, amount, currency_code, description, reversal_of)
        VALUES (p_txn_ref, 'REVERSAL', p_channel, v_orig.amount, v_orig.currency_code,
                NVL(p_description, 'İptal: ' || v_orig.txn_ref), p_original_id)
        RETURNING txn_id INTO p_txn_id;

        -- Satır sırası: önce müşteri hesapları (kilit sırasıyla), sonra iç
        -- hesaplar küçük id'den büyüğe. Aynı hesapta önce alacak yazılır:
        -- ara adımda bile bakiye eksiye düşmez (CHECK her cümlede denetlenir).
        SELECT * BULK COLLECT INTO v_entries
          FROM ledger_entry
         WHERE txn_id = p_original_id
         ORDER BY CASE WHEN account_id IS NULL THEN 1 ELSE 0 END,
                  account_id, gl_account_id,
                  dc_flag DESC,              -- asıl D önce: ters kayıtta C (alacak) olur
                  entry_id;

        FOR i IN 1 .. v_entries.COUNT LOOP
            v_dc := CASE v_entries(i).dc_flag WHEN 'D' THEN 'C' ELSE 'D' END;
            add_entry(p_txn_id, v_entries(i).account_id, v_entries(i).gl_account_id, v_dc,
                      v_entries(i).amount, v_entries(i).currency_code);
            IF v_entries(i).account_id IS NOT NULL THEN
                UPDATE account
                   SET balance = balance + CASE v_dc WHEN 'C' THEN v_entries(i).amount
                                                     ELSE -v_entries(i).amount END
                 WHERE account_id = v_entries(i).account_id;
            ELSE
                move_gl(v_entries(i).gl_account_id, v_dc, v_entries(i).amount);
            END IF;
        END LOOP;

        -- Asıl işlem silinmez, yalnız durumu değişir; txn_reversal_uk ikinci
        -- bir ters kaydı da engeller
        UPDATE txn SET status = 'R' WHERE txn_id = p_original_id;

    EXCEPTION
        WHEN DUP_VAL_ON_INDEX THEN
            ROLLBACK TO before_reverse;
            p_txn_id := find_txn(p_txn_ref);
            IF p_txn_id IS NULL THEN
                -- txn_reversal_uk: işlem başka bir referansla zaten iptal edilmiş
                RAISE_APPLICATION_ERROR(c_err_not_reversible,
                    'İşlem zaten iptal edilmiş: ' || p_original_id);
            END IF;
            check_same_reversal(p_txn_ref, p_txn_id, p_original_id);
        WHEN OTHERS THEN
            ROLLBACK TO before_reverse;
            RAISE;
    END reverse_txn;

END transfer_pkg;
/

SHOW ERRORS PACKAGE transfer_pkg
SHOW ERRORS PACKAGE BODY transfer_pkg
