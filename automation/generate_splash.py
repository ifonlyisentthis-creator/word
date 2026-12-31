"""Keep the original shield command, using the project's Dart image library."""

from pathlib import Path
import shutil
import subprocess
import sys


def generate(design: str) -> None:
    script = Path(__file__).resolve().with_suffix(".dart")
    dart = shutil.which("dart")
    if not dart:
        raise SystemExit("Install Flutter and add its bin directory to PATH.")
    # Flutter on Windows exposes dart.bat. Prefer the SDK executable so output
    # paths are passed as arguments without a second round of shell parsing.
    if Path(dart).suffix.lower() == ".bat":
        sdk = Path(dart).parent / "cache" / "dart-sdk" / "bin" / "dart.exe"
        if sdk.is_file():
            dart = str(sdk)
    subprocess.run([dart, str(script), design, *sys.argv[1:]], check=True)


if __name__ == "__main__":
    generate("shield")
