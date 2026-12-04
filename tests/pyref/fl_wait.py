"""fl_wait.py OFFSETS FILE TIMEOUT: wait until the offset file records FILE fully read; print seconds."""
import os, sys, time
off, path, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
size = os.path.getsize(path)
t0 = time.time()
while time.time() - t0 < timeout:
    try:
        for line in open(off):
            p = line.split()
            if len(p) == 3 and int(p[1]) >= size:
                print("%.1f" % (time.time() - t0)); sys.exit(0)
    except OSError:
        pass
    time.sleep(0.25)
sys.exit(1)
