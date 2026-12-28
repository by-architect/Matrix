"""Find T3's connection command in web builds with plain and translated text."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "modules/server/t3code"))
from patch_client import patch

# Shortened from T3 Code's minified 0.1.8 and 0.1.17 web builds.
COORDINATOR = ("function web(){let e=(0,Q.c)(32),l=pl(open,c),f;f=e[2];let p=%s,"
               "m=yf(n?.environmentId??null),h;h=e[3];let y=window.desktopBridge?.webLinks;return null}")
PLAIN = ("function pair(){let t=e[0];let n=pl($_,t),[r]=(0,X.useState)(Oc),"
         "[o,s]=(0,X.useState)(r?`Connecting to this backend.`:`Missing.`),f;"
         "f=async()=>{let e=await n({host:r.host,pairingCode:r.token})}}")
TRANSLATED = ("function pair(){let n=e[0];let r=pl($_,n),[i]=(0,Z.useState)(ao),a;"
              "a=()=>new URL(Wi({host:i.host,pairingCode:i.token}).httpBaseUrl).origin;"
              "g=async()=>{f(s({$_hash:`82a0`,$_tree:`Connecting to this backend.`})),gE();"
              "let e=await r({host:i.host,pairingCode:i.token})}}")
OTHER = "function other(){let r=pl(ssh,n),[i]=(0,Z.useState)(ao);return r}"


class PatchClientTest(unittest.TestCase):
    def test_wraps_only_the_coordinator_command(self):
        for name, route in (("plain", PLAIN), ("translated", TRANSLATED)):
            with self.subTest(name):
                source = OTHER + COORDINATOR % "pl($_,f)" + route
                expected = OTHER + COORDINATOR % "matrixProjectPicker(pl($_,f))" + route
                self.assertEqual(patch(source, "PICKER"), expected + "\nPICKER\n")

    def test_stops_the_build_when_t3_changes(self):
        with self.assertRaisesRegex(ValueError, "pairing command changed"):
            patch(OTHER + COORDINATOR % "pl($_,f)", "")
        for count, coordinator in ((0, ""), (2, COORDINATOR % "pl($_,f)" * 2)):
            with self.subTest(count), self.assertRaisesRegex(ValueError, f"found {count}"):
                patch(coordinator + TRANSLATED, "")


if __name__ == "__main__":
    unittest.main()
