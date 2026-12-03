"""usage: check_exphist.py NAME FILE; FILE holds the Mojo point as JSON."""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import expref
name = sys.argv[1]
got = json.load(open(sys.argv[2]))
vals, ref = expref.case(name)
expref.compare(name, got, ref)
print("exphist", name, "ok: scale", ref["scale"])
