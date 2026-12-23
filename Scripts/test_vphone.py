"""Build the iOS XCTest bundle and run it on a vphone machine over USB/IP."""
from contextlib import ExitStack
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".build"
VPHONE = shutil.which("vphone-launchpad-cli") or "/Applications/vphone-launchpad.app/Contents/MacOS/vphone-launchpad-cli"
USBIP_CANDIDATES = [
    Path.home() / "Library/Application Support/vphone-launchpad/USBClient/usbip.app/Contents/MacOS/usbip-macos",
    Path("/Applications/usbip.app/Contents/MacOS/usbip-macos"),
]


def vphone(*args):
    return json.loads(subprocess.check_output([VPHONE, *args]))


def find_usbip():
    for candidate in USBIP_CANDIDATES:
        if candidate.is_file():
            return str(candidate)
    found = shutil.which("usbip-macos")
    if found:
        return found
    raise SystemExit(
        "usbip-macos not found. In vphone-launchpad, click 'Connect to This Mac' once to install USBClient."
    )


def vphone_usbip(machine, *extra):
    completed = subprocess.run(
        [VPHONE, "exec", "vm", "usbip", machine, *extra, "--json"],
        capture_output=True, text=True, check=True,
    )
    # vphone-launchpad-cli exec streams vphone-cli output to stderr and prints its own JSON to stdout.
    decoder = json.JSONDecoder()
    for stream in (completed.stderr, completed.stdout):
        idx = 0
        while (start := stream.find("{", idx)) != -1:
            try:
                data, end = decoder.raw_decode(stream, start)
            except json.JSONDecodeError:
                idx = start + 1
                continue
            if isinstance(data, dict) and ("available" in data or "port" in data or "attached" in data):
                return data
            idx = end
    raise SystemExit(f"Unexpected vm usbip output:\n{completed.stderr}\n{completed.stdout}")


def devicectl_device(udid):
    output = subprocess.check_output(
        ["xcrun", "devicectl", "list", "devices", "--json-output", "-"],
        text=True, stderr=subprocess.DEVNULL,
    )
    devices = json.loads(output).get("result", {}).get("devices", [])
    return next((d for d in devices if d.get("hardwareProperties", {}).get("udid") == udid), None)


def wait_for_wired_device(udid, usbip_proc=None, usbip_log=None):
    last_error = f"Device {udid} did not appear over USB. Keep this Mac unlocked and check {usbip_log or 'vphone-launchpad'}."
    for _ in range(30):
        if usbip_proc is not None and usbip_proc.poll() is not None:
            raise SystemExit(f"usbip-macos exited unexpectedly. See {usbip_log}")
        dev = devicectl_device(udid)
        conn = dev.get("connectionProperties", {}) if dev else {}
        if conn.get("transportType") == "wired":
            props = dev.get("deviceProperties", {})
            if conn.get("pairingState") != "paired":
                last_error = f"Device {udid} is not paired. Run: xcrun devicectl manage pair --device {udid}"
            elif props.get("developerModeStatus") != "enabled":
                last_error = (
                    f"Developer Mode is not enabled on {udid}. "
                    "Enable it in Settings > Privacy & Security (requires standard preset)."
                )
            else:
                return
        time.sleep(1)
    raise SystemExit(last_error)


