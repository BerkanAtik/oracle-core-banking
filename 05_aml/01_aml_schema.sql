-- =====================================================================
-- Aşama 7: AML (şüpheli işlem tespiti) tabloları
-- BANKDB kullanıcısıyla çalıştırılır.
--
-- Yeniden çalıştırılabilir: var olan tablo atlanır, veri silinmez.
-- (AML_ALERT operasyon/uyum ekibinin iş listesidir; tabloyu düşürmek
--  incelenmiş uyarıları da silerdi. Kural parametreleri de yalnız yoksa
--  eklenir: uyum biriminin ayarladığı eşikler yeniden çalıştırmada ezilmez.)
--
-- AML (anti-money laundering): kara para aklamayı önleme. Banka, kuralları
-- günlük işlemlere uygular; şüpheli bulduğu hareketleri uyarı (alert)
-- olarak uyum ekibine verir. Ekip inceler; gerçekten şüpheliyse "şüpheli
-- işlem bildirimi" yapılır (Türkiye'de MASAK'a), değilse uyarı kapatılır.
--
-- DİKKAT: Aşağıdaki eşikler ÖRNEKTİR. Gerçek mevzuattaki (MASAK) sınırlar
-- iddiası taşımazlar; yalnız sentetik veride kuralları göstermek içindir.
-- =====================================================================

SET SERVEROUTPUT ON

DECLARE
    PROCEDURE create_if_missing (p_table IN VARCHAR2, p_ddl IN VARCHAR2) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM user_tables WHERE table_name = p_table;
        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE p_ddl;
            DBMS_OUTPUT.PUT_LINE(LOWER(p_table) || ' oluşturuldu.');
        ELSE
            DBMS_OUTPUT.PUT_LINE(LOWER(p_table) || ' zaten var, atlandı.');
        END IF;
    END;
