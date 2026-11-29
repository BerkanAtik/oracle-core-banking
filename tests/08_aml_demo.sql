-- =====================================================================
-- AML demo: yerleştirilen şüpheli senaryolar vs kuralların bulduğu
-- BANKDB ile, proje kök klasöründen çalıştırılır (NLS_LANG UTF-8 şart):
--   $env:NLS_LANG='AMERICAN_AMERICA.AL32UTF8'
--   sqlplus -S -L "bankdb/<şifre>@localhost:1521/FREEPDB1" "@tests/08_aml_demo.sql"
-- Çıktı: benchmarks/results/aml_demo.txt
-- Ön koşul: 05_aml/01_aml_schema.sql ve 05_aml/03_aml_pkg.sql çalıştırılmış olmalı.
--
-- Adımlar:
--   1) Senaryoları yerleştir (idempotent: varsa yeni işlem açmaz)
--   2) Senaryo gününde dört kuralı çalıştır (süreler ms)
--   3) Kural başına: yerleştirilen / yakalanan / kaçan, tuzak, yanlış pozitif, çapraz uyarı
--   4) Yakalanan vakaların listesi
--   5) İkinci çalıştırma: adetler değişmemeli
--   6) Normal günler (senaryosuz): yanlış pozitif sayısı; tüm geçmişte bölünmüş yatırma taraması
--   7) Uyarı yaşam döngüsü: eşik sıkılaşınca bayat OPEN uyarı silinir, işlenmiş uyarı korunur
--
-- Yeniden çalıştırılabilir. Veriye yalnız 05_aml/02_plant_scenarios.sql (TRANSFER_PKG
-- üzerinden, sabit referanslarla) yazar; 7. adım kural parametresini geçici
-- değiştirir ve sonunda eski değerine döndürür.
-- Not: sqlplus EXIT'te varsayılan COMMIT eder; 7. adım zaten kendi COMMIT'lerini yapar.
-- =====================================================================

WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET ECHO OFF
SET DEFINE ON
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET PAGESIZE 200 LINESIZE 200 FEEDBACK OFF TIMING OFF TAB OFF TRIMSPOOL ON VERIFY OFF

SPOOL benchmarks/results/aml_demo.txt

PROMPT === 1) Senaryoların yerleştirilmesi (AML_SCENARIO + TRANSFER_PKG) ===
@05_aml/02_plant_scenarios.sql

SET PAGESIZE 200 LINESIZE 200 FEEDBACK OFF TIMING OFF TAB OFF TRIMSPOOL ON VERIFY OFF
COLUMN scen_date NEW_VALUE scen_date NOPRINT
SELECT TO_CHAR(MIN(planted_date), 'YYYY-MM-DD') AS scen_date FROM aml_scenario;

PROMPT
PROMPT === 2) Kuralların çalıştırılması: iş günü &scen_date ===
EXEC aml_pkg.run_rules(DATE '&scen_date')

