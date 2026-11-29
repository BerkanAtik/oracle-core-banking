-- =====================================================================
-- AML_PKG: şüpheli işlem tespiti (AML, anti-money laundering) kuralları
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE: yeniden çalıştırılabilir.
-- Ön koşul: 01_aml_schema.sql
--
-- run_rules(p_date) dört kuralı p_date iş gününe uygular, bulguları AML_ALERT'e
-- yazar, kural başına adet ve süreyi DBMS_OUTPUT ile özetler. Hepsi tek COMMIT.
--
--   STRUCTURING  Bölünmüş nakit yatırma. Eşiğin hemen altında (eşiğin %90'ı ile
--                eşik arası), kısa sürede (24 saat) çok sayıda nakit yatırma;
--                toplam eşiği aşıyor. Teknik: analitik pencere,
--                COUNT/SUM OVER (... RANGE BETWEEN INTERVAL PRECEDING AND CURRENT ROW).
--   CIRCULAR     Döngüsel havale. A->B->C->A: para halkayı dolaşıp başladığı
--                hesaba dönüyor, her adımda tutar biraz azalıyor (bir öncekinin
--                %80-100'ü). Teknik: recursive WITH (yol kontrolüyle döngü yönetimi).
--   PASS_THROUGH Geçiş hesabı (mule). Hesaba büyük bir havale girer, kısa sürede
--                en az 5 farklı hesaba çıkar, çıkış toplamı girişin en az %90'ı.
--                Teknik: MATCH_RECOGNIZE (satır örüntüsü: big_in (out|small_in)*).
--   PROFILE      Profil dışı tutar. Müşterinin son 12 aydaki çıkış ortalamasının
--                en az 10 katı, ortalama + 5 standart sapmadan büyük, 50.000 üstü
--                tek işlem. Teknik: AVG/STDDEV, yalnız o gün aday işlemi olan
--                hesapların geçmişi okunur (hesap index'i; 19M satır taranmaz).
--
-- Tasarım:
--   * Kural parametreleri AML_RULE'dan okunur (eşikler kodda sabit değil).
--     Parametre eksikse -20403. Pasif (is_active='N') kural atlanır.
--   * Her kural "bulgu" kümesini tek SQL ile üretir ve AML_ALERT'e MERGE eder.
--     İş anahtarı (rule_code, business_date, account_id, alert_key): yeniden
--     çalıştırma mükerrer üretmez. OPEN uyarı tazelenir, bu çalıştırmada artık
--     bulunmayan OPEN uyarı silinir (parametre değişmiş olabilir). OPEN
--     olmayan uyarıya (ekip işlemiş: CLOSED_FALSE_POSITIVE / REPORTED)
--     hiç dokunulmaz: CLEARING_PKG'nin "operasyonun işi silinmesin" ilkesi.
--   * Okuma TXN.value_date ve LEDGER_ENTRY.entry_at aralığıyla yapılır: yalnız
--     ilgili günlerin partition'ları taranır (partition pruning).
--   * Bulgu, tamamlandığı iş gününe yazılır: STRUCTURING'de pencerenin son
--     yatırması, CIRCULAR'da halkayı kapatan havale, PASS_THROUGH'ta son
--     çıkış, PROFILE'da işlemin kendi günü. Pencere önceki günlere taşar.
--   * Plan kararlılığı: işlem-defter birleşimlerine ipucu (hint) konuldu: TXN value_date ile
--     taranır, deftere txn_id index'iyle nested loop girilir. İpucusuz PASS_THROUGH
--     ilk çalıştırmalarda hızlıydı; bind değerleri değişince optimizer (reoptimization)
--     planı değiştirdi: LEDGER_ACCOUNT_IX üzerinde INDEX SKIP SCAN, 3 çalıştırmada
--     165 sn ve 46M logical read. Hint'li plan 32 çalıştırmada tek plan kaldı.
--     Ayrıntı: benchmarks/05_aml.md.
--   * Zaman eşitliği: iki işlem aynı mikrosaniyede olabilir. Sıralamalar
--     (entry_at, txn_id) ikilisiyle yapılır; işlem no zaman sırasını bozmaz.
--   * Bilinen sınır: aynı örüntü ardışık iki günde yeniden tamamlanırsa (ör. geceyi
--     aşan dağıtım) iki ayrı günde iki uyarı çıkabilir; ekip birini kapatır.
--
-- Eşikler ÖRNEKTİR; gerçek mevzuat (MASAK) sınırı iddiası taşımaz.
-- Hata kodları -204xx (TRANSFER_PKG -200xx, EOD_PKG -201xx, INTEREST_PKG -202xx,
-- CLEARING_PKG -203xx kullanır). -20409 02_plant_scenarios.sql'de kullanılır.
-- =====================================================================

CREATE OR REPLACE PACKAGE aml_pkg AS

    c_err_bad_date     CONSTANT PLS_INTEGER := -20401;  -- tarih boş
    c_err_rule_missing CONSTANT PLS_INTEGER := -20402;  -- AML_RULE'da kural yok
    c_err_bad_param    CONSTANT PLS_INTEGER := -20403;  -- kural parametresi eksik/geçersiz
    c_err_bad_rule     CONSTANT PLS_INTEGER := -20404;  -- bilinmeyen kural adı

    c_rule_structuring  CONSTANT VARCHAR2(20) := 'STRUCTURING';
    c_rule_circular     CONSTANT VARCHAR2(20) := 'CIRCULAR';
    c_rule_pass_through CONSTANT VARCHAR2(20) := 'PASS_THROUGH';
    c_rule_profile      CONSTANT VARCHAR2(20) := 'PROFILE';

    -- p_date iş gününe kuralları uygular. p_rule boşsa dört kural, doluysa yalnız o kural.
    -- Sonuç AML_ALERT'e yazılır, tek COMMIT. Yeniden çalıştırma güvenlidir (idempotent).
    PROCEDURE run_rules (p_date IN DATE, p_rule IN VARCHAR2 DEFAULT NULL);

END aml_pkg;
/

CREATE OR REPLACE PACKAGE BODY aml_pkg AS

    -- ---------------------------------------------------------------
    -- Yardımcılar (pakete özel)
    -- ---------------------------------------------------------------

    FUNCTION get_rule (p_rule IN VARCHAR2) RETURN aml_rule%ROWTYPE IS
        v_rule aml_rule%ROWTYPE;
    BEGIN
        SELECT * INTO v_rule FROM aml_rule WHERE rule_code = p_rule;
        RETURN v_rule;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(c_err_rule_missing, 'AML_RULE''da kural yok: ' || p_rule);
    END get_rule;

    -- Parametre dolu ve pozitif olmalı: boş eşik "her şeyi yakala" ya da "hiçbir şeyi yakalama" demek olurdu
    PROCEDURE need (p_rule IN VARCHAR2, p_name IN VARCHAR2, p_value IN NUMBER) IS
    BEGIN
        IF p_value IS NULL OR p_value <= 0 THEN
            RAISE_APPLICATION_ERROR(c_err_bad_param,
                p_rule || ' kuralının ' || p_name || ' parametresi boş ya da sıfırdan küçük (AML_RULE)');
        END IF;
    END need;

    FUNCTION ms_since (p_start IN TIMESTAMP) RETURN NUMBER IS
        v_iv INTERVAL DAY TO SECOND := SYSTIMESTAMP - p_start;
    BEGIN
        RETURN ROUND((EXTRACT(DAY FROM v_iv) * 86400 + EXTRACT(HOUR FROM v_iv) * 3600
                      + EXTRACT(MINUTE FROM v_iv) * 60 + EXTRACT(SECOND FROM v_iv)) * 1000);
    END ms_since;

    -- ---------------------------------------------------------------
    -- Kural 1: STRUCTURING (bölünmüş nakit yatırma)
    -- ---------------------------------------------------------------
    PROCEDURE rule_structuring (p_date IN DATE, p_rule IN aml_rule%ROWTYPE, p_stamp IN TIMESTAMP) IS
        v_thr   NUMBER := p_rule.threshold_amount;
        v_lo    NUMBER := p_rule.threshold_amount * p_rule.band_pct / 100;   -- bandın alt sınırı
        v_h     NUMBER := p_rule.window_hours;
        v_min   NUMBER := p_rule.min_count;
        v_from  DATE;
    BEGIN
        need(p_rule.rule_code, 'threshold_amount', p_rule.threshold_amount);
        need(p_rule.rule_code, 'band_pct',         p_rule.band_pct);
        need(p_rule.rule_code, 'window_hours',     p_rule.window_hours);
        need(p_rule.rule_code, 'min_count',        p_rule.min_count);
        v_from := p_date - v_h / 24;   -- pencerenin en eski başlangıcı

        MERGE INTO aml_alert a
        USING (
            -- 1) Aday yatırmalar: şube nakit yatırması, tutar "eşiğin hemen altı" bandında.
            --    TXN value_date ile taranır (partition pruning); defterden yalnız
            --    müşteri (alacak) bacağı alınır.
            WITH dep AS (
                SELECT /*+ LEADING(t l) USE_NL(l) INDEX(l ledger_txn_ix) */
                       l.account_id, l.entry_at, t.txn_id, t.amount
                  FROM txn t
                  JOIN ledger_entry l ON l.txn_id = t.txn_id AND l.dc_flag = 'C' AND l.account_id IS NOT NULL
                 WHERE t.value_date >= TRUNC(v_from)
                   AND t.value_date <  p_date + 1
                   AND t.txn_type = 'DEPOSIT' AND t.channel = 'BRANCH' AND t.status = 'C'
                   AND t.amount >= v_lo AND t.amount < v_thr
                   AND l.entry_at >= v_from AND l.entry_at < p_date + 1
            ),
            -- 2) Kayan pencere: her yatırma için "bu yatırma dahil önceki v_h saat" içindeki
            --    adet, toplam ve ilk yatırma. RANGE + INTERVAL: satır sayısı değil zaman
            --    aralığı. (ROWS olsaydı "son 5 satır" olurdu, süre bakılmazdı.)
            win AS (
                SELECT d.*,
                       COUNT(*)    OVER (PARTITION BY d.account_id ORDER BY d.entry_at
                                         RANGE BETWEEN NUMTODSINTERVAL(v_h, 'HOUR') PRECEDING AND CURRENT ROW) AS cnt,
                       SUM(d.amount) OVER (PARTITION BY d.account_id ORDER BY d.entry_at
                                         RANGE BETWEEN NUMTODSINTERVAL(v_h, 'HOUR') PRECEDING AND CURRENT ROW) AS total,
                       MIN(d.entry_at) OVER (PARTITION BY d.account_id ORDER BY d.entry_at
                                         RANGE BETWEEN NUMTODSINTERVAL(v_h, 'HOUR') PRECEDING AND CURRENT ROW) AS w_from,
                       FIRST_VALUE(d.txn_id) OVER (PARTITION BY d.account_id ORDER BY d.entry_at
                                         RANGE BETWEEN NUMTODSINTERVAL(v_h, 'HOUR') PRECEDING AND CURRENT ROW) AS first_txn
                  FROM dep d
            ),
            -- 3) Koşulu sağlayan ve p_date'te biten pencereler; hesap başına en kalabalığı
            best AS (
                SELECT w.*,
                       ROW_NUMBER() OVER (PARTITION BY w.account_id ORDER BY w.cnt DESC, w.total DESC, w.entry_at) AS rn
                  FROM win w
                 WHERE w.entry_at >= p_date AND w.entry_at < p_date + 1
                   AND w.cnt >= v_min AND w.total >= v_thr
            )
            SELECT p_date AS business_date, b.account_id, ac.customer_id,
                   TO_CHAR(b.first_txn) AS alert_key,
                   b.w_from AS window_from, b.entry_at AS window_to,
                   b.cnt AS txn_count, b.total AS total_amount,
                   ROUND(b.total / v_thr, 2) AS score,
                   SUBSTR(b.cnt || ' nakit yatırma ' || v_h || ' saat içinde, eşik ' || v_thr || ': ' ||
                          (SELECT LISTAGG(x.txn_id || '=' || TO_CHAR(x.amount, 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,'''),
                                          '; ' ON OVERFLOW TRUNCATE '...') WITHIN GROUP (ORDER BY x.entry_at, x.txn_id)
                             FROM dep x
                            WHERE x.account_id = b.account_id AND x.entry_at BETWEEN b.w_from AND b.entry_at),
                          1, 4000) AS details
              FROM best b
              JOIN account ac ON ac.account_id = b.account_id
             WHERE b.rn = 1
        ) s
        ON (a.rule_code = p_rule.rule_code AND a.business_date = s.business_date
            AND a.account_id = s.account_id AND a.alert_key = s.alert_key)
        WHEN MATCHED THEN UPDATE SET
            a.customer_id = s.customer_id, a.window_from = s.window_from, a.window_to = s.window_to,
            a.txn_count = s.txn_count, a.total_amount = s.total_amount, a.score = s.score,
            a.details = s.details, a.last_run_at = p_stamp
            WHERE a.status = 'OPEN'
        WHEN NOT MATCHED THEN INSERT
            (rule_code, business_date, account_id, customer_id, alert_key, window_from, window_to,
             txn_count, total_amount, score, details, last_run_at)
            VALUES (p_rule.rule_code, s.business_date, s.account_id, s.customer_id, s.alert_key,
                    s.window_from, s.window_to, s.txn_count, s.total_amount, s.score, s.details, p_stamp);
    END rule_structuring;

    -- ---------------------------------------------------------------
    -- Kural 2: CIRCULAR (döngüsel havale)
    -- ---------------------------------------------------------------
    PROCEDURE rule_circular (p_date IN DATE, p_rule IN aml_rule%ROWTYPE, p_stamp IN TIMESTAMP) IS
        v_h     NUMBER := p_rule.window_hours;
        v_minl  NUMBER := p_rule.min_count;     -- en kısa halka (adım sayısı)
        v_maxl  NUMBER := p_rule.max_count;     -- en uzun halka
        v_ratio NUMBER := p_rule.ratio_pct;
        v_min   NUMBER := p_rule.min_amount;
        v_from  DATE;
    BEGIN
        need(p_rule.rule_code, 'window_hours', p_rule.window_hours);
        need(p_rule.rule_code, 'min_count',    p_rule.min_count);
        need(p_rule.rule_code, 'max_count',    p_rule.max_count);
        need(p_rule.rule_code, 'ratio_pct',    p_rule.ratio_pct);
        need(p_rule.rule_code, 'min_amount',   p_rule.min_amount);
        IF p_rule.min_count > p_rule.max_count OR p_rule.ratio_pct > 100 THEN
            RAISE_APPLICATION_ERROR(c_err_bad_param,
                p_rule.rule_code || ': min_count <= max_count ve ratio_pct <= 100 olmalı');
        END IF;
        v_from := p_date - v_h / 24;

        MERGE INTO aml_alert a
        USING (
            -- 1) Kenarlar (edge): her havale "gönderen -> alıcı" oku; tutar eşiğin üstünde olanlar.
            --    Doğal havaleler küçük tutarlı olduğundan eşik, arama alanını çok daraltır.
            WITH edges AS (
                SELECT /*+ LEADING(t d c) USE_NL(d c) INDEX(d ledger_txn_ix) INDEX(c ledger_txn_ix) */
                       t.txn_id, d.account_id AS from_acc, c.account_id AS to_acc, t.amount, d.entry_at
                  FROM txn t
                  JOIN ledger_entry d ON d.txn_id = t.txn_id AND d.dc_flag = 'D' AND d.account_id IS NOT NULL
                  JOIN ledger_entry c ON c.txn_id = t.txn_id AND c.dc_flag = 'C' AND c.account_id IS NOT NULL
                 WHERE t.value_date >= TRUNC(v_from)
                   AND t.value_date <  p_date + 1
                   AND t.txn_type = 'TRANSFER' AND t.status = 'C' AND t.amount >= v_min
                   AND d.entry_at >= v_from AND d.entry_at < p_date + 1
            ),
            -- 2) Recursive WITH: zincir ilk havaleyle başlar, her adımda alıcının yaptığı
            --    sonraki havale eklenir. Bir adımın eklenmesi için:
            --      * önceki havaleden SONRA olmalı ((entry_at, txn_id) sırası)
            --      * ilk havaleden en çok v_h saat sonra olmalı (pencere)
            --      * tutar öncekinin %ratio'su ile %100'ü arasında olmalı
            --      * alıcı, zincirde daha önce geçmemeli (yol kontrolü); tek istisna zincirin
            --        başladığı hesaptır: halka kapanır ve zincir orada biter
            --    Yol kontrolü (INSTR) CYCLE yan tümcesi yerine seçildi: kapanış adımı
            --    "döngü" sayılıp atılmaz, kapanan halka da sonuç olarak alınır.
            --    Uzunluk v_maxl ile sınırlı: zincir sonsuza gidemez.
            --    Halka zaman sırasındaki İLK havaleden başlatıldığı için her halka bir kez bulunur.
            chain (start_acc, cur_acc, lvl, path, txn_path, first_txn, first_at, last_at, last_txn, last_amt, total) AS (
                SELECT e.from_acc, e.to_acc, 1, '/' || e.from_acc || '/' || e.to_acc || '/', TO_CHAR(e.txn_id),
                       e.txn_id, e.entry_at, e.entry_at, e.txn_id, e.amount, e.amount
                  FROM edges e
                UNION ALL
                SELECT c.start_acc, e.to_acc, c.lvl + 1, c.path || e.to_acc || '/', c.txn_path || '>' || e.txn_id,
                       c.first_txn, c.first_at, e.entry_at, e.txn_id, e.amount, c.total + e.amount
                  FROM chain c
                  JOIN edges e ON e.from_acc = c.cur_acc
                 WHERE c.cur_acc <> c.start_acc                              -- kapanmış halka büyümez
                   AND c.lvl < v_maxl
                   AND (e.entry_at > c.last_at OR (e.entry_at = c.last_at AND e.txn_id > c.last_txn))
                   AND e.entry_at <= c.first_at + NUMTODSINTERVAL(v_h, 'HOUR')
                   AND e.amount <= c.last_amt AND e.amount >= c.last_amt * v_ratio / 100
                   AND (e.to_acc = c.start_acc OR INSTR(c.path, '/' || e.to_acc || '/') = 0)
            )
            -- 3) Başladığı hesaba dönen, yeterince uzun ve p_date'te kapanan zincirler
            SELECT p_date AS business_date, ch.start_acc AS account_id, ac.customer_id,
                   TO_CHAR(ch.first_txn) AS alert_key,
                   ch.first_at AS window_from, ch.last_at AS window_to,
                   ch.lvl AS txn_count, ch.total AS total_amount, ch.lvl AS score,
                   SUBSTR('Halka (hesaplar): ' || REPLACE(TRIM('/' FROM ch.path), '/', ' > ') ||
                          '; işlemler: ' || ch.txn_path, 1, 4000) AS details
              FROM chain ch
              JOIN account ac ON ac.account_id = ch.start_acc
             WHERE ch.cur_acc = ch.start_acc
               AND ch.lvl >= v_minl
               AND ch.last_at >= p_date AND ch.last_at < p_date + 1
        ) s
        ON (a.rule_code = p_rule.rule_code AND a.business_date = s.business_date
            AND a.account_id = s.account_id AND a.alert_key = s.alert_key)
        WHEN MATCHED THEN UPDATE SET
            a.customer_id = s.customer_id, a.window_from = s.window_from, a.window_to = s.window_to,
            a.txn_count = s.txn_count, a.total_amount = s.total_amount, a.score = s.score,
            a.details = s.details, a.last_run_at = p_stamp
            WHERE a.status = 'OPEN'
        WHEN NOT MATCHED THEN INSERT
            (rule_code, business_date, account_id, customer_id, alert_key, window_from, window_to,
             txn_count, total_amount, score, details, last_run_at)
            VALUES (p_rule.rule_code, s.business_date, s.account_id, s.customer_id, s.alert_key,
                    s.window_from, s.window_to, s.txn_count, s.total_amount, s.score, s.details, p_stamp);
    END rule_circular;

    -- ---------------------------------------------------------------
    -- Kural 3: PASS_THROUGH (geçiş hesabı / mule)
    -- ---------------------------------------------------------------
    PROCEDURE rule_pass_through (p_date IN DATE, p_rule IN aml_rule%ROWTYPE, p_stamp IN TIMESTAMP) IS
        v_h     NUMBER := p_rule.window_hours;
        v_minr  NUMBER := p_rule.min_count;     -- en az farklı alıcı
        v_ratio NUMBER := p_rule.ratio_pct;     -- çıkışlar girişin en az yüzde kaçı
        v_in    NUMBER := p_rule.min_amount;    -- "büyük giriş" alt sınırı
        v_from  DATE;
    BEGIN
        need(p_rule.rule_code, 'window_hours', p_rule.window_hours);
        need(p_rule.rule_code, 'min_count',    p_rule.min_count);
        need(p_rule.rule_code, 'ratio_pct',    p_rule.ratio_pct);
        need(p_rule.rule_code, 'min_amount',   p_rule.min_amount);
        v_from := p_date - v_h / 24;

        MERGE INTO aml_alert a
        USING (
            -- 1) Havale bacakları: her havalenin müşteri bacağı + karşı hesap (cp_acc).
            --    D = hesaptan çıkış, C = hesaba giriş. Yalnız ilgili günlerin partition'ları.
            WITH xfer AS (
                SELECT /*+ MATERIALIZE LEADING(t l o) USE_NL(l o) INDEX(l ledger_txn_ix) INDEX(o ledger_txn_ix) */
                       l.account_id, l.dc_flag, l.entry_at, t.txn_id, t.amount, o.account_id AS cp_acc
                  FROM txn t
                  JOIN ledger_entry l ON l.txn_id = t.txn_id AND l.account_id IS NOT NULL
                  JOIN ledger_entry o ON o.txn_id = t.txn_id AND o.account_id IS NOT NULL AND o.dc_flag <> l.dc_flag
                 WHERE t.value_date >= TRUNC(v_from)
                   AND t.value_date <  p_date + 1
                   AND t.txn_type = 'TRANSFER' AND t.status = 'C'
                   AND l.entry_at >= v_from AND l.entry_at < p_date + 1
            ),
            -- 2) Aday hesaplar: pencerede "büyük giriş" almış olanlar. Örüntü yalnız bunlara uygulanır.
            cand AS (
                SELECT DISTINCT account_id FROM xfer WHERE dc_flag = 'C' AND amount >= v_in
            ),
            -- 3) MATCH_RECOGNIZE: her hesabın hareketlerini zaman sırasıyla gezer ve
            --    "büyük giriş, ardından (çıkış ya da küçük giriş)*" örüntüsünü arar.
            --      big_in   : büyük giriş (eşik üstü alacak)
            --      out      : çıkış (borç), büyük girişten en çok v_h saat sonra
            --      small_in : arada gelen küçük girişler örüntüyü bozmasın diye serbest
            --    İkinci bir büyük giriş gelirse eşleşme biter ve yenisi başlar.
            --    ALL ROWS PER MATCH: eşleşen her satır döner, CLASSIFIER() satırın hangi
            --    değişkene uyduğunu söyler (alıcı sayısını aşağıda saymak için).
            m AS (
                SELECT *
                  FROM (SELECT x.* FROM xfer x WHERE x.account_id IN (SELECT account_id FROM cand))
                MATCH_RECOGNIZE (
                    PARTITION BY account_id
                    ORDER BY entry_at, txn_id
                    MEASURES MATCH_NUMBER()        AS mno,
                             CLASSIFIER()          AS cls,
                             FIRST(big_in.txn_id)  AS in_txn,
                             FIRST(big_in.amount)  AS in_amount,
                             FIRST(big_in.entry_at) AS in_at
                    ALL ROWS PER MATCH
                    AFTER MATCH SKIP PAST LAST ROW
                    PATTERN (big_in (out | small_in)*)
                    DEFINE big_in   AS dc_flag = 'C' AND amount >= v_in,
                           out      AS dc_flag = 'D'
                                       AND entry_at <= FIRST(big_in.entry_at) + NUMTODSINTERVAL(v_h, 'HOUR'),
                           small_in AS dc_flag = 'C' AND amount < v_in
                                       AND entry_at <= FIRST(big_in.entry_at) + NUMTODSINTERVAL(v_h, 'HOUR')
                )
            ),
            -- 4) Eşleşme başına özet: kaç farklı alıcı, çıkış toplamı, son çıkış
            agg AS (
                SELECT account_id, mno,
                       MAX(in_txn)    AS in_txn,
                       MAX(in_amount) AS in_amount,
                       MIN(in_at)     AS in_at,
                       COUNT(CASE WHEN cls = 'OUT' THEN 1 END)                  AS outs,
                       COUNT(DISTINCT CASE WHEN cls = 'OUT' THEN cp_acc END)    AS recipients,
                       SUM(CASE WHEN cls = 'OUT' THEN amount END)               AS out_total,
                       MAX(CASE WHEN cls = 'OUT' THEN entry_at END)             AS last_out,
                       LISTAGG(CASE WHEN cls = 'OUT'
                                    THEN txn_id || '>' || cp_acc || '=' ||
                                         TO_CHAR(amount, 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''') END,
                               '; ' ON OVERFLOW TRUNCATE '...') WITHIN GROUP (ORDER BY entry_at, txn_id) AS out_list
                  FROM m
                 GROUP BY account_id, mno
            )
            SELECT p_date AS business_date, g.account_id, ac.customer_id,
                   TO_CHAR(g.in_txn) AS alert_key,
                   g.in_at AS window_from, g.last_out AS window_to,
                   g.outs + 1 AS txn_count, g.out_total AS total_amount,
                   ROUND(g.out_total / g.in_amount * 100, 2) AS score,
                   SUBSTR('Giriş ' || g.in_txn || '=' || TO_CHAR(g.in_amount, 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                          '; ' || g.recipients || ' farklı alıcıya ' || g.outs ||
                          ' çıkış (işlem>alıcı hesap=tutar): ' || g.out_list, 1, 4000) AS details
              FROM agg g
              JOIN account ac ON ac.account_id = g.account_id
             WHERE g.recipients >= v_minr
               AND g.out_total >= g.in_amount * v_ratio / 100
               AND g.last_out >= p_date AND g.last_out < p_date + 1
        ) s
        ON (a.rule_code = p_rule.rule_code AND a.business_date = s.business_date
            AND a.account_id = s.account_id AND a.alert_key = s.alert_key)
        WHEN MATCHED THEN UPDATE SET
            a.customer_id = s.customer_id, a.window_from = s.window_from, a.window_to = s.window_to,
            a.txn_count = s.txn_count, a.total_amount = s.total_amount, a.score = s.score,
            a.details = s.details, a.last_run_at = p_stamp
            WHERE a.status = 'OPEN'
        WHEN NOT MATCHED THEN INSERT
            (rule_code, business_date, account_id, customer_id, alert_key, window_from, window_to,
             txn_count, total_amount, score, details, last_run_at)
            VALUES (p_rule.rule_code, s.business_date, s.account_id, s.customer_id, s.alert_key,
                    s.window_from, s.window_to, s.txn_count, s.total_amount, s.score, s.details, p_stamp);
    END rule_pass_through;

    -- ---------------------------------------------------------------
    -- Kural 4: PROFILE (profil dışı tutar)
    -- ---------------------------------------------------------------
    PROCEDURE rule_profile (p_date IN DATE, p_rule IN aml_rule%ROWTYPE, p_stamp IN TIMESTAMP) IS
        v_min   NUMBER := p_rule.min_amount;
        v_mult  NUMBER := p_rule.multiplier;
        v_sigma NUMBER := p_rule.sigma_mult;
        v_lb    NUMBER := p_rule.lookback_months;
        v_cnt   NUMBER := p_rule.min_count;     -- en az geçmiş çıkış sayısı
    BEGIN
        need(p_rule.rule_code, 'min_amount',      p_rule.min_amount);
        need(p_rule.rule_code, 'multiplier',      p_rule.multiplier);
        need(p_rule.rule_code, 'sigma_mult',      p_rule.sigma_mult);
        need(p_rule.rule_code, 'lookback_months', p_rule.lookback_months);
        need(p_rule.rule_code, 'min_count',       p_rule.min_count);

        MERGE INTO aml_alert a
        USING (
            -- 1) Aday işlemler: o günkü, tutarı alt sınırın üstündeki çıkışlar. Alt sınır
            --    aday sayısını birkaça indirir; pahalı kısım (geçmiş) yalnız bunlar için çalışır.
            WITH cand AS (
                SELECT /*+ LEADING(t l) USE_NL(l) INDEX(l ledger_txn_ix) */
                       l.account_id, l.txn_id, l.amount, l.entry_at, t.txn_type
                  FROM txn t
                  JOIN ledger_entry l ON l.txn_id = t.txn_id AND l.dc_flag = 'D' AND l.account_id IS NOT NULL
                 WHERE t.value_date = p_date AND t.status = 'C' AND t.amount >= v_min
            ),
            -- 2) Geçmiş: aday hesapların bugünden önceki v_lb aydaki çıkışları. (account_id, entry_at)
            --    index'iyle yalnız bu hesapların satırları okunur; defterin tamamı taranmaz.
            hist AS (
                SELECT /*+ LEADING(c h) USE_NL(h) INDEX(h ledger_account_ix) */
                       c.txn_id, COUNT(*) AS cnt, AVG(h.amount) AS av, STDDEV(h.amount) AS sd
                  FROM cand c
                  JOIN ledger_entry h ON h.account_id = c.account_id AND h.dc_flag = 'D'
                                     AND h.entry_at >= ADD_MONTHS(p_date, -v_lb)
                                     AND h.entry_at <  p_date
                 GROUP BY c.txn_id
            )
            -- 3) Üç koşulun üçü birden: ortalamanın v_mult katı, ortalama + v_sigma sapma ve
            --    yeterli geçmiş. Geçmişi az olan hesapta ortalama güvenilmez; uyarı üretilmez.
            SELECT p_date AS business_date, c.account_id, ac.customer_id,
                   TO_CHAR(c.txn_id) AS alert_key,
                   c.entry_at AS window_from, c.entry_at AS window_to,
                   1 AS txn_count, c.amount AS total_amount,
                   ROUND(c.amount / h.av, 2) AS score,
                   SUBSTR('İşlem ' || c.txn_id || ' (' || c.txn_type || ') ' ||
                          TO_CHAR(c.amount, 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                          '; son ' || v_lb || ' ay: ' || h.cnt || ' çıkış, ortalama ' ||
                          TO_CHAR(h.av, 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                          ', std. sapma ' || TO_CHAR(NVL(h.sd, 0), 'FM999999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''') ||
                          '; tutar ortalamanın ' || TO_CHAR(c.amount / h.av, 'FM9990.0', 'NLS_NUMERIC_CHARACTERS=''.,''') || ' katı',
                          1, 4000) AS details
              FROM cand c
              JOIN hist h ON h.txn_id = c.txn_id
              JOIN account ac ON ac.account_id = c.account_id
             WHERE h.cnt >= v_cnt
               AND c.amount >= v_mult * h.av
               AND c.amount >= h.av + v_sigma * NVL(h.sd, 0)
        ) s
        ON (a.rule_code = p_rule.rule_code AND a.business_date = s.business_date
            AND a.account_id = s.account_id AND a.alert_key = s.alert_key)
        WHEN MATCHED THEN UPDATE SET
            a.customer_id = s.customer_id, a.window_from = s.window_from, a.window_to = s.window_to,
            a.txn_count = s.txn_count, a.total_amount = s.total_amount, a.score = s.score,
            a.details = s.details, a.last_run_at = p_stamp
            WHERE a.status = 'OPEN'
        WHEN NOT MATCHED THEN INSERT
            (rule_code, business_date, account_id, customer_id, alert_key, window_from, window_to,
             txn_count, total_amount, score, details, last_run_at)
            VALUES (p_rule.rule_code, s.business_date, s.account_id, s.customer_id, s.alert_key,
                    s.window_from, s.window_to, s.txn_count, s.total_amount, s.score, s.details, p_stamp);
    END rule_profile;

    -- ---------------------------------------------------------------
    -- Tek kuralı çalıştırır, bayat OPEN uyarıları siler, özet yazar
    -- ---------------------------------------------------------------
    PROCEDURE run_one (p_date IN DATE, p_rule_code IN VARCHAR2) IS
        v_rule    aml_rule%ROWTYPE := get_rule(p_rule_code);
        v_stamp   TIMESTAMP;
        v_t0      TIMESTAMP := SYSTIMESTAMP;
        v_deleted PLS_INTEGER;
        v_total   PLS_INTEGER;
        v_new     PLS_INTEGER;
    BEGIN
        IF v_rule.is_active = 'N' THEN
            DBMS_OUTPUT.PUT_LINE(RPAD(p_rule_code, 13) || ': pasif, atlandı');
            RETURN;
        END IF;

        v_stamp := SYSTIMESTAMP;   -- bu çalıştırmanın damgası: bulunan uyarılar bunu taşır
        CASE p_rule_code
            WHEN c_rule_structuring  THEN rule_structuring (p_date, v_rule, v_stamp);
            WHEN c_rule_circular     THEN rule_circular    (p_date, v_rule, v_stamp);
            WHEN c_rule_pass_through THEN rule_pass_through(p_date, v_rule, v_stamp);
            WHEN c_rule_profile      THEN rule_profile     (p_date, v_rule, v_stamp);
        END CASE;

        -- Bu çalıştırmada artık bulunmayan OPEN uyarı bayattır (parametre ya da veri değişmiş).
        -- İşlenmiş (OPEN olmayan) uyarıya dokunulmaz.
        DELETE FROM aml_alert
         WHERE rule_code = p_rule_code AND business_date = p_date
           AND status = 'OPEN' AND last_run_at < v_stamp;
        v_deleted := SQL%ROWCOUNT;

        SELECT COUNT(*), COUNT(CASE WHEN created_at >= v_stamp THEN 1 END)
          INTO v_total, v_new
          FROM aml_alert
         WHERE rule_code = p_rule_code AND business_date = p_date;

        DBMS_OUTPUT.PUT_LINE(RPAD(p_rule_code, 13) || ': ' || LPAD(v_total, 4) || ' uyarı (yeni ' || v_new ||
                             ', silinen bayat ' || v_deleted || '), ' || ms_since(v_t0) || ' ms');
    END run_one;

    PROCEDURE run_rules (p_date IN DATE, p_rule IN VARCHAR2 DEFAULT NULL) IS
        v_date DATE := TRUNC(p_date);
        v_rule VARCHAR2(20) := UPPER(TRIM(p_rule));
        v_t0   TIMESTAMP := SYSTIMESTAMP;
    BEGIN
        SAVEPOINT before_run;
        IF p_date IS NULL THEN
            RAISE_APPLICATION_ERROR(c_err_bad_date, 'Tarih boş');
        END IF;
        IF v_rule IS NOT NULL AND v_rule NOT IN (c_rule_structuring, c_rule_circular, c_rule_pass_through, c_rule_profile) THEN
            RAISE_APPLICATION_ERROR(c_err_bad_rule, 'Bilinmeyen kural: ' || p_rule);
        END IF;

        DBMS_OUTPUT.PUT_LINE('AML kuralları, iş günü ' || TO_CHAR(v_date, 'YYYY-MM-DD'));
        IF v_rule IS NULL THEN
            run_one(v_date, c_rule_structuring);
            run_one(v_date, c_rule_circular);
            run_one(v_date, c_rule_pass_through);
            run_one(v_date, c_rule_profile);
        ELSE
            run_one(v_date, v_rule);
        END IF;
        COMMIT;   -- tek COMMIT: ya hepsi ya hiçbiri
        DBMS_OUTPUT.PUT_LINE('Toplam süre: ' || ms_since(v_t0) || ' ms');
    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK TO before_run;
            RAISE;
    END run_rules;

END aml_pkg;
/

SHOW ERRORS PACKAGE aml_pkg
SHOW ERRORS PACKAGE BODY aml_pkg