BEGIN
    -- 1) Kural tanımı ve parametreleri. Her kural tablonun bir satırıdır; kolonların
    --    anlamı kurala göre değişir (hangi kural hangisini kullanır: aşağıdaki
    --    COMMENT'lerde). Parametre kodda sabit değil, buradan okunur: uyum
    --    birimi eşiği kod değişikliği olmadan ayarlayabilir.
    create_if_missing('AML_RULE', q'[
        CREATE TABLE aml_rule (
            rule_code        VARCHAR2(20)  NOT NULL,
            rule_name        VARCHAR2(100) NOT NULL,
            description      VARCHAR2(500) NOT NULL,
            threshold_amount NUMBER(18,2),    -- STRUCTURING: bildirim/kontrol eşiği (ÖRNEK)
            band_pct         NUMBER(5,2),     -- STRUCTURING: eşiğin yüzde kaçından başlayan bant "hemen altı" sayılır
            window_hours     NUMBER(6),       -- kayan zaman penceresi (saat)
            min_count        NUMBER(6),       -- STRUCTURING: en az yatırma; CIRCULAR: en kısa halka;
                                              -- PASS_THROUGH: en az farklı alıcı; PROFILE: en az geçmiş çıkış sayısı
            max_count        NUMBER(6),       -- CIRCULAR: en uzun halka
            ratio_pct        NUMBER(5,2),     -- CIRCULAR: adım tutarı önceki adımın en az yüzde kaçı;
                                              -- PASS_THROUGH: çıkışlar girişin en az yüzde kaçı
            min_amount       NUMBER(18,2),    -- CIRCULAR: halkaya girecek en küçük havale;
                                              -- PASS_THROUGH: "büyük giriş" alt sınırı; PROFILE: işlem alt sınırı
            multiplier       NUMBER(8,2),     -- PROFILE: işlem, geçmiş ortalamanın en az kaç katı
            sigma_mult       NUMBER(8,2),     -- PROFILE: işlem, ortalama + kaç standart sapma üstünde
            lookback_months  NUMBER(3),       -- PROFILE: geçmiş kaç ay
            is_active        CHAR(1)       DEFAULT 'Y' NOT NULL,
            updated_at       TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
            CONSTRAINT aml_rule_pk         PRIMARY KEY (rule_code),
            CONSTRAINT aml_rule_active_chk CHECK (is_active IN ('Y', 'N')),
            CONSTRAINT aml_rule_code_chk   CHECK (rule_code IN ('STRUCTURING', 'CIRCULAR', 'PASS_THROUGH', 'PROFILE'))
        )]');

    -- 2) Uyarılar (alert): uyum ekibinin iş listesi (work queue).
    --    İş anahtarı (rule_code, business_date, account_id, alert_key) UNIQUE:
    --    kural yeniden çalışınca aynı bulgu ikinci kez yazılmaz (AML_PKG MERGE eder).
    --    alert_key = bulguyu tetikleyen kimlik (işlem no ya da halkanın ilk
    --    havalesi); aynı hesapta aynı gün birden çok ayrı bulguyu ayırır.
    --    OPEN uyarıyı kural yeniden çalışınca tazeler (hâlâ bulunuyorsa
    --    güncellenir, artık bulunmuyorsa silinir); ekip işlemeye başladıktan
    --    sonra (status <> 'OPEN') hiçbir yeniden çalıştırma uyarıya dokunmaz.
    --    status:
    --      OPEN                  yeni, incelenmedi
    --      CLOSED_FALSE_POSITIVE incelendi, şüpheli değil (yanlış alarm)
    --      REPORTED              incelendi, şüpheli işlem bildirimi (MASAK) yapıldı
    create_if_missing('AML_ALERT', q'[
        CREATE TABLE aml_alert (
            alert_id      NUMBER(12)    GENERATED ALWAYS AS IDENTITY,
            rule_code     VARCHAR2(20)  NOT NULL,
            business_date DATE          NOT NULL,   -- bulgunun tamamlandığı iş günü
            account_id    NUMBER(12)    NOT NULL,   -- uyarının bağlı olduğu hesap
            customer_id   NUMBER(10)    NOT NULL,
            alert_key     VARCHAR2(40)  NOT NULL,   -- tetikleyen işlem no / halkanın ilk havalesi
            window_from   TIMESTAMP     NOT NULL,   -- bulgudaki ilk hareketin zamanı
            window_to     TIMESTAMP     NOT NULL,   -- bulgudaki son hareketin zamanı
            txn_count     NUMBER(10)    NOT NULL,   -- bulguya giren işlem sayısı
            total_amount  NUMBER(18,2)  NOT NULL,   -- bulguya giren tutar toplamı
            score         NUMBER(12,2),             -- kurala göre şiddet: STRUCTURING toplam/eşik;
                                                    -- CIRCULAR halka uzunluğu; PASS_THROUGH çıkış/giriş %;
                                                    -- PROFILE tutar/geçmiş ortalama
            details       VARCHAR2(4000),           -- bulunan işlem no'ları, halka zinciri
            status        VARCHAR2(25)  DEFAULT 'OPEN' NOT NULL,
            note          VARCHAR2(500),            -- uyum ekibinin notu
            created_at    TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
            last_run_at   TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,   -- kuralın bulguyu son gördüğü çalıştırma
            CONSTRAINT aml_alert_pk          PRIMARY KEY (alert_id),
            CONSTRAINT aml_alert_uk          UNIQUE (rule_code, business_date, account_id, alert_key),
            CONSTRAINT aml_alert_rule_fk     FOREIGN KEY (rule_code)   REFERENCES aml_rule (rule_code),
            CONSTRAINT aml_alert_account_fk  FOREIGN KEY (account_id)  REFERENCES account (account_id),
            CONSTRAINT aml_alert_customer_fk FOREIGN KEY (customer_id) REFERENCES customer (customer_id),
            CONSTRAINT aml_alert_status_chk  CHECK (status IN ('OPEN', 'CLOSED_FALSE_POSITIVE', 'REPORTED')),
            CONSTRAINT aml_alert_window_chk  CHECK (window_to >= window_from)
        )]');

    -- 3) Bilinçli yerleştirilmiş senaryolar: "yerleştirilen vs bulunan" karşılaştırması için.
    --    Gerçek bankada böyle bir tablo olmaz; yalnız kuralların başarısını ölçmek için
    --    (test verisinin cevap anahtarı). Senaryo hesapları AML_SCENARIO'da kayıtlıdır;
    --    yeniden çalıştırmada aynı hesaplar kullanılır.
    --    expected_alert = 'Y': kuralın bu hesap için uyarı üretmesi beklenir.
    --    'N': ya tuzak (kural yakalamamalı) ya da senaryonun yardımcı hesabı
    --    (kaynak, alıcı, halkanın diğer üyeleri).
    create_if_missing('AML_SCENARIO', q'[
        CREATE TABLE aml_scenario (
            scenario_code  VARCHAR2(30)  NOT NULL,
            account_id     NUMBER(12)    NOT NULL,
            role           VARCHAR2(20)  NOT NULL,
            rule_code      VARCHAR2(20)  NOT NULL,   -- bu senaryonun yakalanması beklenen kural
            expected_alert CHAR(1)       NOT NULL,
            planted_date   DATE          NOT NULL,
            txn_ref_prefix VARCHAR2(30)  NOT NULL,
            note           VARCHAR2(200),
            CONSTRAINT aml_scenario_pk          PRIMARY KEY (scenario_code, account_id),
            CONSTRAINT aml_scenario_account_fk  FOREIGN KEY (account_id) REFERENCES account (account_id),
            CONSTRAINT aml_scenario_rule_fk     FOREIGN KEY (rule_code)  REFERENCES aml_rule (rule_code),
            CONSTRAINT aml_scenario_expected_chk CHECK (expected_alert IN ('Y', 'N'))
        )]');
END;
/

