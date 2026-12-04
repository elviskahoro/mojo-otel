"""Write `<hex password> <bcrypt hash>` lines (python bcrypt, costs 4..8, all of
$2a$/$2b$/$2y$, ascii/unicode/empty/72-byte passwords) for tests/test_collector_bcrypt.mojo."""
import sys, bcrypt, random

random.seed(7)
pws = [b"", b"a", b"abc", b"U*U", "pässwörd☃".encode(), b"x" * 72, b"p@ss:w0rd", bytes(range(1, 40)), b"correct horse battery staple"]
out = []
for i, pw in enumerate(pws):
    cost = 4 + i % 5
    h = bcrypt.hashpw(pw, bcrypt.gensalt(cost))  # $2b$
    ver = [b"$2a$", b"$2b$", b"$2y$"][i % 3]
    out.append("%s %s" % ("x" + pw.hex(), (ver + h[4:]).decode()))
open(sys.argv[1], "w").write("\n".join(out) + "\n")
