#!/usr/bin/env python3
"""Verify CLI log colors with piped stdout and either a terminal or piped stderr."""

import argparse
import errno
import os
import pathlib
import pty
import subprocess

escape = b"\x1b["


def run(executable, arguments, terminal, **settings):
    environment = {**os.environ, "TERM": "xterm-256color"}
    environment.pop("NO_COLOR", None)
    environment.update(settings)
    if not terminal:
        process = subprocess.run([executable, *arguments], capture_output=True, env=environment)
        return process.returncode, process.stdout, process.stderr

    master, slave = pty.openpty()
    try:
        process = subprocess.Popen(
            [executable, *arguments], stdout=subprocess.PIPE, stderr=slave, env=environment
        )
    finally:
        os.close(slave)
    with os.fdopen(master, "rb", buffering=0) as log:
        output = bytearray()
        while True:
            try:
                chunk = log.read(8192)
            except OSError as error:
                if error.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            output.extend(chunk)
    stdout, _ = process.communicate(timeout=10)
    return process.returncode, stdout, bytes(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=pathlib.Path)
    executable = parser.parse_args().executable.resolve()
    arguments = ["status", "too", "many"]
    code, stdout, log = run(executable, arguments, True)
    assert code == 1 and stdout == b"" and escape + b"31mERRO[" in log, log
    assert b"]" + escape + b"0m status failed:" in log, log
    for terminal, settings in [(False, {}), (True, {"NO_COLOR": "1"}), (True, {"TERM": "dumb"})]:
        code, stdout, log = run(executable, arguments, terminal, **settings)
        assert code == 1 and stdout == b"" and b"ERRO[" in log and escape not in log, log
    print("CLI terminal colors, redirection, NO_COLOR, and TERM=dumb passed.")


if __name__ == "__main__":
    main()
