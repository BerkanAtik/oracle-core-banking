-- Aşama 4: BANKDB'nin kendi sorgularının gerçek planını ve okuma
-- istatistiklerini görebilmesi için izleme görünümlerine okuma yetkisi.
-- SYSDBA ile çalıştırılır (yalnız kurulum için):
--   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/02_grant_monitoring.sql"
--
-- En az yetki ilkesi: SELECT_CATALOG_ROLE ya da SELECT ANY DICTIONARY
-- verilmez; yalnız DBMS_XPLAN.DISPLAY_CURSOR ve oturum istatistiklerinin
-- ihtiyaç duyduğu altı görünüm. V$ adları birer synonym'dir, yetki
-- asıl nesneye (SYS.V_$...) verilir.

WHENEVER SQLERROR EXIT FAILURE

ALTER SESSION SET CONTAINER = FREEPDB1;

-- Not: sqlplus komut sonunu satırın SONUNDAKİ ';' ile anlar. Açıklamayı
-- ';' işaretinden sonra aynı satıra yazınca komut çalışmaz; ayrı satırda.

-- son çalışan sorgunun sql_id'si
GRANT SELECT ON sys.v_$session TO bankdb;
-- imleç (cursor) bilgisi
GRANT SELECT ON sys.v_$sql TO bankdb;
-- gerçek çalışma planı
GRANT SELECT ON sys.v_$sql_plan TO bankdb;
-- plan adımı başına gerçek satır sayısı ve okuma
GRANT SELECT ON sys.v_$sql_plan_statistics_all TO bankdb;
-- kendi oturumunun sayaçları
GRANT SELECT ON sys.v_$mystat TO bankdb;
-- sayaç adları
GRANT SELECT ON sys.v_$statname TO bankdb;

PROMPT Yetkiler verildi.
EXIT
