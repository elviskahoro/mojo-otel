"""Pack build/python_ext (mojo_otel_python.so + libs/) into a cp314 wheel.

usage: make_wheel.py EXT_DIR OUT_DIR
"""
import base64, hashlib, os, platform, re, sys, zipfile

ext, out = sys.argv[1:3]
version = re.search(r'^version = "([^"]+)"', open("pixi.toml").read(), re.M).group(1)
arch = platform.machine()
if os.environ.get("WHEEL_PLAT"):
    plat = os.environ["WHEEL_PLAT"]  # e.g. after `auditwheel show` suggests a different tag
elif platform.system() == "Darwin":
    plat = "macosx_14_0_arm64" if arch == "arm64" else f"macosx_14_0_{arch}"
else:
    plat = {"x86_64": "manylinux_2_28_x86_64", "aarch64": "manylinux_2_28_aarch64"}.get(arch, arch)
# Pinned Mojo compiler build, recorded in the wheel metadata.
m = re.search(r"/mojo-(\d[^/\s]*?)-[^-/\s]+\.conda", open("pixi.lock").read())
mojo_version = m.group(1) if m else "unknown"
name = f"mojo_otel_python-{version}-cp314-cp314-{plat}.whl"
dist = f"mojo_otel_python-{version}.dist-info"
files = {}
for root, _, fs in os.walk(ext):
    for f in fs:
        p = os.path.join(root, f)
        files[os.path.relpath(p, ext)] = open(p, "rb").read()
files[f"{dist}/METADATA"] = f"Metadata-Version: 2.1\nName: mojo-otel-python\nVersion: {version}\nRequires-Python: ==3.14.*\nProject-URL: Mojo, https://www.modular.com/mojo\nDescription-Content-Type: text/plain\n\nBuilt with Mojo {mojo_version}.\n".encode()
files[f"{dist}/WHEEL"] = f"Wheel-Version: 1.0\nGenerator: make_wheel.py\nRoot-Is-Purelib: false\nTag: cp314-cp314-{plat}\n".encode()
rec = []
for k, v in files.items():
    h = base64.urlsafe_b64encode(hashlib.sha256(v).digest()).rstrip(b"=").decode()
    rec.append(f"{k},sha256={h},{len(v)}")
rec.append(f"{dist}/RECORD,,")
files[f"{dist}/RECORD"] = ("\n".join(rec) + "\n").encode()
os.makedirs(out, exist_ok=True)
with zipfile.ZipFile(os.path.join(out, name), "w", zipfile.ZIP_DEFLATED) as z:
    for k, v in files.items():
        z.writestr(k, v)
print(name)
print(f"mojo={mojo_version}", file=sys.stderr)
