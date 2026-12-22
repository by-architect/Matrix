"""One request on a systemd Accept=yes socket, running as the host user."""

import json
import subprocess
import sys

from files import files
from logos import music, phone


def dispatch(roots, args):
    if not isinstance(args, list) or not all(isinstance(arg, str) and "\x00" not in arg for arg in args):
        raise ValueError("Expected a list of command arguments.")
    if args[:1] == ["files"]:
        return files(roots, args[1:])
    if args[:1] == ["logos"]:
        return phone(args[1:])
    if args[:1] == ["mpc"]:
        return music(args[1:])
    raise ValueError("Use files, logos or mpc.")


if __name__ == "__main__":
    try:
        result = dispatch(json.loads(sys.argv[1]), json.loads(sys.stdin.buffer.readline(16385)))
        response = {"output": result}
    except FileExistsError:
        response = {"question": "That file already exists. Which new name should I use?"}
    except subprocess.TimeoutExpired:
        response = {"question": "The device timed out. Check its state before repeating the request."}
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        response = {"error": str(error)}
    print(json.dumps(response))
