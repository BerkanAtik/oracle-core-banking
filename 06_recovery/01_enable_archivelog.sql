-- =====================================================================
-- Aşama 8: arşiv modu (ARCHIVELOG) ve hızlı kurtarma alanı (FRA)
-- SYSDBA ile çalıştırılır. Veritabanını KAPATIP AÇAR: kimse bağlıyken çalıştırma.
--   $env:ORACLE_SID='FREE'; sqlplus -S -L "/ as sysdba" "@06_recovery/01_enable_archivelog.sql"
--
-- Ön koşul (PowerShell, bir kez):
--   New-Item -ItemType Directory -Force C:\app\berka\product\26ai\fast_recovery_area
--
-- Neden:
--   NOARCHIVELOG'da dolan redo log dosyası üzerine yazılır. Yedekten geri
--   dönülebilir, ama yedekten sonraki her şey kaybolur. Yedek de ancak
--   veritabanı kapalıyken (soğuk) alınabilir.
--   ARCHIVELOG'da her dolan redo log önce arşivlenir. Yedek + arşivler ile
--   son COMMIT'e kadar (ya da istenen bir ana) dönülür (RPO ~0). Yedek
--   veritabanı açıkken alınır. Bankalarda üretim veritabanları bu moddadır.
--
-- FRA (fast recovery area): arşivler, RMAN yedekleri, kontrol dosyası
-- otomatik yedekleri ve flashback logları burada tutulur. Free'nin 12 GB
-- sınırı yalnız veri dosyalarına uygulanır; FRA'ya sayılmaz.
-- db_recovery_file_dest_size bir kotadır: dolarsa arşivleme durur ve
-- veritabanı yeni işlemleri bekletir (ORA-00257). RMAN'ın gereksiz
-- (obsolete) yedekleri silmesi bu yüzden düzenli iştir (02_rman_backup.rman).
--
-- Yeniden çalıştırılabilir: zaten ARCHIVELOG ise ALTER DATABASE adımı
-- ORA-01126 yerine atlanır (aşağıdaki kontrol).
-- =====================================================================

WHENEVER SQLERROR EXIT FAILURE
SET SERVEROUTPUT ON FEEDBACK ON

-- Önce boyut, sonra yer (yer, boyut tanımlanmadan verilemez)
ALTER SYSTEM SET db_recovery_file_dest_size = 40G SCOPE = BOTH;
ALTER SYSTEM SET db_recovery_file_dest = 'C:\app\berka\product\26ai\fast_recovery_area' SCOPE = BOTH;

-- Arşiv modu yalnız MOUNT durumunda (veri dosyaları kapalıyken) değiştirilir
SHUTDOWN IMMEDIATE
STARTUP MOUNT

DECLARE
    v_mode v$database.log_mode%TYPE;
BEGIN
    SELECT log_mode INTO v_mode FROM v$database;
    IF v_mode = 'NOARCHIVELOG' THEN
        EXECUTE IMMEDIATE 'ALTER DATABASE ARCHIVELOG';
        DBMS_OUTPUT.PUT_LINE('ARCHIVELOG açıldı.');
    ELSE
        DBMS_OUTPUT.PUT_LINE('Zaten ARCHIVELOG, atlandı.');
    END IF;
END;
/

ALTER DATABASE OPEN;
-- FREEPDB1 kayıtlı durumundan (SAVE STATE) kendiliğinden açılır; açık değilse açılır
ALTER PLUGGABLE DATABASE ALL OPEN;

-- İlk arşivin oluştuğunu görmek için log değiştir
ALTER SYSTEM ARCHIVE LOG CURRENT;

SET LINESIZE 200 PAGESIZE 50
COLUMN name FORMAT A60
SELECT log_mode, flashback_on FROM v$database;
SELECT name, open_mode FROM v$pdbs;
SELECT name, ROUND(space_limit / 1073741824) AS limit_gb, ROUND(space_used / 1048576) AS used_mb
  FROM v$recovery_file_dest;
SELECT sequence#, ROUND(blocks * block_size / 1048576) AS mb, name
  FROM v$archived_log
 WHERE dest_id = 1
 ORDER BY sequence# DESC
 FETCH FIRST 3 ROWS ONLY;

-- Flashback demoları için: BANKDB o anki SCN'yi okuyabilsin
-- (DBMS_FLASHBACK.GET_SYSTEM_CHANGE_NUMBER). Yalnız bu paket; FLASHBACK ANY
-- TABLE gibi geniş yetki verilmez. Kendi tablolarında AS OF ve FLASHBACK
-- TABLE için şema sahibine ek yetki gerekmez.
ALTER SESSION SET CONTAINER = FREEPDB1;
GRANT EXECUTE ON sys.dbms_flashback TO bankdb;

EXIT
