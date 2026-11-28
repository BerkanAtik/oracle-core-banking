-- =====================================================================
-- Aşama 4: sıkıştırmadan sonra global index'leri yeniden kurar.
-- BANKDB ile, 03_compress_old_partitions.sql'den sonra çalıştırılır.
--
-- Neden gerekli: MOVE PARTITION ... UPDATE INDEXES, global index'i satır
-- satır günceller (eski adres silinir, yeni adres eklenir). Silinen
-- girişlerin yeri blokta boş kalır; index büyür ama içi seyrekleşir.
-- Ölçüm: LEDGER_TXN_IX sıkıştırmadan sonra 853 MB oldu.
-- Local index'te bu olmaz: taşınan partition'ın index parçası baştan kurulur.
--
-- REBUILD ONLINE: index yeniden kurulurken tabloya yazma sürer (havale
-- durmaz). Eski index yeni kopya bitene kadar kullanılır; bu sırada geçici
-- olarak iki kopya kadar yer gerekir.
-- Yeniden çalıştırılabilir; her seferinde yalnız global index'leri kurar.
-- =====================================================================

SET SERVEROUTPUT ON
SET TIMING ON

-- Önce: index boyutları (MB)
COLUMN index_name FORMAT A18
COLUMN table_name FORMAT A14

SELECT i.table_name, i.index_name, i.partitioned,
       ROUND(SUM(s.bytes) / 1048576) AS mb
  FROM user_indexes i
  JOIN user_segments s ON s.segment_name = i.index_name
 WHERE i.table_name IN ('TXN', 'LEDGER_ENTRY')
 GROUP BY i.table_name, i.index_name, i.partitioned
 ORDER BY 1, 2;

BEGIN
    FOR i IN (SELECT index_name
                FROM user_indexes
               WHERE table_name IN ('TXN', 'LEDGER_ENTRY')
                 AND partitioned = 'NO'
               ORDER BY index_name)
    LOOP
        EXECUTE IMMEDIATE 'ALTER INDEX ' || i.index_name || ' REBUILD ONLINE';
        DBMS_OUTPUT.PUT_LINE(i.index_name || ' yeniden kuruldu.');
    END LOOP;
END;
/

-- Sonra: index boyutları (MB)
SELECT i.table_name, i.index_name, i.partitioned,
       ROUND(SUM(s.bytes) / 1048576) AS mb
  FROM user_indexes i
  JOIN user_segments s ON s.segment_name = i.index_name
 WHERE i.table_name IN ('TXN', 'LEDGER_ENTRY')
 GROUP BY i.table_name, i.index_name, i.partitioned
 ORDER BY 1, 2;

-- Hiçbir index bozulmamış olmalı (0 satır)
SELECT index_name, status FROM user_indexes
 WHERE table_name IN ('TXN', 'LEDGER_ENTRY') AND status NOT IN ('VALID', 'N/A')
UNION ALL
SELECT index_name || ':' || partition_name, status FROM user_ind_partitions
 WHERE status <> 'USABLE'
   AND index_name IN (SELECT index_name FROM user_indexes
                       WHERE table_name IN ('TXN', 'LEDGER_ENTRY'));
