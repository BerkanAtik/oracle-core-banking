"""
Sıcak hesap testi (26ai Lock-Free Reservations).

20 paralel bağlantı aynı satıra toplam 500 güncelleme yapar. Her işlem
bakiyeyi günceller, 20 ms başka iş yapar (ör. muhasebe satırlarını yazar)
ve commit eder. Normal kolonda satır kilidi commit'e kadar sürdüğü için
işlemler sıraya girer; RESERVABLE kolonda kilit alınmaz.

Önce: 26ai/01_lock_free_reservations.sql
Çalıştırma: .venv\\Scripts\\python.exe tests\\concurrency\\run_hot_account.py
"""

import argparse
import os
import random
import threading
import time
from decimal import Decimal

import oracledb

oracledb.defaults.fetch_decimals = True

TABLES = {
    "HOT_ACCOUNT_NORMAL": "Normal kolon",
    "HOT_ACCOUNT_RESERVABLE": "RESERVABLE kolon (26ai)",
}


def connect():
    return oracledb.connect(user="bankdb", password=os.environ["BANKDB_PASSWORD"],
                            dsn="localhost:1521/FREEPDB1")


def balance(conn, table: str) -> Decimal:
    cur = conn.cursor()
    cur.execute(f"SELECT balance FROM {table} WHERE account_id = 1")
    return cur.fetchone()[0]


def run(table: str, threads: int, per_thread: int, work_ms: int, seed: int) -> tuple[float, Decimal]:
    rnd = random.Random(seed)
    plans = [[Decimal(rnd.randint(100, 10000)) / 100 for _ in range(per_thread)] for _ in range(threads)]

    def worker(amounts):
        conn = connect()
        cur = conn.cursor()
        for amount in amounts:
            cur.execute(f"UPDATE {table} SET balance = balance + :amt WHERE account_id = 1", amt=amount)
            time.sleep(work_ms / 1000)          # işlemin geri kalanı; kilit bu süre boyunca tutulur
            conn.commit()
        conn.close()

    started = time.perf_counter()
    pool = [threading.Thread(target=worker, args=(p,)) for p in plans]
    for t in pool:
        t.start()
    for t in pool:
        t.join()
    return time.perf_counter() - started, sum(sum(p) for p in plans)


def main():
    parser = argparse.ArgumentParser(description="Sıcak hesap testi")
    parser.add_argument("--threads", type=int, default=20)
    parser.add_argument("--per-thread", type=int, default=25)
    parser.add_argument("--work-ms", type=int, default=20)
    parser.add_argument("--seed", type=int, default=7)
    args = parser.parse_args()

    total_ops = args.threads * args.per_thread
    print(f"{total_ops} güncelleme, {args.threads} paralel bağlantı, işlem başına {args.work_ms} ms\n")
    print(f"{'Tablo':<26}{'Süre':>8}{'İşlem/sn':>10}   {'Bakiye doğru mu':<16}")
    print("-" * 62)

    conn = connect()
    for table, name in TABLES.items():
        before = balance(conn, table)
        seconds, added = run(table, args.threads, args.per_thread, args.work_ms, args.seed)
        after = balance(conn, table)
        ok = "evet" if after - before == added else f"HAYIR (fark {after - before - added})"
        print(f"{name:<26}{seconds:>7.1f}s{total_ops / seconds:>10.0f}   {ok:<16}")
    conn.close()


if __name__ == "__main__":
    main()
