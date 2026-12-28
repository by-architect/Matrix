"""The monitor's agent for a phone (agent/android.sh), run with stand-ins for Android's commands."""
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import unittest


AGENT = Path(__file__).resolve().parents[1] / "matrix/system/matrix/monitor/src/agent/android.sh"

COMMANDS = {
    "su": '[ "$1" = -mm ] && shift\n[ "$1" = -c ] && exec sh -c "$2"',
    "cmd": '[ "$*" = "wifi status" ] && printf \'Wifi is enabled\\nWifi is connected to "Cafe 5G"\\n\'',
    # A dump is long: only its networks are wanted, not its log.
    "dumpsys": """[ "$1" = connectivity ] && cat <<'DUMP'
Active default network: 103
Current Networks:
  NetworkAgentInfo{network{103}  ni{WIFI CONNECTED extra: }  lp{{InterfaceName: wlan0 DnsAddresses: [ /10.0.0.1 ] }}}
    Requests: REQUEST:1
  mLog NetworkAgentInfo [WIFI () - 103] validation passed
DUMP""",
    "getprop": "echo 16",
}


class PhoneAgent(unittest.TestCase):
    def test_a_round_says_which_wifi_and_dns_server_the_phone_uses(self):
        with tempfile.TemporaryDirectory() as folder:
            for name, text in COMMANDS.items():
                tool = Path(folder, name)
                tool.write_text(f"#!/bin/sh\n{text}\n")
                tool.chmod(0o755)
            env = os.environ | {"PATH": f"{folder}:{os.environ['PATH']}", "HOME": folder}
            with sp.Popen(["bash", AGENT, "example"], stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.DEVNULL, text=True, env=env) as agent:
                messages = map(json.loads, agent.stdout)
                slow = next(m["text"] for m in messages if m.get("part") == "slow")
                agent.kill()
        sections = {name: text for name, _, text in (s.partition("\n") for s in slow.split("@@"))}
        self.assertIn('connected to "Cafe 5G"', sections["wifi"])
        self.assertEqual([line.split("{")[0].strip() for line in sections["networks"].splitlines()],
                         ["Active default network: 103", "NetworkAgentInfo"])


if __name__ == "__main__":
    unittest.main()