def adhoc_sign(app):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    bundle_id = info.get("CFBundleIdentifier", "com.leo.SimpleReader")
    for pattern in ("*.dylib", "*.framework", "*.xctest"):
        for path in sorted(app.rglob(pattern), key=lambda p: len(p.parts), reverse=True):
            subprocess.run(["codesign", "--force", "--sign", "-", str(path)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    with tempfile.NamedTemporaryFile(suffix=".plist", delete=False) as ent:
        plistlib.dump({
            "application-identifier": f"0000000000.{bundle_id}",
            "get-task-allow": True,
        }, ent)
        ent_path = Path(ent.name)
    try:
        subprocess.run(
            ["codesign", "--force", "--sign", "-", "--entitlements", str(ent_path), str(app)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
        )
    finally:
        ent_path.unlink(missing_ok=True)


def run(machine, extra_args=()):
    device = next((vm for vm in vphone("vm", "list") if vm["name"] == machine), None)
    if device is None:
        raise SystemExit(f"Unknown vphone machine: {machine}")

    derived = BUILD / "DerivedData"
    subprocess.run(
        ["xcodebuild", "-quiet", "-project", "SimpleReader.xcodeproj", "-scheme", "SimpleReader",
         "-destination", "generic/platform=iOS", "-derivedDataPath", str(derived),
         "CODE_SIGNING_ALLOWED=NO", "build-for-testing"],
        cwd=ROOT, check=True,
    )
    xctestruns = sorted((derived / "Build/Products").glob("*.xctestrun"))
    if not xctestruns:
        raise SystemExit(f"No .xctestrun file found under {derived / 'Build/Products'}")
    adhoc_sign(derived / "Build/Products/Debug-iphoneos/SimpleReader.app")

    runs = BUILD / "vphone-results"
    runs.mkdir(parents=True, exist_ok=True)
    result = Path(tempfile.mkdtemp(prefix="run-", dir=runs))
    log = result / "xctest.log"
    xcresult = result / "Test.xcresult"
    print(f"XCTest log: {log}", flush=True)

    with ExitStack() as cleanup:
        if device["state"] == "stopped":
            vphone("vm", "start", machine, "--headless")
            cleanup.callback(vphone, "vm", "stop", machine)
        vphone("vm", "wait", machine, "--timeout", "120")
        # vphoned answers before SpringBoard finishes starting on a cold boot.
        for attempt in range(3):
            try:
                vphone("guest", "unlock", machine, "--timeout", "20")
                break
            except subprocess.CalledProcessError:
                if attempt == 2:
                    raise
                time.sleep(2)

        udid = device["udid"]
        usbip_state = vphone_usbip(machine)
        usbip_proc = None
        usbip_log = None
        if not usbip_state.get("attached"):
            usbip_bin = find_usbip()
            info = vphone_usbip(machine, "--state", "on")
            cleanup.callback(
                subprocess.run,
                [VPHONE, "exec", "vm", "usbip", machine, "--state", "off"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            usbip_log = result / "usbip.log"
            usbip_out = cleanup.enter_context(usbip_log.open("w"))
            usbip_proc = subprocess.Popen(
                [usbip_bin, "-r", "127.0.0.1", "-p", str(info["port"]),
                 "attach", "--busid", info.get("bus_id", "1-1")],
                stdout=usbip_out, stderr=subprocess.STDOUT,
            )

            def stop_usbip():
                usbip_proc.terminate()
                try:
                    usbip_proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    usbip_proc.kill()

            cleanup.callback(stop_usbip)

        wait_for_wired_device(udid, usbip_proc=usbip_proc, usbip_log=usbip_log)

        cmd = [
            "xcodebuild", "test-without-building",
            "-xctestrun", str(xctestruns[-1]),
            "-destination", f"platform=iOS,id={udid}",
            "-resultBundlePath", str(xcresult),
            *extra_args,
        ]
        with log.open("w") as log_file:
            completed = subprocess.run(
                cmd, cwd=ROOT, stdin=subprocess.DEVNULL,
                stdout=log_file, stderr=subprocess.STDOUT, timeout=300,
            )

    output = log.read_text(errors="replace") if log.exists() else ""
    for line in output.splitlines():
        if ": error: -[" in line or ("Test Case '" in line and " failed (" in line):
            print(line)
    matches = list(re.finditer(
        r"Test Suite '(?:All tests|Selected tests)' (passed|failed) at [^\n]+\n\s*Executed (\d+) tests?,[^\n]+",
        output,
    ))
    if not matches:
        raise SystemExit(f"XCTest did not finish. See {log}")
    summary = matches[-1]
    print(summary.group(), flush=True)
    return int(completed.returncode != 0 or summary[1] != "passed" or int(summary[2]) == 0)


if __name__ == "__main__":
    machine = sys.argv[1] if len(sys.argv) > 1 else "iphone-16"
    sys.exit(run(machine, sys.argv[2:]))
