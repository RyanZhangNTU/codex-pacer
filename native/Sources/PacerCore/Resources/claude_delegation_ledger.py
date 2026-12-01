"""Run identities and liveness shared by the SSH reader and Stop command."""
import errno
import hashlib
import os
import re
import time

RUN_NAME = re.compile(r'[0-9]{8}-[0-9]{6}-(task|resume|review)-[1-9][0-9]{0,9}\Z')
SESSION_NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z')


def run_time(value):
    return value if type(value) in (float, int) and 0 < value <= time.time() + 300 else None


def runner_exited(pid):
    if type(pid) is int and 0 < pid < 2**31:
        try:
            os.kill(pid, 0)
        except OSError as error:
            return error.errno == errno.ESRCH
    return False


def run_identifier(session, name):
    # The actual basename ends in the runner PID. Only an opaque run identifier
    # leaves this machine, also stable for a subsequent Stop lookup.
    return hashlib.sha256((session+'\0'+name).encode('ascii')).hexdigest()
