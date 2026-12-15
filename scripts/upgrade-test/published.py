"""The newest public release and candidate in an appcast, for the upgrade test
(#130): `public=<address>`, `candidate=<address>`, and `next=<version>`, the
number after both, for a build that isn't a release."""
import re, sys, xml.etree.ElementTree as ET

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def order(version):
    """0.6.21-rc5 comes before 0.6.21."""
    numbers, _, rc = version.partition("-rc")
    return (*map(int, numbers.split(".")), int(rc) if rc else 10_000)


def newest(items):
    return max(items, key=lambda i: order(i[0]))


items = [(i.findtext(SPARKLE + "shortVersionString"), i.find("enclosure").get("url"))
         for i in ET.parse(sys.argv[1]).iter("item")]
items = [(v, url) for v, url in items if re.fullmatch(r"\d+\.\d+\.\d+(-rc\d+)?", v)]
public = newest([i for i in items if "-rc" not in i[0]])
candidate = newest([i for i in items if "-rc" in i[0]])
major, minor, patch, _ = order(newest([public, candidate])[0])
print(f"public={public[1]}\ncandidate={candidate[1]}\nnext={major}.{minor}.{patch + 1}")