PROMPT
PROMPT === 3) Yerleştirilen vs bulunan (kural başına) ===
PROMPT >> yerleştirilen = beklenen uyarı sayısı; yakalanan = o hesapta kuralın uyarısı var
PROMPT >> tuzak = yakalanmaması gereken hesap; yanlış pozitif = senaryo dışı hesaba uyarı
COLUMN rule_code      FORMAT A13
COLUMN yerlestirilen  FORMAT 999 HEADING 'Yerleştirilen'
COLUMN yakalanan      FORMAT 999 HEADING 'Yakalanan'
COLUMN kacan          FORMAT 999 HEADING 'Kaçan'
COLUMN tuzak          FORMAT 999 HEADING 'Tuzak'
COLUMN tuzak_alarm    FORMAT 999 HEADING 'Tuzak alarmı'
COLUMN yanlis_pozitif FORMAT 999 HEADING 'Yanlış pozitif'
COLUMN capraz         FORMAT 999 HEADING 'Çapraz uyarı'
SELECT r.rule_code,
       (SELECT COUNT(*) FROM aml_scenario s
         WHERE s.rule_code = r.rule_code AND s.expected_alert = 'Y') AS yerlestirilen,
       (SELECT COUNT(*) FROM aml_scenario s
         WHERE s.rule_code = r.rule_code AND s.expected_alert = 'Y'
           AND EXISTS (SELECT 1 FROM aml_alert a
                        WHERE a.rule_code = s.rule_code AND a.account_id = s.account_id
                          AND a.business_date = DATE '&scen_date')) AS yakalanan,
       (SELECT COUNT(*) FROM aml_scenario s
         WHERE s.rule_code = r.rule_code AND s.expected_alert = 'Y'
           AND NOT EXISTS (SELECT 1 FROM aml_alert a
                            WHERE a.rule_code = s.rule_code AND a.account_id = s.account_id
                              AND a.business_date = DATE '&scen_date')) AS kacan,
       (SELECT COUNT(*) FROM aml_scenario s
         WHERE s.rule_code = r.rule_code AND s.role = 'TRAP') AS tuzak,
       (SELECT COUNT(*) FROM aml_scenario s
         WHERE s.rule_code = r.rule_code AND s.role = 'TRAP'
           AND EXISTS (SELECT 1 FROM aml_alert a
                        WHERE a.rule_code = s.rule_code AND a.account_id = s.account_id
                          AND a.business_date = DATE '&scen_date')) AS tuzak_alarm,
       (SELECT COUNT(*) FROM aml_alert a
         WHERE a.rule_code = r.rule_code AND a.business_date = DATE '&scen_date'
           AND NOT EXISTS (SELECT 1 FROM aml_scenario s WHERE s.account_id = a.account_id)) AS yanlis_pozitif,
       (SELECT COUNT(*) FROM aml_alert a
         WHERE a.rule_code = r.rule_code AND a.business_date = DATE '&scen_date'
           AND EXISTS (SELECT 1 FROM aml_scenario s
                        WHERE s.account_id = a.account_id AND s.rule_code <> a.rule_code)) AS capraz
  FROM aml_rule r
 ORDER BY r.rule_code;

PROMPT >> Kaçanlar (beklenen uyarısı olmayan hesaplar; boş olmalı)
SET FEEDBACK ON
COLUMN scenario_code FORMAT A14
COLUMN role          FORMAT A12
SELECT s.rule_code, s.scenario_code, s.role, s.account_id
  FROM aml_scenario s
 WHERE s.expected_alert = 'Y'
   AND NOT EXISTS (SELECT 1 FROM aml_alert a
                    WHERE a.rule_code = s.rule_code AND a.account_id = s.account_id
                      AND a.business_date = DATE '&scen_date');

PROMPT >> Yanlış pozitifler (senaryo dışı hesaba gelen uyarılar; boş olmalı)
SET FEEDBACK ON
SELECT a.rule_code, a.account_id, a.alert_key
  FROM aml_alert a
 WHERE a.business_date = DATE '&scen_date'
   AND NOT EXISTS (SELECT 1 FROM aml_scenario s WHERE s.account_id = a.account_id);

PROMPT >> Çapraz uyarılar (hesap başka kuralın senaryosundan; olursa belgede açıklanır)
SET FEEDBACK ON
SELECT a.rule_code AS uyari_kurali, s.rule_code AS senaryo_kurali, s.scenario_code, s.role, a.account_id
  FROM aml_alert a
  JOIN aml_scenario s ON s.account_id = a.account_id AND s.rule_code <> a.rule_code
 WHERE a.business_date = DATE '&scen_date';

SET FEEDBACK OFF
PROMPT >> Tuzak hesabın durumu (S1_TRAP: 2 yatırma, toplam eşik üstü ama en az 3 yatırma şartı sağlanmıyor)
COLUMN yatirma_sayisi FORMAT 999
COLUMN yatirma_toplami FORMAT 999G999G990D00
COLUMN uyari_sayisi FORMAT 999
SELECT s.account_id,
       (SELECT COUNT(*) FROM ledger_entry l WHERE l.account_id = s.account_id AND l.dc_flag = 'C'
           AND l.entry_at >= DATE '&scen_date') AS yatirma_sayisi,
       (SELECT SUM(l.amount) FROM ledger_entry l WHERE l.account_id = s.account_id AND l.dc_flag = 'C'
           AND l.entry_at >= DATE '&scen_date') AS yatirma_toplami,
       (SELECT COUNT(*) FROM aml_alert a WHERE a.account_id = s.account_id) AS uyari_sayisi
  FROM aml_scenario s
 WHERE s.role = 'TRAP';

