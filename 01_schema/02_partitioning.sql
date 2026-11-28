-- =====================================================================
-- Aşama 4: TXN ve LEDGER_ENTRY tablolarını aylık partition'a böler.
-- BANKDB ile, veri yüklendikten sonra çalıştırılır (Oracle 12.2+ / 19c).
--
-- Dolu tablo ONLINE çevrilir: çevirme sürerken tabloya okuma ve yazma
-- devam edebilir; Oracle arka planda yeni bölümlü kopyayı kurar, arada
-- gelen değişiklikleri bir günlükte (journal) tutup sonunda uygular.
-- Geçici olarak tablonun bir kopyası kadar ek disk gerekir (~2,2 GB).
--
-- Yeniden çalıştırılabilir: zaten bölünmüş tablo atlanır.
-- =====================================================================

SET SERVEROUTPUT ON
SET TIMING ON

-- 1) TXN: valör tarihine (value_date) göre aylık interval partition
--    Interval: ilk sınırdan sonrası için Oracle her yeni ay ilk satır
--    geldiğinde o ayın partition'ını kendiliğinden açar.
--    Index kararları:
--      txn_pk, txn_ref_uk, txn_reversal_uk -> GLOBAL
--      Unique index partition anahtarını (value_date) içermiyorsa local
--      olamaz: her partition yalnız kendi içinde tekilliği denetlerdi.
DECLARE
    v_count  PLS_INTEGER;
    v_first  DATE;
BEGIN
    SELECT COUNT(*) INTO v_count FROM user_part_tables WHERE table_name = 'TXN';
    IF v_count > 0 THEN
        DBMS_OUTPUT.PUT_LINE('TXN zaten bölünmüş, atlandı.');
        RETURN;
    END IF;

    -- İlk sınır: en eski işlemin ayı. Ondan önceki ilk partition boş kalır.
    SELECT NVL(TRUNC(MIN(value_date), 'MM'), TRUNC(SYSDATE, 'MM')) INTO v_first FROM txn;

    EXECUTE IMMEDIATE q'[
        ALTER TABLE txn MODIFY
        PARTITION BY RANGE (value_date) INTERVAL (NUMTOYMINTERVAL(1, 'MONTH'))
        (PARTITION p_initial VALUES LESS THAN (DATE ']' || TO_CHAR(v_first, 'YYYY-MM-DD') || q'['))
        ONLINE
        UPDATE INDEXES (
            txn_pk          GLOBAL,
            txn_ref_uk      GLOBAL,
            txn_reversal_uk GLOBAL
        )]';
    DBMS_OUTPUT.PUT_LINE('TXN bölündü, ilk sınır ' || TO_CHAR(v_first, 'YYYY-MM-DD'));
END;
/

-- 2) LEDGER_ENTRY: kayıt zamanına (entry_at) göre aylık interval partition
--    Index kararları:
--      ledger_entry_pk   -> GLOBAL (unique, partition anahtarını içermiyor)
--      ledger_txn_ix     -> GLOBAL: "bu işlemin satırları" sorgusunda tarih yok;
--                           local olsaydı 25 partition'ın index'ine ayrı ayrı bakardı
--      ledger_account_ix -> LOCAL:  ekstre sorgusu hep tarih aralığıyla gelir,
--                           yalnız o ayların index'i okunur
--      ledger_gl_ix      -> (gl_account_id) yerine (gl_account_id, entry_at) LOCAL:
--                           iç hesabın milyonlarca satırı var, tarihsiz index
--                           "Kasa'nın bugünkü hareketleri" için hepsini tarar
DECLARE
    v_count  PLS_INTEGER;
    v_first  DATE;
