#!/usr/bin/env python3
"""COL-7xx: pq_check.py OUT N [MAXDUP] [ALLOWMISSING]: every msg-000..msg-(N-1) present
in OUT at least once (except up to ALLOWMISSING), duplicates <= MAXDUP. Exit 1 on failure."""
import collections, sys
out, n = sys.argv[1], int(sys.argv[2])
maxdup = int(sys.argv[3]) if len(sys.argv) > 3 else 0
miss_ok = int(sys.argv[4]) if len(sys.argv) > 4 else 0
c = collections.Counter(l.strip() for l in open(out) if l.strip())
missing = [i for i in range(n) if c["msg-%03d" % i] == 0]
dups = sum(v - 1 for v in c.values() if v > 1)
print("missing=%s dups=%d total=%d" % (missing, dups, sum(c.values())))
sys.exit(0 if len(missing) <= miss_ok and dups <= maxdup else 1)