PROMPT
PROMPT === 4) Yakalanan vakalar (AML_ALERT) ===
COLUMN alert_id  FORMAT 99999
COLUMN account_id FORMAT 9999999
COLUMN txn_count FORMAT 999 HEADING 'Adet'
COLUMN total_amount FORMAT 999G999G990D00 HEADING 'Toplam'
COLUMN score FORMAT 9G990D00
COLUMN status FORMAT A8
COLUMN details FORMAT A110 WORD_WRAPPED
SELECT a.rule_code, a.account_id, a.txn_count, a.total_amount, a.score, a.status, a.details
  FROM aml_alert a
 WHERE a.business_date = DATE '&scen_date'
 ORDER BY a.rule_code, a.account_id;

PROMPT
PROMPT === 5) İkinci çalıştırma: yeni işlem ve yeni uyarı olmamalı ===
COLUMN n_txn   NEW_VALUE txn_before   NOPRINT
COLUMN n_alert NEW_VALUE alert_before NOPRINT
SELECT (SELECT COUNT(*) FROM txn WHERE txn_ref LIKE 'AML-%') AS n_txn,
       (SELECT COUNT(*) FROM aml_alert)                      AS n_alert
  FROM dual;
@05_aml/02_plant_scenarios.sql
SET PAGESIZE 200 LINESIZE 200 FEEDBACK OFF TIMING OFF TAB OFF TRIMSPOOL ON VERIFY OFF
EXEC aml_pkg.run_rules(DATE '&scen_date')
COLUMN txn_once     HEADING 'AML işlemi önce'
COLUMN txn_sonra    HEADING 'AML işlemi sonra'
COLUMN alert_once   HEADING 'Uyarı önce'
COLUMN alert_sonra  HEADING 'Uyarı sonra'
COLUMN sonuc        HEADING 'Değişti mi'
SELECT &txn_before AS txn_once,
       (SELECT COUNT(*) FROM txn WHERE txn_ref LIKE 'AML-%') AS txn_sonra,
       &alert_before AS alert_once,
       (SELECT COUNT(*) FROM aml_alert) AS alert_sonra,
       CASE WHEN &txn_before = (SELECT COUNT(*) FROM txn WHERE txn_ref LIKE 'AML-%')
             AND &alert_before = (SELECT COUNT(*) FROM aml_alert)
            THEN 'HAYIR (doğru)' ELSE 'EVET (hata)' END AS sonuc
  FROM dual;

PROMPT
PROMPT === 6) Normal günler: senaryosuz günde uyarı olmamalı ===
PROMPT >> 2026-10-15: son aylardan bir gün (havale, kart, bill yoğun; nakit yatırma yok)
EXEC aml_pkg.run_rules(DATE '2026-10-15')
PROMPT >> 2025-07-01: en çok eşik altı nakit yatırmanın olduğu gün (124 yatırma; açılış yatırmaları)
EXEC aml_pkg.run_rules(DATE '2025-07-01')

COLUMN business_date FORMAT A12 HEADING 'İş günü'
COLUMN yanlis_pozitif FORMAT 999 HEADING 'Uyarı (yanlış pozitif)'
SELECT TO_CHAR(d.business_date, 'YYYY-MM-DD') AS business_date, r.rule_code,
       (SELECT COUNT(*) FROM aml_alert a WHERE a.rule_code = r.rule_code AND a.business_date = d.business_date) AS yanlis_pozitif
  FROM (SELECT DATE '2026-10-15' AS business_date FROM dual UNION ALL SELECT DATE '2025-07-01' FROM dual) d
 CROSS JOIN aml_rule r
 ORDER BY d.business_date DESC, r.rule_code;

