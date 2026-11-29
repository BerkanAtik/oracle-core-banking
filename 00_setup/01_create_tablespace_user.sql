-- Aşama 0: tablespace, BANKDB kullanıcısı ve yetkiler
-- SYSDBA ile çalıştırılır (yalnız kurulum için):
--   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/01_create_tablespace_user.sql"
-- Şifre ekranda görünmeden sorulur; dosyaya yazılmaz.

WHENEVER SQLERROR EXIT FAILURE
SET VERIFY OFF

-- CDB kökünden proje PDB'sine geç
ALTER SESSION SET CONTAINER = FREEPDB1;

-- Projenin verisi sistem dosyalarından ayrı bir alanda durur.
-- Dosya yolu bu makinenin ORACLE_BASE'idir; başka makinede değiştirilir.
--
-- Alan bütçesi: Free sürüm 12 GB sınırını bütün CDB'nin veri dosyalarına
-- (kök, seed ve undo dahil) uygular ve yalnız açılışta denetler. Toplam
-- sınırı aşarsa veritabanı açılmaz (docs/incident_2026-11-28_ora12954.md).
-- Bu yüzden dosyalara büyüme tavanı konur: proje verisi 6 GB, undo 1,5 GB.
-- Sistem dosyalarıyla (~3,6 GB) en kötü durum ~11,1 GB.
CREATE TABLESPACE bankdb_data
  DATAFILE 'C:\APP\BERKA\PRODUCT\26AI\ORADATA\FREE\FREEPDB1\BANKDB_DATA01.DBF'
  SIZE 500M
  AUTOEXTEND ON NEXT 256M MAXSIZE 6G;

-- PDB'nin undo dosyası: büyük toplu işlerden sonra kendiliğinden küçülmez
-- (olayda 7,8 GB olmuştu). Tavan dolarsa yalnız o işlem hata alır
-- (ORA-30036), veritabanı açık kalır.
BEGIN
    FOR f IN (SELECT file_name
                FROM dba_data_files
               WHERE tablespace_name = (SELECT value FROM v$parameter WHERE name = 'undo_tablespace'))
    LOOP
        EXECUTE IMMEDIATE 'ALTER DATABASE DATAFILE ''' || f.file_name
                       || ''' AUTOEXTEND ON NEXT 64M MAXSIZE 1536M';
    END LOOP;
END;
/

ACCEPT pw CHAR PROMPT 'BANKDB sifresi: ' HIDE

CREATE USER bankdb IDENTIFIED BY "&pw"
  DEFAULT TABLESPACE bankdb_data
  QUOTA UNLIMITED ON bankdb_data;

UNDEFINE pw

-- En az yetki ilkesi: DBA rolü verilmez, yalnız projede gerekenler
GRANT CREATE SESSION, CREATE TABLE, CREATE SEQUENCE, CREATE VIEW,
      CREATE PROCEDURE, CREATE TRIGGER, CREATE JOB
TO bankdb;

PROMPT Kurulum tamam: BANKDB hazir.
EXIT
