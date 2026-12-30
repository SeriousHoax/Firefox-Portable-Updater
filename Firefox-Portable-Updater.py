"""
Firefox Portable Updater
Author: SeriousHoax
GitHub: https://github.com/SeriousHoax
License: MIT

Dependencies:
    - 7zr.exe (Required for extraction)
    - aria2c.exe (Optional for faster downloading)

Usage:
    python Firefox-Portable-Updater.py                   -- install/update to latest
    python Firefox-Portable-Updater.py --version 160.0   -- install/downgrade to 160.0
    python Firefox-Portable-Updater.py -v 160.0          -- same, short form
"""

import sys, os, shutil, subprocess, re, json, time, msvcrt
from pathlib import Path
from urllib.request import urlopen, Request

LATEST_URL = "https://download.mozilla.org/?product=firefox-latest-ssl&os=win64&lang=en-US"
VERSIONED_URL = "https://releases.mozilla.org/pub/firefox/releases/{version}/win64/en-US/Firefox%20Setup%20{version}.exe"
BASE_DIR = Path(__file__).parent.absolute()


def find_dependency(name):
    path = BASE_DIR / "Dependencies" / name
    return str(path) if path.exists() else None


def get_version(exe_path):
    ini = exe_path.parent / "application.ini"
    print(f"Debug Local: Checking '{ini}'")
    if not ini.exists():
        print("Debug Local: File not found")
        return None
    m = re.search(r'^Version=(.+)$', ini.read_text(errors="ignore"), re.MULTILINE)
    if not m:
        print("Debug Local: No Version= line found")
        return None
    ver = m.group(1).strip()
    print(f"Debug Local: Found version '{ver}'")
    return ver


def get_remote_version(url):
    try:
        req = Request(url, headers={"User-Agent": "Mozilla/5.0"}, method="HEAD")
        with urlopen(req, timeout=10) as r:
            final_url = r.geturl()
        print(f"Debug Remote: URL='{final_url}'")
        m = re.search(r'(\d+\.\d+(?:\.\d+)?)', final_url)
        if m:
            print(f"Debug Remote: Found version '{m.group(1)}'")
            return m.group(1)
        print("Debug Remote: Regex did not match")
    except Exception as e:
        print(f"Debug Remote: Error - {e}")
    return None


def version_key(ver):
    if not re.fullmatch(r'\d+(\.\d+)*', ver):
        return None
    parts = [int(x) for x in ver.split('.')]
    return tuple(parts + [0] * (4 - len(parts)))


def compare_versions(ver1, ver2):
    if not ver1 or not ver2:
        return False
    key1, key2 = version_key(ver1), version_key(ver2)
    if key1 is None or key2 is None:
        return ver1 == ver2
    return key1 == key2


def download_with_aria2(url, dest, aria2_path):
    try:
        args = [
            aria2_path, url,
            "-o", dest.name,
            "-d", str(dest.parent),
            "-x", "8", "-s", "8", "-k", "1M",
            "--file-allocation=none",
            "--allow-overwrite=true",
            "--auto-file-renaming=false",
            "--summary-interval=0",
            "--user-agent=Mozilla/5.0",
        ]
        print("Downloading with aria2 (8 connections)...\n")
        subprocess.run(args, check=True)
        return True
    except Exception as e:
        print(f"aria2 download failed: {e}")
        return False


def download(url, dest, aria2_path=None):
    if aria2_path:
        if download_with_aria2(url, dest, aria2_path):
            return
        print("Falling back to default download method...")
    req = Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urlopen(req, timeout=60) as r, open(dest, 'wb') as f:
        total = int(r.headers.get('content-length', 0))
        downloaded = 0
        last = -1
        while True:
            chunk = r.read(65536)
            if not chunk:
                break
            f.write(chunk)
            downloaded += len(chunk)
            if total:
                percent = downloaded * 100 // total
                if percent != last:
                    print(f"\rDownloading: {percent}%", end='', flush=True)
                    last = percent
        if total:
            print()
            if downloaded != total:
                raise IOError(f"Incomplete download ({downloaded} of {total} bytes)")