PROMPT >> Kuralların bu günlerde baktığı aday sayısı (0 aday = kural sınanmamış demektir)
COLUMN gun       FORMAT A12
COLUMN aday      FORMAT 999G990
COLUMN aciklama  FORMAT A62
SELECT '2025-07-01' AS gun, 'STRUCTURING' AS rule_code, COUNT(*) AS aday,
       'eşik bandında nakit yatırma' AS aciklama
  FROM txn t, (SELECT threshold_amount * band_pct / 100 AS lo, threshold_amount AS hi FROM aml_rule WHERE rule_code = 'STRUCTURING') p
 WHERE t.value_date = DATE '2025-07-01' AND t.txn_type = 'DEPOSIT' AND t.channel = 'BRANCH'
   AND t.amount >= p.lo AND t.amount < p.hi
UNION ALL
SELECT '2026-10-15', 'CIRCULAR', COUNT(*), 'halka kenarı: 72 saatte en az min_amount tutarlı havale'
  FROM txn t, (SELECT min_amount, window_hours FROM aml_rule WHERE rule_code = 'CIRCULAR') p
 WHERE t.value_date >= DATE '2026-10-15' - p.window_hours / 24 AND t.value_date < DATE '2026-10-16'
   AND t.txn_type = 'TRANSFER' AND t.amount >= p.min_amount
UNION ALL
SELECT '2026-10-15', 'PASS_THROUGH', COUNT(*), 'büyük giriş: min_amount üstü havale'
  FROM txn t, (SELECT min_amount, window_hours FROM aml_rule WHERE rule_code = 'PASS_THROUGH') p
 WHERE t.value_date >= DATE '2026-10-15' - p.window_hours / 24 AND t.value_date < DATE '2026-10-16'
   AND t.txn_type = 'TRANSFER' AND t.amount >= p.min_amount
UNION ALL
SELECT '2026-10-15', 'PROFILE', COUNT(*), 'min_amount üstü çıkış (geçmiş hesabı yapılacak aday)'
  FROM txn t, (SELECT min_amount FROM aml_rule WHERE rule_code = 'PROFILE') p
 WHERE t.value_date = DATE '2026-10-15' AND t.status = 'C' AND t.amount >= p.min_amount;

PROMPT >> Doğal veride tek işlem tavanı (CIRCULAR, PASS_THROUGH ve PROFILE alt sınırlarının neden az aday bulduğu)
COLUMN en_buyuk FORMAT 999G990D00
SELECT 'TRANSFER' AS tur, MAX(amount) AS en_buyuk FROM txn WHERE txn_type = 'TRANSFER' AND value_date < DATE '&scen_date'
UNION ALL
SELECT 'CARD', MAX(amount) FROM txn WHERE txn_type = 'CARD' AND value_date >= DATE '2026-10-01' AND value_date < DATE '&scen_date';

PROMPT >> Tüm geçmiş taraması: senaryo gününden önceki bütün nakit yatırmalarda
PROMPT >> 24 saatte en az 3 yatırma yapan hesap var mı? (STRUCTURING mantığı, tek sorgu)
COLUMN band_yatirma FORMAT 9G999G990 HEADING 'Bandda yatırma'
COLUMN supheli_hesap FORMAT 999 HEADING 'Şüpheli hesap'
COLUMN en_cok FORMAT 999 HEADING 'En çok (24 sa)'
SET TIMING ON
SELECT COUNT(*) AS band_yatirma,
       COUNT(DISTINCT CASE WHEN w.cnt >= p.min_count THEN w.account_id END) AS supheli_hesap,
       MAX(w.cnt) AS en_cok
  FROM (SELECT l.account_id,
               COUNT(*) OVER (PARTITION BY l.account_id ORDER BY l.entry_at
                              RANGE BETWEEN INTERVAL '24' HOUR PRECEDING AND CURRENT ROW) AS cnt
          FROM txn t
          JOIN ledger_entry l ON l.txn_id = t.txn_id AND l.dc_flag = 'C' AND l.account_id IS NOT NULL
          JOIN (SELECT threshold_amount * band_pct / 100 AS lo, threshold_amount AS hi FROM aml_rule WHERE rule_code = 'STRUCTURING') b
            ON t.amount >= b.lo AND t.amount < b.hi
         WHERE t.txn_type = 'DEPOSIT' AND t.channel = 'BRANCH' AND t.value_date < DATE '&scen_date') w
 CROSS JOIN (SELECT min_count FROM aml_rule WHERE rule_code = 'STRUCTURING') p;
