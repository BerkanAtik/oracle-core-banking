-- =====================================================================
-- Aşama 4: eski ayların partition'larını sıkıştırır.
-- BANKDB ile, 02_partitioning.sql'den sonra çalıştırılır.
--
-- Kural: içinde bulunulan ay ve önceki 2 ay sıkıştırılmaz (düzeltme,
-- ters kayıt gelebilir); daha eski aylar kapanmış sayılır.
--
-- ROW STORE COMPRESS BASIC seçildi:
--   - 19c Enterprise Edition'a dahildir, ek lisans istemez.
--   - Yalnız toplu yazmada (MOVE, direct-path insert) sıkıştırır; sonradan
--     güncellenen satır sıkışmamış olarak yeniden yazılır. Kapanmış ayda
--     güncelleme olmadığı için bu sorun değil.
--   - Sürekli güncellenen veri için ROW STORE COMPRESS ADVANCED gerekir
--     (Advanced Compression ayrı lisanslı bir seçenektir; Free'de açık).
--
-- MOVE PARTITION partition'ı yeni bloklara yeniden yazar. UPDATE INDEXES
-- olmasa global index'ler UNUSABLE olur (satırların fiziksel adresi,
-- ROWID, değişir) ve o index'i kullanan sorgu hata verir.
-- Yeniden çalıştırılabilir: zaten sıkıştırılmış partition atlanır.
-- =====================================================================

SET SERVEROUTPUT ON
SET TIMING ON

DECLARE
    v_high   TIMESTAMP;
    v_limit  DATE := ADD_MONTHS(TRUNC(SYSDATE, 'MM'), -2);   -- bu tarihten önce biten aylar
    v_done   PLS_INTEGER := 0;
BEGIN
    FOR p IN (SELECT table_name, partition_name, high_value
                FROM user_tab_partitions
               WHERE table_name IN ('TXN', 'LEDGER_ENTRY')
                 AND compression = 'DISABLED'
               ORDER BY table_name, partition_position)
    LOOP
        EXECUTE IMMEDIATE 'SELECT ' || p.high_value || ' FROM dual' INTO v_high;
        IF CAST(v_high AS DATE) <= v_limit THEN
            EXECUTE IMMEDIATE 'ALTER TABLE ' || p.table_name
                           || ' MOVE PARTITION ' || p.partition_name
                           || ' ROW STORE COMPRESS BASIC UPDATE INDEXES';
            v_done := v_done + 1;
        END IF;
    END LOOP;
    DBMS_OUTPUT.PUT_LINE(v_done || ' partition sıkıştırıldı.');
END;
/

-- MOVE sonrası istatistikler (INCREMENTAL: yalnız değişen partition'lar)
BEGIN
    DBMS_STATS.GATHER_TABLE_STATS(USER, 'TXN', cascade => TRUE);
    DBMS_STATS.GATHER_TABLE_STATS(USER, 'LEDGER_ENTRY', cascade => TRUE);
END;
/

-- Kontrol: tablo başına sıkıştırılmış / sıkıştırılmamış boyut
COLUMN table_name FORMAT A14
COLUMN compression FORMAT A11

SELECT p.table_name, p.compression,
       COUNT(*)                          AS partitions,
       ROUND(SUM(s.bytes) / 1048576)     AS mb
  FROM user_tab_partitions p
  LEFT JOIN user_segments s
         ON s.segment_name = p.table_name AND s.partition_name = p.partition_name
 WHERE p.table_name IN ('TXN', 'LEDGER_ENTRY')
 GROUP BY p.table_name, p.compression
 ORDER BY 1, 2;

-- Hiçbir index bozulmamış olmalı (0 satır)
SELECT index_name, status FROM user_indexes
 WHERE table_name IN ('TXN', 'LEDGER_ENTRY') AND status NOT IN ('VALID', 'N/A')
UNION ALL
SELECT index_name || ':' || partition_name, status FROM user_ind_partitions
 WHERE status <> 'USABLE'
   AND index_name IN (SELECT index_name FROM user_indexes
                       WHERE table_name IN ('TXN', 'LEDGER_ENTRY'));
