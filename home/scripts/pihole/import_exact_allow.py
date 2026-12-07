#!/usr/bin/env python3
"""Import exact allow entries into Pi-hole's gravity.db at first boot.

Reads one domain per line from /usr/local/src/pihole/exact_allow.txt (written by the
ke-piholecfg layer from the IGconf_ke_pihole_exact_allow build variable, i.e. the
PIHOLE_EXACT_ALLOW key in .env) and inserts each as an exact allow entry (domainlist
type 0). An exact allow entry wins over every blocklist and regex deny for that one
name, which is how a blocklist false positive (an adlist that starts listing a domain
the household needs) is fixed without dropping the whole list. Existing entries are
left alone, so re-running is safe. Names that are not valid DNS names are skipped
(the SQL insert would accept anything; Pi-hole's own API would not). The insert
trigger attaches new entries to the default group; the caller reloads FTL's lists.
"""
import os
import re
import sqlite3
import time

DB_PATH = os.environ.get("GRAVITY_DB", "/etc/pihole/gravity.db")
IMPORT_FILE = os.environ.get("EXACT_ALLOW_FILE", "/usr/local/src/pihole/exact_allow.txt")
EXACT_ALLOW = 0
COMMENT = "ke-net-screen image default (PIHOLE_EXACT_ALLOW)"
LABEL = r"[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?"
VALID = re.compile(rf"^(?=.{{1,253}}$){LABEL}(?:\.{LABEL})*$")


def import_exact_allow() -> int:
    if not os.path.exists(IMPORT_FILE):
        print(f"No exact allow file at {IMPORT_FILE}; nothing to import.")
        return 0
    lines = [l.strip() for l in open(IMPORT_FILE, encoding="utf-8") if l.strip() and not l.startswith("#")]
    domains = [l.lower().rstrip(".") for l in lines]
    if not domains:
        print("Exact allow file is empty; nothing to import.")
        return 0
    if not os.path.exists(DB_PATH):
        print(f"Error: database not found at {DB_PATH}")
        return 1
    added = skipped = invalid = 0
    conn = sqlite3.connect(DB_PATH)
    try:
        cur = conn.cursor()
        now = int(time.time())
        for domain in domains:
            if not VALID.match(domain):
                print(f"❌ Not a valid domain name, skipped: {domain}")
                invalid += 1
                continue
            cur.execute("SELECT id, enabled FROM domainlist WHERE type = ? AND domain = ?", (EXACT_ALLOW, domain))
            row = cur.fetchone()
            if row is None:
                cur.execute(
                    "INSERT INTO domainlist (type, domain, enabled, date_added, date_modified, comment) VALUES (?, ?, 1, ?, ?, ?)",
                    (EXACT_ALLOW, domain, now, now, COMMENT),
                )
                print(f"✅ Added exact allow: {domain}")
                added += 1
            else:
                print(f"⚠️ Skipped (already present, enabled={row[1]}): {domain}")
                skipped += 1
        conn.commit()
    except sqlite3.Error as e:
        print(f"SQLite error: {e}")
        return 1
    finally:
        conn.close()
    print(f"✅ Exact allow import completed: {added} added, {skipped} skipped, {invalid} invalid.")
    return 1 if invalid else 0


if __name__ == "__main__":
    raise SystemExit(import_exact_allow())