SET TIMING OFF

PROMPT
PROMPT === 7) Uyarı yaşam döngüsü: bayat OPEN uyarı silinir, işlenmiş uyarı korunur ===
PROMPT >> STRUCTURING en az 5 yatırma, PASS_THROUGH en az 6 alıcı olarak sıkılaştırılır.
PROMPT >> Önce S1_STRUCT_2 uyarısı "REPORTED" yapılır (ekip işledi). Beklenen:
PROMPT >>   S1_STRUCT_2 (4 yatırma) artık koşulu sağlamıyor ama REPORTED olduğu için KALIR;
PROMPT >>   S3_MULE_2 (5 alıcı) koşulu sağlamıyor, OPEN olduğu için SİLİNİR.
DECLARE
    v_d       DATE := DATE '&scen_date';
    v_acc     account.account_id%TYPE;
    v_old_s   aml_rule.min_count%TYPE;
    v_old_p   aml_rule.min_count%TYPE;

    PROCEDURE restore IS
    BEGIN
        UPDATE aml_rule SET min_count = v_old_s WHERE rule_code = 'STRUCTURING';
        UPDATE aml_rule SET min_count = v_old_p WHERE rule_code = 'PASS_THROUGH';
        UPDATE aml_alert SET status = 'OPEN', note = NULL WHERE note LIKE 'Demo:%';
        COMMIT;
    END restore;

    PROCEDURE show (p_title IN VARCHAR2) IS
    BEGIN
        DBMS_OUTPUT.PUT_LINE(p_title);
        FOR r IN (SELECT a.rule_code, a.account_id, a.status, s.scenario_code
                    FROM aml_alert a
                    LEFT JOIN aml_scenario s ON s.account_id = a.account_id
                   WHERE a.business_date = v_d AND a.rule_code IN ('STRUCTURING', 'PASS_THROUGH')
                   ORDER BY a.rule_code, a.account_id) LOOP
            DBMS_OUTPUT.PUT_LINE('   ' || RPAD(r.rule_code, 13) || RPAD(r.scenario_code, 14) ||
                                 RPAD(r.account_id, 9) || r.status);
        END LOOP;
    END show;
BEGIN
    SELECT min_count INTO v_old_s FROM aml_rule WHERE rule_code = 'STRUCTURING';
    SELECT min_count INTO v_old_p FROM aml_rule WHERE rule_code = 'PASS_THROUGH';
    SELECT account_id INTO v_acc FROM aml_scenario WHERE scenario_code = 'S1_STRUCT_2' AND role = 'DEPOSITOR';

    show('Başlangıç:');
    UPDATE aml_alert SET status = 'REPORTED', note = 'Demo: şüpheli işlem bildirimi yapıldı'
     WHERE rule_code = 'STRUCTURING' AND business_date = v_d AND account_id = v_acc;
    UPDATE aml_rule SET min_count = 5 WHERE rule_code = 'STRUCTURING';
    UPDATE aml_rule SET min_count = 6 WHERE rule_code = 'PASS_THROUGH';
    COMMIT;

    aml_pkg.run_rules(v_d, 'STRUCTURING');
    aml_pkg.run_rules(v_d, 'PASS_THROUGH');
    show('Eşikler sıkılaştırıldıktan sonra:');

    -- eski değerlere dön, kuralları yeniden çalıştır: S3_MULE_2 geri gelir, REPORTED uyarı olduğu gibi kalır
    UPDATE aml_rule SET min_count = v_old_s WHERE rule_code = 'STRUCTURING';
    UPDATE aml_rule SET min_count = v_old_p WHERE rule_code = 'PASS_THROUGH';
    COMMIT;
    aml_pkg.run_rules(v_d, 'STRUCTURING');
    aml_pkg.run_rules(v_d, 'PASS_THROUGH');
    show('Eşikler eski haline döndü, kurallar yeniden çalıştı (REPORTED kalır, silinen OPEN yeniden üretilir):');

    restore;
    show('Demo durumu geri alındı (REPORTED -> OPEN):');
EXCEPTION
    WHEN OTHERS THEN
        ROLLBACK;
        restore;
        RAISE;
END;
/

SPOOL OFF
