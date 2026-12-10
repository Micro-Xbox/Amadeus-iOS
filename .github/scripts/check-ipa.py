"""Check the packaged device build and export entitlement templates for re-signing."""
import os
import plistlib
import subprocess
from pathlib import Path

app = Path("Payload/Amadeus.app")
base = os.environ["APP_ID"]
group = f"group.{base}"
sources = Path("src/ios")
extensions = {
    "ShareExtension": "ShareExtension/ShareExtension.entitlements",
    "FileProvider": "FileProvider/FileProvider.entitlements",
    "AgentWidget": "AgentWidget/AgentWidget.entitlements",
}
expected = {f"{base}.{key}": value for key, value in extensions.items()}
expected[base] = "Minis.entitlements"
for bundle in [app, *sorted((app / "PlugIns").glob("*.appex"))]:
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    identifier = info["CFBundleIdentifier"]
    source = sources / expected.pop(identifier)
    assert info["AmadeusAppGroupIdentifier"] == group, identifier
    assert info["AmadeusFileProviderDomainIdentifier"] == f"{base}.files", identifier
    if bundle == app:
        assert 2 in info["UIDeviceFamily"]
    if identifier == f"{base}.FileProvider":
        assert info["NSExtension"]["NSExtensionFileProviderDocumentGroup"] == group
    entitlements = source.read_text().replace("$(APP_GROUP_ID)", group)
    assert plistlib.loads(entitlements.encode())["com.apple.security.application-groups"] == [group]
    Path("signing", identifier + ".plist").write_text(entitlements)
assert not expected, expected
assert (app / "alpine-rootfs.zip").stat().st_size > 0
for path in app.rglob("*"):
    assert path.suffix.lower() not in {".gsvbundle", ".moc3", ".pth", ".ckpt", ".safetensors"}
    assert path.name.lower() != "live2dcubismcore.min.js"
    if not path.is_file():
        continue
    with path.open("rb") as stream:
        magic = stream.read(4)
    if magic not in (bytes.fromhex("cffaedfe"), bytes.fromhex("cafebabe")):
        continue
    subprocess.run(["lipo", str(path), "-verify_arch", "arm64"], check=True)
    subprocess.run(["otool", "-L", str(path)], check=True)
