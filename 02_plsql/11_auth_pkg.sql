-- =====================================================================
-- AUTH_PKG: demo internet şubesi girişi ve deneme sınırı
-- BANKDB ile çalıştırılır. Önce 01_schema/10_customer_login.sql.
-- CREATE OR REPLACE olduğu için yeniden çalıştırılabilir.
--
-- Kurallar:
--   * Art arda 3 yanlış şifrede giriş 15 dakika kilitlenir. Kilit
--     süresince doğru şifre de kabul edilmez.
--   * Doğru şifre sayacı sıfırlar. Kilit süresi dolunca sayaç baştan başlar.
--   * Var olmayan müşteri numarası ile yanlış şifre aynı cevabı alır
--     ('FAIL'): dışarıdan hangi numaranın gerçek olduğu anlaşılmasın.
--   * Müşterinin satırı SELECT ... FOR UPDATE ile kilitlenir; aynı anda
--     gelen iki yanlış deneme sayacı iki kez artırır, biri kaybolmaz.
--   * Her deneme LOGIN_ATTEMPT'e yazılır.
--   * COMMIT yapmaz (TRANSFER_PKG gibi): işlemi çağıran bitirir.
--
-- Demo şifresi TCKN'nin son 4 hanesidir; yalnız sentetik veriyle gösterim
-- içindir. Gerçek bir bankada şifre ayrı ve tuzlu özet (salted hash)
-- olarak tutulur.
--
-- Kilidi elle açmak (çağrı merkezi işi):
--   EXEC auth_pkg.unlock(1001);
--   COMMIT;
-- =====================================================================

CREATE OR REPLACE PACKAGE auth_pkg AS

    c_max_failures CONSTANT PLS_INTEGER := 3;
    c_lock_minutes CONSTANT PLS_INTEGER := 15;

    -- Sonuç: 'OK' giriş başarılı, 'FAIL' numara ya da şifre hatalı,
    -- 'LOCKED' giriş kilitli (bu denemeyle kilitlenmiş de olabilir)
    FUNCTION verify_login (
        p_customer_no IN VARCHAR2,
        p_pin         IN VARCHAR2,
        p_client_ip   IN VARCHAR2 DEFAULT NULL
    ) RETURN VARCHAR2;

    PROCEDURE unlock (p_customer_id IN customer.customer_id%TYPE);

END auth_pkg;
/

CREATE OR REPLACE PACKAGE BODY auth_pkg AS

    FUNCTION verify_login (
        p_customer_no IN VARCHAR2,
        p_pin         IN VARCHAR2,
        p_client_ip   IN VARCHAR2 DEFAULT NULL
    ) RETURN VARCHAR2 IS
        v_customer_id customer.customer_id%TYPE;
        v_pin_ok      PLS_INTEGER := 0;
        v_state       customer_login%ROWTYPE;
        v_failures    PLS_INTEGER;
        v_result      VARCHAR2(6);
    BEGIN
        -- 1) Numara biçimi doğruysa aktif müşteriyi bul
        IF REGEXP_LIKE(p_customer_no, '^[0-9]{1,10}$') THEN
            BEGIN
                SELECT customer_id INTO v_customer_id
                  FROM customer
                 WHERE customer_id = TO_NUMBER(p_customer_no)
                   AND status = 'A';
            EXCEPTION
                WHEN NO_DATA_FOUND THEN v_customer_id := NULL;
            END;
        END IF;

        IF v_customer_id IS NULL THEN
            v_result := 'FAIL';
        ELSE
            -- 2) Durum satırı yoksa aç, sonra kilitle (paralel denemeler sıraya girer)
            BEGIN
                INSERT INTO customer_login (customer_id) VALUES (v_customer_id);
            EXCEPTION
                WHEN DUP_VAL_ON_INDEX THEN NULL;   -- satır zaten var
            END;

            SELECT * INTO v_state
              FROM customer_login
             WHERE customer_id = v_customer_id
               FOR UPDATE;

            IF v_state.locked_until > SYSTIMESTAMP THEN
                -- 3) Kilit sürüyor: şifreye bakılmaz
                v_result := 'LOCKED';
            ELSE
                -- Şifre karşılaştırması WHERE içinde: TCKN dışarı okunmaz
                SELECT COUNT(*) INTO v_pin_ok
                  FROM customer
                 WHERE customer_id = v_customer_id
                   AND SUBSTR(national_id, -4) = p_pin;

                IF v_pin_ok = 1 THEN
                    UPDATE customer_login
                       SET failed_count  = 0,
                           locked_until  = NULL,
                           last_login_at = SYSTIMESTAMP
                     WHERE customer_id = v_customer_id;
                    v_result := 'OK';
                ELSE
                    -- Süresi dolmuş bir kilit varsa sayaç baştan başlar
                    v_failures := CASE WHEN v_state.locked_until IS NOT NULL THEN 0
                                       ELSE v_state.failed_count END + 1;
                    UPDATE customer_login
                       SET failed_count   = v_failures,
                           last_failed_at = SYSTIMESTAMP,
                           locked_until   = CASE WHEN v_failures >= c_max_failures
                                                 THEN SYSTIMESTAMP + NUMTODSINTERVAL(c_lock_minutes, 'MINUTE')
                                            END
                     WHERE customer_id = v_customer_id;
                    v_result := CASE WHEN v_failures >= c_max_failures THEN 'LOCKED' ELSE 'FAIL' END;
                END IF;
            END IF;
        END IF;

        -- 4) Her deneme kayda geçer
        INSERT INTO login_attempt (customer_no, client_ip, result)
        VALUES (NVL(SUBSTR(p_customer_no, 1, 20), '-'), SUBSTR(p_client_ip, 1, 45), v_result);

        RETURN v_result;
    END verify_login;

    PROCEDURE unlock (p_customer_id IN customer.customer_id%TYPE) IS
    BEGIN
        UPDATE customer_login
           SET failed_count = 0,
               locked_until = NULL
         WHERE customer_id = p_customer_id;
    END unlock;

END auth_pkg;
/

SHOW ERRORS PACKAGE auth_pkg
SHOW ERRORS PACKAGE BODY auth_pkg
