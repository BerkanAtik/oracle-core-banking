-- Aşama 6: kart takas dosyası için Oracle DIRECTORY nesnesi
-- SYSDBA ile çalıştırılır (yalnız kurulum için):
--   $env:ORACLE_SID='FREE'; sqlplus -S -L "/ as sysdba" "@00_setup/04_clearing_directory.sql"
--
-- Ön koşul (PowerShell, bir kez): klasör açılır ve Oracle servis hesabına
-- değiştirme izni verilir. Oracle dosyayı kendi servis hesabıyla okur/yazar;
-- kullanıcı profili altındaki klasörlere (Masaüstü vb.) bu hesap erişemez.
--   New-Item -ItemType Directory -Force C:\bankdata\clearing
--   icacls C:\bankdata\clearing /grant "NT SERVICE\OracleServiceFREE:(OI)(CI)M"
--
-- DIRECTORY, veritabanındaki bir adın işletim sistemindeki bir klasörü
-- göstermesidir. BANKDB'ye CREATE ANY DIRECTORY verilmez (bu yetkiyle
-- sunucudaki her klasöre erişim açılabilir); klasörü SYS tanımlar, BANKDB
-- yalnız bu klasörde okuma/yazma yetkisi alır.
--   READ : external table dosyayı okur
--   WRITE: UTL_FILE dosyayı yazar; external table log/bad dosyası bırakır
--
-- Yeniden çalıştırılabilir (CREATE OR REPLACE).

WHENEVER SQLERROR EXIT FAILURE
SET SERVEROUTPUT ON

ALTER SESSION SET CONTAINER = FREEPDB1;

CREATE OR REPLACE DIRECTORY clearing_dir AS 'C:\bankdata\clearing';

GRANT READ, WRITE ON DIRECTORY clearing_dir TO bankdb;

SELECT directory_name, directory_path FROM dba_directories WHERE directory_name = 'CLEARING_DIR';

EXIT
