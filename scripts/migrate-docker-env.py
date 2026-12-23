#!/usr/bin/env python3
"""List a container's environment keys or import explicitly selected keys into OpenBao."""

import argparse
import json
import re
import subprocess
import sys

KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")
SECRET_KEY = re.compile(r"[A-Za-z0-9._-]+\Z")
SAFE_PATH = re.compile(r"[a-zA-Z0-9_-]+(?:/[a-zA-Z0-9_-]+)*\Z")


def inspect(container, template):
    return subprocess.check_output(
        ["docker", "container", "inspect", "--format", template, "--", container],
        stderr=subprocess.DEVNULL,
        text=True,
    )


def show_keys(container, template):
    # Split inside Docker's formatter, before the assistant/operator sees any
    # output. An environment value may itself contain newlines or '='.
    output = inspect(container, '{{range .Config.Env}}{{println (index (split . "=") 0)}}{{end}}')
    keys = sorted(set(output.splitlines()) - {""})
    if any(not KEY.fullmatch(key) for key in keys):
        raise ValueError("Container has an invalid environment key.")
    for key in keys:
        print(f"{key}=" if template else key)


def import_keys(args):
    if not SAFE_PATH.fullmatch(args.mount) or not SAFE_PATH.fullmatch(args.path):
        raise ValueError("Provide a valid OpenBao KV mount and path.")
    mapping = {}
    for entry in args.key:
        source, _, target = entry.partition("=")
        target = target or source
        if (not KEY.fullmatch(source) or not SECRET_KEY.fullmatch(target)
                or source in mapping or target in mapping.values()):
            raise ValueError("Select distinct valid keys, optionally as SOURCE=TARGET.")
        mapping[source] = target
    selected = {}
    for entry in json.loads(inspect(args.container, '{{json .Config.Env}}')) or []:
        key, separator, value = entry.partition("=")
        if separator and key in mapping:
            target = mapping[key]
            if target in selected:
                raise ValueError("Container exposes a selected key more than once.")
            selected[target] = value
    missing = sorted(source for source, target in mapping.items() if target not in selected)
    if missing:
        raise ValueError(f"Missing selected keys: {', '.join(missing)}")
    # cas=0 makes this a create-only operation on the KV v2 mount. An existing
    # destination needs deliberate reconciliation by the operator.
    subprocess.run(
        ["bao", "kv", "put", f"-mount={args.mount}", "-cas=0", args.path, "-"],
        input=json.dumps(selected),
        text=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=True,
    )
    print(f"Imported {len(selected)} explicitly selected keys to the new OpenBao entry.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    audit = commands.add_parser("keys", help="print names only")
    audit.add_argument("container")
    audit.add_argument("--env-example", action="store_true")
    upload = commands.add_parser("import", help="create a KV v2 entry without printing values")
    upload.add_argument("container")
    upload.add_argument("--mount", default="secret")
    upload.add_argument("--path", required=True)
    upload.add_argument("--key", action="append", required=True, metavar="SOURCE[=TARGET]")
    args = parser.parse_args()
    try:
        if args.command == "keys":
            show_keys(args.container, args.env_example)
        else:
            import_keys(args)
    except (subprocess.CalledProcessError, FileNotFoundError):
        sys.exit("Docker or OpenBao command failed. Verify connectivity, the container, and the destination path.")
    except json.JSONDecodeError:
        sys.exit("Docker returned invalid environment metadata.")
    except ValueError as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