BEGIN
    SELECT COUNT(*) INTO v_count FROM user_part_tables WHERE table_name = 'LEDGER_ENTRY';
    IF v_count > 0 THEN
        DBMS_OUTPUT.PUT_LINE('LEDGER_ENTRY zaten bölünmüş, atlandı.');
        RETURN;
    END IF;

    -- Eski tek kolonlu index'i çevirmeden önce düşür: çevirme sırasında
    -- boşuna yeniden kurulmasın.
    SELECT COUNT(*) INTO v_count FROM user_indexes WHERE index_name = 'LEDGER_GL_IX';
    IF v_count > 0 THEN
        EXECUTE IMMEDIATE 'DROP INDEX ledger_gl_ix';
    END IF;

    SELECT NVL(TRUNC(CAST(MIN(entry_at) AS DATE), 'MM'), TRUNC(SYSDATE, 'MM')) INTO v_first
      FROM ledger_entry;

    EXECUTE IMMEDIATE q'[
        ALTER TABLE ledger_entry MODIFY
        PARTITION BY RANGE (entry_at) INTERVAL (NUMTOYMINTERVAL(1, 'MONTH'))
        (PARTITION p_initial VALUES LESS THAN (TIMESTAMP ']' || TO_CHAR(v_first, 'YYYY-MM-DD') || q'[ 00:00:00'))
        ONLINE
        UPDATE INDEXES (
            ledger_entry_pk   GLOBAL,
            ledger_txn_ix     GLOBAL,
            ledger_account_ix LOCAL
        )]';
    DBMS_OUTPUT.PUT_LINE('LEDGER_ENTRY bölündü, ilk sınır ' || TO_CHAR(v_first, 'YYYY-MM-DD'));

    EXECUTE IMMEDIATE 'CREATE INDEX ledger_gl_ix ON ledger_entry (gl_account_id, entry_at) LOCAL';
    DBMS_OUTPUT.PUT_LINE('ledger_gl_ix (gl_account_id, entry_at) LOCAL kuruldu.');
END;
/

-- 3) Interval partition'lar SYS_P123 gibi adlar alır; okunur olsun diye
--    ayına göre yeniden adlandır (P_2025_01 = Ocak 2025 verisi).
--    HIGH_VALUE kolonu LONG tipindedir ve bir SQL ifadesi metni tutar
--    (ör. TO_DATE(' 2025-02-01 ...')); 19c'de tarihe çevirmek için metni
--    dinamik SQL ile çalıştırmak gerekir.
DECLARE
    v_high  TIMESTAMP;
    v_name  VARCHAR2(30);
BEGIN
    FOR p IN (SELECT table_name, partition_name, high_value
                FROM user_tab_partitions
               WHERE table_name IN ('TXN', 'LEDGER_ENTRY')
                 AND partition_name LIKE 'SYS\_P%' ESCAPE '\')
    LOOP
        EXECUTE IMMEDIATE 'SELECT ' || p.high_value || ' FROM dual' INTO v_high;
        -- Üst sınır bir sonraki ayın ilk günüdür; partition'ın ayı bir öncekidir.
        v_name := 'P_' || TO_CHAR(ADD_MONTHS(CAST(v_high AS DATE), -1), 'YYYY_MM');
        EXECUTE IMMEDIATE 'ALTER TABLE ' || p.table_name
                       || ' RENAME PARTITION ' || p.partition_name || ' TO ' || v_name;
    END LOOP;
END;
/

-- 4) İstatistikler. INCREMENTAL: sonraki toplamalarda yalnız değişen
--    partition'lar okunur, tablo geneli bunlardan birleştirilir.
BEGIN
    FOR t IN (SELECT 'TXN' tn FROM dual UNION ALL SELECT 'LEDGER_ENTRY' FROM dual) LOOP
        DBMS_STATS.SET_TABLE_PREFS(USER, t.tn, 'INCREMENTAL', 'TRUE');
        DBMS_STATS.GATHER_TABLE_STATS(USER, t.tn, cascade => TRUE);
    END LOOP;
END;
/

-- 5) Kontrol: partition sayısı ve index durumları
COLUMN table_name FORMAT A14
COLUMN index_name FORMAT A18
COLUMN locality   FORMAT A8
COLUMN status     FORMAT A8

SELECT table_name, partitioning_type, interval, partition_count
  FROM user_part_tables
 WHERE table_name IN ('TXN', 'LEDGER_ENTRY');

-- Global index: STATUS = VALID olmalı. Local index: her partition USABLE olmalı.
SELECT i.table_name, i.index_name,
       NVL(pi.locality, 'GLOBAL') AS locality,
       CASE WHEN pi.locality IS NULL THEN i.status
            ELSE (SELECT CASE WHEN COUNT(*) = 0 THEN 'USABLE' ELSE COUNT(*) || ' BOZUK' END
                    FROM user_ind_partitions ip
                   WHERE ip.index_name = i.index_name AND ip.status <> 'USABLE')
       END AS status
  FROM user_indexes i
  LEFT JOIN user_part_indexes pi ON pi.index_name = i.index_name
 WHERE i.table_name IN ('TXN', 'LEDGER_ENTRY')
 ORDER BY i.table_name, i.index_name;
