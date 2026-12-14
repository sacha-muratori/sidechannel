"""Where the collector finds a secret (a Slack token, a model API key).

Secrets never go in config.json and are never logged. Looked up in this order:
  1. an environment variable, for example SIDECHANNEL_SLACK_TOKEN
  2. the macOS Keychain, service name for example "sidechannel-slack-token"
  3. a file in <data folder>/secrets/, readable by you only (chmod 600)

Standard library only.
"""
import os
import stat
import subprocess

SECURITY = "/usr/bin/security"


def read_secret(name, data_dir, environ=None, run=subprocess.run):
    """Return the secret called `name` ("slack-token", "model-key"), or "" when it is not set."""
    environ = os.environ if environ is None else environ
    value = environ.get("SIDECHANNEL_" + name.upper().replace("-", "_"), "").strip()
    if value:
        return value
    service = "sidechannel-" + name
    if os.path.exists(SECURITY):
        try:
            proc = run([SECURITY, "find-generic-password", "-s", service, "-w"],
                       capture_output=True, text=True, timeout=20)
            if proc.returncode == 0 and proc.stdout.strip():
                return proc.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
    path = os.path.join(data_dir, "secrets", service)
    try:
        mode = os.stat(path).st_mode
    except OSError:
        return ""
    if os.name == "posix" and mode & (stat.S_IRWXG | stat.S_IRWXO):
        raise RuntimeError("the secret file %s can be read by other users. Run: chmod 600 \"%s\"" % (service, path))
    with open(path, "r", encoding="utf-8") as f:
        return f.read().strip()
