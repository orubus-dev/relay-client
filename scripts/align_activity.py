"""Keep Flutter's generated launcher and Relay's Android namespace in sync."""
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

namespace = sys.argv[1]
root = Path("android/app/src/main")
manifest = root / "AndroidManifest.xml"
android = "{http://schemas.android.com/apk/res/android}"
launchers = [
    a for a in ET.parse(manifest).iter("activity")
    if any(c.get(android + "name") == "android.intent.category.LAUNCHER"
           for c in a.iter("category"))
]
if len(launchers) != 1:
    sys.exit("Expected one launcher activity")
old = launchers[0].get(android + "name", "")
if old not in (".MainActivity", "app.orubus.relay_client.MainActivity", namespace + ".MainActivity"):
    sys.exit("Unexpected launcher class: " + old)
sources = [p for p in root.rglob("MainActivity.*") if p.suffix in (".kt", ".java")]
if len(sources) != 1:
    sys.exit("Expected one generated MainActivity source")
source = sources[0]
code, count = re.subn(r"(?m)^package[ \t]+[\w.]+", "package " + namespace, source.read_text())
if count != 1 or not re.search(r"\bclass\s+MainActivity\b", code):
    sys.exit("Invalid generated activity")
source.write_text(code)
# Use an absolute activity name so debug applicationId suffixes remain safe.
manifest.write_text(manifest.read_text().replace('android:name="' + old + '"',
    'android:name="' + namespace + '.MainActivity"'))