-- Hesap/müşteri/iş listesi sorguları için (yabancı anahtarlara Oracle kendiliğinden index açmaz)
DECLARE
    PROCEDURE create_ix_if_missing (p_index IN VARCHAR2, p_ddl IN VARCHAR2) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM user_indexes WHERE index_name = p_index;
        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE p_ddl;
            DBMS_OUTPUT.PUT_LINE(LOWER(p_index) || ' oluşturuldu.');
        ELSE
            DBMS_OUTPUT.PUT_LINE(LOWER(p_index) || ' zaten var, atlandı.');
        END IF;
    END;
BEGIN
    create_ix_if_missing('AML_ALERT_ACCOUNT_IX',  'CREATE INDEX aml_alert_account_ix ON aml_alert (account_id)');
    create_ix_if_missing('AML_ALERT_CUSTOMER_IX', 'CREATE INDEX aml_alert_customer_ix ON aml_alert (customer_id)');
    -- ekibin açık iş listesi: "durumu OPEN olanlar, tarihe göre"
    create_ix_if_missing('AML_ALERT_STATUS_IX',   'CREATE INDEX aml_alert_status_ix ON aml_alert (status, business_date)');
    create_ix_if_missing('AML_SCENARIO_ACCOUNT_IX', 'CREATE INDEX aml_scenario_account_ix ON aml_scenario (account_id)');
    create_ix_if_missing('AML_SCENARIO_RULE_IX',    'CREATE INDEX aml_scenario_rule_ix ON aml_scenario (rule_code)');
END;
/

COMMENT ON TABLE  aml_rule     IS 'AML kural parametreleri. Eşikler ÖRNEKTİR, gerçek mevzuat (MASAK) eşiği değildir';
COMMENT ON TABLE  aml_alert    IS 'AML uyarıları: uyum ekibinin iş listesi. REPORTED = şüpheli işlem bildirimi yapıldı';
COMMENT ON TABLE  aml_scenario IS 'Sentetik veriye bilinçli yerleştirilen şüpheli senaryolar (test cevap anahtarı)';

-- 4) Başlangıç parametreleri. MERGE yalnız eksik kuralı ekler (WHEN MATCHED yok):
--    uyum biriminin sonradan değiştirdiği eşik yeniden çalıştırmada ezilmez.
MERGE INTO aml_rule r
USING (
    SELECT 'STRUCTURING' AS rule_code, 'Bölünmüş nakit yatırma' AS rule_name,
           'Eşiğin hemen altında, kısa sürede çok sayıda nakit yatırma; toplamı eşiği aşıyor.' AS description,
           75000 AS threshold_amount, 90 AS band_pct, 24 AS window_hours, 3 AS min_count,
           CAST(NULL AS NUMBER) AS max_count, CAST(NULL AS NUMBER) AS ratio_pct, CAST(NULL AS NUMBER) AS min_amount,
           CAST(NULL AS NUMBER) AS multiplier, CAST(NULL AS NUMBER) AS sigma_mult, CAST(NULL AS NUMBER) AS lookback_months
      FROM dual
    UNION ALL
    SELECT 'CIRCULAR', 'Döngüsel havale',
           'Para A''dan B, C üzerinden tekrar A''ya dönüyor; her adımda tutar biraz azalıyor.',
           NULL, NULL, 72, 3, 5, 80, 10000, NULL, NULL, NULL
      FROM dual
    UNION ALL
    SELECT 'PASS_THROUGH', 'Geçiş hesabı (mule)',
           'Hesaba büyük bir havale girer, kısa sürede çok sayıda farklı hesaba dağıtılır.',
           NULL, NULL, 24, 5, NULL, 90, 100000, NULL, NULL, NULL
      FROM dual
    UNION ALL
    SELECT 'PROFILE', 'Profil dışı tutar',
           'Müşterinin geçmiş çıkış ortalamasının ve standart sapmasının çok üstünde tek işlem.',
           NULL, NULL, NULL, 12, NULL, NULL, 50000, 10, 5, 12
      FROM dual
) s
ON (r.rule_code = s.rule_code)
WHEN NOT MATCHED THEN
    INSERT (rule_code, rule_name, description, threshold_amount, band_pct, window_hours, min_count,
            max_count, ratio_pct, min_amount, multiplier, sigma_mult, lookback_months)
    VALUES (s.rule_code, s.rule_name, s.description, s.threshold_amount, s.band_pct, s.window_hours, s.min_count,
            s.max_count, s.ratio_pct, s.min_amount, s.multiplier, s.sigma_mult, s.lookback_months);
COMMIT;

SELECT table_name FROM user_tables WHERE table_name IN ('AML_RULE', 'AML_ALERT', 'AML_SCENARIO') ORDER BY 1;
SELECT rule_code, threshold_amount, band_pct, window_hours, min_count, max_count, ratio_pct, min_amount,
       multiplier, sigma_mult, lookback_months, is_active
  FROM aml_rule ORDER BY rule_code;