def disable_updates(base_dir):
    core_dir = base_dir / "Firefox" / "core"
    profile_dir = base_dir / "Firefox" / "profile"
    distribution_dir = core_dir / "distribution"
    distribution_dir.mkdir(parents=True, exist_ok=True)
    profile_dir.mkdir(parents=True, exist_ok=True)

    policies = {"policies": {"DisableAppUpdate": True, "ManualAppUpdateOnly": True}}
    (distribution_dir / "policies.json").write_text(json.dumps(policies, indent=2), encoding="utf-8")
    print("Enterprise policies configured (updates disabled)")

    user_js = profile_dir / "user.js"
    prefs = '''user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("app.update.enabled", false);
user_pref("app.update.auto", false);
user_pref("app.update.checkInstallTime", false);
user_pref("app.update.service.enabled", false);
user_pref("app.update.staging.enabled", false);
user_pref("app.update.silent", false);
'''
    existing = user_js.read_bytes() if user_js.exists() else b""
    if b"app.update.enabled" not in existing:
        separator = b"\n" if existing else b""
        user_js.write_bytes(existing + separator + prefs.encode("ascii"))
    print("Profile preferences configured (updates disabled via user.js)")


def create_shortcut(base_dir):
    shortcut_path = base_dir / "Firefox Portable.lnk"
    exe_path = base_dir / "Firefox" / "core" / "firefox.exe"
    profile_path = base_dir / "Firefox" / "profile"
    if not exe_path.exists():
        return

    def quote(value):
        return "'" + str(value).replace("'", "''") + "'"

    arguments = f'-profile "{profile_path}" -no-remote'
    ps_script = f"""
$ErrorActionPreference = 'Stop'
$ws = New-Object -ComObject WScript.Shell
$shortcut = $ws.CreateShortcut({quote(shortcut_path)})
$shortcut.TargetPath = {quote(exe_path)}
$shortcut.Arguments = {quote(arguments)}
$shortcut.WorkingDirectory = {quote(exe_path.parent)}
$shortcut.IconLocation = {quote(exe_path)}
$shortcut.Save()
"""
    try:
        subprocess.run(["powershell", "-NoProfile", "-Command", ps_script],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        print(f"Shortcut created: {shortcut_path}")
    except Exception:
        print("Warning: Could not create shortcut")


def install_firefox(base_dir, seven, aria2_path=None, target_version=None):
    install_dir = base_dir / "Firefox"
    core_dir = install_dir / "core"
    backup_dir = install_dir / "core_backup"
    profile_dir = install_dir / "profile"
    exe = core_dir / "firefox.exe"
    current_ver = get_version(exe) if exe.exists() else None

    if target_version:
        url = VERSIONED_URL.format(version=target_version)
        print(f"Target version: {target_version}")
        action = "Installing"
        if current_ver:
            print(f"Installed: {current_ver}")
            if compare_versions(current_ver, target_version):
                print(f"Firefox {target_version} is already installed")
                disable_updates(base_dir)
                return True
            old, new = version_key(current_ver), version_key(target_version)
            if old is None or new is None:
                action = "Changing"
            else:
                action = "Downgrading" if new < old else "Updating"
        print(f"{action} Firefox to {target_version}...")
    else:
        url = LATEST_URL
        remote_ver = get_remote_version(url)
        print(f"Debug: Current='{current_ver or ''}' Remote='{remote_ver or ''}'")
        if current_ver:
            if not remote_ver:
                print("Error: Could not check the latest version. Nothing was changed.")
                return False
            print(f"Installed: {current_ver}, Remote: {remote_ver}")
            match = compare_versions(current_ver, remote_ver)
            print(f"Debug: Version match = {match}")
            if match:
                print("Firefox is up to date")
                disable_updates(base_dir)
                return True
            print("Updating Firefox...")
        else:
            print("Installing Firefox...")

    temp_dir = base_dir / "temp"
    backed_up = False
    try:
        # Start clean so leftovers from an interrupted run are never used
        shutil.rmtree(temp_dir, ignore_errors=True)
        temp_dir.mkdir(exist_ok=True)
        installer = temp_dir / "installer.exe"
        download(url, installer, aria2_path)

        print("Extracting...")
        extract_dir = temp_dir / "extract"
        extract_dir.mkdir(exist_ok=True)
        subprocess.run([seven, "x", str(installer), f"-o{extract_dir}", "-y"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        firefox_core = next((Path(root) for root, _, files in os.walk(extract_dir)
                             if "firefox.exe" in files), None)
        if not firefox_core:
            print("Error: Firefox core not found")
            return False

        install_dir.mkdir(exist_ok=True)
        if core_dir.exists():
            if backup_dir.exists():
                shutil.rmtree(backup_dir)
            try:
                # A plain rename either fully succeeds or changes nothing
                core_dir.rename(backup_dir)
            except OSError:
                print("Cannot update: close Firefox completely and run the script again.")
                return False
            backed_up = True

        firefox_core.rename(core_dir)
        profile_dir.mkdir(parents=True, exist_ok=True)
        new_ver = get_version(exe)
        print(f"Success! Firefox version: {new_ver}")
        disable_updates(base_dir)
        shutil.rmtree(backup_dir, ignore_errors=True)
        return True
    except Exception as e:
        print(f"Error: {e}")
        if backed_up:
            shutil.rmtree(core_dir, ignore_errors=True)
            backup_dir.rename(core_dir)
        return False
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def parse_target_version(args):
    target = None
    i = 0
    while i < len(args):
        if args[i] in ("--version", "-v"):
            value = args[i + 1].strip() if i + 1 < len(args) else ""
            if not re.fullmatch(r'\d+(\.\d+)+[0-9a-z]*', value):
                raise ValueError(f"{args[i]} needs a version number, for example 160.0")
            target = value
            i += 2
        else:
            i += 1
    return target


def wait_and_close():
    print("\033[92m\nSuccess! Closing in 3 seconds...\033[0m")
    print("\033[90mPress Enter to close immediately\033[0m")
    for i in range(3, 0, -1):
        print(f"{i}...", end='', flush=True)
        start_time = time.time()
        while time.time() - start_time < 1:
            if msvcrt.kbhit() and msvcrt.getch() == b'\r':
                print("\nClosing now...")
                return
            time.sleep(0.05)
    print()


def fail(message=None):
    if message:
        print(message)
    input("\033[91m\nErrors occurred. Press Enter to exit.\033[0m")
    sys.exit(1)


def main():
    if os.name != "nt":
        print("Windows only")
        sys.exit(1)
    os.system("")  # enables ANSI colors in the classic console

    try:
        target_version = parse_target_version(sys.argv[1:])
    except ValueError as e:
        fail(f"Error: {e}")
    if target_version:
        print(f"Version override: will install/downgrade to Firefox {target_version}")

    seven = find_dependency("7zr.exe")
    if not seven:
        fail("Error: 7zr.exe not found in Dependencies folder.")
    aria2_path = find_dependency("aria2c.exe")
    if aria2_path:
        print(f"Found aria2: {aria2_path}")
    else:
        print("aria2 not found, using default download method")
    print(f"Working directory: {BASE_DIR}\n")

    try:
        success = install_firefox(BASE_DIR, seven, aria2_path, target_version)
        create_shortcut(BASE_DIR)
    except Exception as e:
        fail(f"Error: {e}")

    if success:
        wait_and_close()
    else:
        fail()


if __name__ == "__main__":
    main()
