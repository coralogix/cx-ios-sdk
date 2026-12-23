#!/usr/bin/env python3
"""Keep each shipped module's privacy manifest in step with the APIs it calls.

App Store Connect rejects an upload whose binary calls a "required reason" API
that no privacy manifest declares (ITMS-91053). An SDK carries its own manifest,
so a module that starts calling one of those APIs must declare the category in
its `PrivacyInfo.xcprivacy`, or every customer's next upload is at risk.

Two modes:

  lint      For every library target in Package.swift (test targets excluded),
            scan its sources for required-reason APIs and fail when a category
            used is not declared in `<target path>/PrivacyInfo.xcprivacy`. Also
            fail when a manifest exists but SPM or CocoaPods would not ship it,
            or declares a reason Apple does not define for that category.
            A declared category no scanned call accounts for is a warning only:
            the patterns below are a net, not a proof, and deleting a needed
            declaration is the costlier mistake.

  selftest  Run the rules against throwaway fixtures, so a pattern that stops
            matching fails the build instead of reporting clean.

The patterns follow Apple's list in "Describing use of required reason API".
When Apple adds an API or a reason, add it here.
"""

import os
import plistlib
import re
import sys

EXIT_OK, EXIT_VIOLATIONS = 0, 1

MANIFEST = "PrivacyInfo.xcprivacy"
SOURCE_SUFFIXES = (".swift", ".m", ".mm", ".h", ".c", ".cpp")

# A C call, bare or module-qualified: not a member access or part of a longer identifier.
def _c_calls(*names):
    return r"(?<![\w.])(?:(?:Darwin|Glibc|Foundation)\.)?(?:" + "|".join(names) + r")\s*\("

# category -> (patterns that indicate a use, reasons Apple defines for it)
CATEGORIES = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": (
        [
            # Foundation keys and accessors. `creationDate` / `modificationDate`
            # alone are too common as our own field names, so only their
            # FileAttributeKey / URLResourceValues spellings count.
            r"\.(?:contentModificationDate|creationDate|contentAccessDate|attributeModificationDate)Key\b",
            r"\.contentModificationDate\b",
            r"\bFileAttributeKey\.(?:creationDate|modificationDate)\b",
            r"\[\s*\.(?:creationDate|modificationDate)\s*\]",
            r"\bfile(?:Creation|Modification)Date\s*\(",
            # Returns the timestamps above, so treat the call itself as a use.
            r"\battributesOfItem(?:AtPath)?\b",
            r"\bNS(?:FileCreationDate|FileModificationDate|URLContentModificationDateKey|URLCreationDateKey"
            r"|URLContentAccessDateKey|URLAttributeModificationDateKey)\b",
            _c_calls("stat", "lstat", "fstat", "fstatat", "getattrlist", "fgetattrlist", "getattrlistat",
                     "getattrlistbulk"),
        ],
        {"DDA9.1", "C617.1", "3B52.1", "0A2A.1"},
    ),
    "NSPrivacyAccessedAPICategorySystemBootTime": (
        [
            r"\bsystemUptime\b",
            r"\bmach_absolute_time\b",
            r"\bkern\.boottime\b|\bKERN_BOOTTIME\b",
        ],
        {"35F9.1", "8FFB.1", "3D61.1"},
    ),
    "NSPrivacyAccessedAPICategoryDiskSpace": (
        [
            r"\bvolume(?:AvailableCapacity\w*|TotalCapacity)(?:Key)?\b",
            r"\bNSURLVolume(?:AvailableCapacity\w*|TotalCapacity)Key\b",
            r"\.system(?:Free)?Size\b",
            r"\bNSFileSystem(?:Free)?Size\b",
            r"\battributesOfFileSystem(?:ForPath)?\b",
            _c_calls("statfs", "statvfs", "fstatfs", "fstatvfs"),
        ],
        {"85F4.1", "E174.1", "7D9E.1", "B728.1"},
    ),
    "NSPrivacyAccessedAPICategoryActiveKeyboards": (
        [r"\bactiveInputModes\b"],
        {"3EC4.1", "54BD.1"},
    ),
    "NSPrivacyAccessedAPICategoryUserDefaults": (
        [r"\b(?:NS)?UserDefaults\b", r"@AppStorage\b"],
        {"CA92.1", "1C8F.1", "C56D.1", "AC6B.1"},
    ),
}

COMPILED = {category: [re.compile(p) for p in patterns] for category, (patterns, _) in CATEGORIES.items()}

# String literals are matched too, so a `//` inside one (a URL) doesn't start a comment.
_COMMENT_OR_STRING = re.compile(r'"""[\s\S]*?"""|"(?:\\.|[^"\\\n])*"|/\*[\s\S]*?\*/|//[^\n]*')
_TARGET = re.compile(r"\.(target|testTarget|binaryTarget|executableTarget|macro|plugin)\s*\(")
_PATH = re.compile(r'\bpath\s*:\s*"([^"]+)"')
_NAME = re.compile(r'\bname\s*:\s*"([^"]+)"')
_RESOURCE_BUNDLES = re.compile(r"resource_bundles\s*=\s*\{(.*?)\}", re.S)
_SOURCE_FILES = re.compile(r"""source_files\s*=\s*(\[[^\]]*\]|'[^']*'|"[^"]*")""")


def _strip_comments(text):
    # Blank comments out but keep their newlines, so line numbers stay true.
    def blank(match):
        token = match.group(0)
        return token if token.startswith('"') else "\n" * token.count("\n")
    return _COMMENT_OR_STRING.sub(blank, text)


def _call_end(text, open_paren):
    """Index just past the `)` that closes the `(` at `open_paren`."""
    depth, in_string, i = 0, False, open_paren
    while i < len(text):
        char = text[i]
        if in_string:
            if char == "\\":
                i += 1
            elif char == '"':
                in_string = False
        elif char == '"':
            in_string = True
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def library_targets(package_swift):
    """(path, declaration text) for every top-level `.target(` in Package.swift."""
    text = _strip_comments(package_swift)
    targets, consumed = [], 0
    for match in _TARGET.finditer(text):
        # A `.target(name:)` inside a dependencies list belongs to the enclosing target.
        if match.start() < consumed:
            continue
        consumed = _call_end(text, match.end() - 1)
        if match.group(1) != "target":
            continue
        block = text[match.start():consumed]
        path, name = _PATH.search(block), _NAME.search(block)
        if path:
            targets.append((path.group(1).rstrip("/"), block))
        elif name:
            targets.append((f"Sources/{name.group(1)}", block))  # SPM's default layout
    return targets


def scan_uses(root, module_dir):
    """category -> sorted ["file:line", ...] for each required-reason call in the module."""
    uses = {}
    for directory, _, files in os.walk(os.path.join(root, module_dir)):
        for name in sorted(files):
            if not name.endswith(SOURCE_SUFFIXES):
                continue
            full = os.path.join(directory, name)
            with open(full, encoding="utf-8", errors="replace") as handle:
                lines = _strip_comments(handle.read()).split("\n")
            rel = os.path.relpath(full, root)
            for number, line in enumerate(lines, 1):
                for category, patterns in COMPILED.items():
                    if any(p.search(line) for p in patterns):
                        uses.setdefault(category, []).append(f"{rel}:{number}")
    return uses


def read_manifest(path):
    """(declared {category: reasons}, errors)."""
    try:
        with open(path, "rb") as handle:
            plist = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        return {}, [f"{path}: not a readable property list ({error})"]
    if not isinstance(plist, dict):
        return {}, [f"{path}: the root is not a dictionary"]
    errors = []
    for key in ("NSPrivacyTracking", "NSPrivacyTrackingDomains", "NSPrivacyCollectedDataTypes",
                "NSPrivacyAccessedAPITypes"):
        if key not in plist:
            errors.append(f"{path}: missing {key}")
    declared = {}
    for entry in plist.get("NSPrivacyAccessedAPITypes", []):
        if not isinstance(entry, dict):
            errors.append(f"{path}: NSPrivacyAccessedAPITypes entry {entry!r} is not a dictionary")
            continue
        category = entry.get("NSPrivacyAccessedAPIType")
        reasons = entry.get("NSPrivacyAccessedAPITypeReasons", [])
        if category not in CATEGORIES:
            errors.append(f"{path}: unknown API category {category!r}")
            continue
        if not reasons:
            errors.append(f"{path}: {category} declares no reason")
        unknown = sorted(set(reasons) - CATEGORIES[category][1])
        if unknown:
            errors.append(f"{path}: {category} has reasons Apple does not define for it: {', '.join(unknown)}")
        declared[category] = reasons
    return declared, errors


def _podspecs(root):
    return {name: open(os.path.join(root, name), encoding="utf-8").read()
            for name in sorted(os.listdir(root)) if name.endswith(".podspec")}


def check(root):
    """(errors, warnings) for the repository at `root`."""
    errors, warnings = [], []
    with open(os.path.join(root, "Package.swift"), encoding="utf-8") as handle:
        targets = library_targets(handle.read())
    if not targets:
        return [f"{root}/Package.swift: no library targets found - has its layout changed?"], []
    podspecs = _podspecs(root)

    for module_dir, block in targets:
        if not os.path.isdir(os.path.join(root, module_dir)):
            errors.append(f"Package.swift: target source directory {module_dir} not found - set its path:")
            continue
        uses = scan_uses(root, module_dir)
        manifest_rel = f"{module_dir}/{MANIFEST}"
        manifest = os.path.join(root, manifest_rel)
        has_manifest = os.path.isfile(manifest)

        if not has_manifest:
            for category, where in sorted(uses.items()):
                errors.append(f"{module_dir}: calls {category} API ({', '.join(where)}) but has no {manifest_rel}")
            continue

        declared, manifest_errors = read_manifest(manifest)
        errors += manifest_errors
        for category, where in sorted(uses.items()):
            if category not in declared:
                errors.append(f"{manifest_rel}: does not declare {category}, used at {', '.join(where)}")
        for category in sorted(set(declared) - set(uses)):
            warnings.append(f"{manifest_rel}: declares {category} but no call to it was found in {module_dir}")

        if MANIFEST not in block or "resources" not in block:
            errors.append(f"Package.swift: target at {module_dir} does not list {MANIFEST} in its resources")
        if not podspecs:
            continue  # Swift Package Manager only: no pod to ship the manifest.
        # The manifest must ride in the pod that compiles the module, not just any pod.
        owners = [spec for spec in podspecs.values()
                  if any(re.search(r"""['"]""" + re.escape(module_dir) + "/", files.group(1))
                         for files in _SOURCE_FILES.finditer(spec))]
        if not any(manifest_rel in bundles.group(1)
                   for spec in owners for bundles in _RESOURCE_BUNDLES.finditer(spec)):
            errors.append(f"no podspec that compiles {module_dir} ships {manifest_rel} in a resource_bundles entry")
    return errors, warnings


def lint(root):
    errors, warnings = check(root)
    for warning in warnings:
        print(f"::warning::{warning}")
    for error in errors:
        print(f"::error::{error}")
    if errors:
        print(f"{len(errors)} privacy manifest problem(s). Declare the category with a reason from Apple's "
              "\"Describing use of required reason API\" in the module's PrivacyInfo.xcprivacy.")
        return EXIT_VIOLATIONS
    print("privacy manifests ok")
    return EXIT_OK


# --- selftest ---------------------------------------------------------------

_PACKAGE = """
let package = Package(targets: [
    .target(name: "Lib", dependencies: [.target(name: "Clean")], path: "Lib/Sources/"%s),
    .target(name: "Clean", path: "Clean/Sources/"),
    .target(name: "Plain"),
    .testTarget(name: "LibTests", path: "Tests/LibTests/"),
])
"""

_PODSPEC = ("spec.source_files = ['Lib/Sources/**/*.swift']\n"
            "spec.resource_bundles = { 'LibPrivacy' => ['Lib/Sources/PrivacyInfo.xcprivacy'] }\n")


def _manifest(categories):
    return plistlib.dumps({
        "NSPrivacyTracking": False,
        "NSPrivacyTrackingDomains": [],
        "NSPrivacyCollectedDataTypes": [],
        "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": c, "NSPrivacyAccessedAPITypeReasons": r} for c, r in categories.items()
        ],
    })


def _fixture(directory, lib_source, manifest=None, bundled=True, podspec=_PODSPEC, plain_source="let x = 1\n",
             other_podspec=None):
    import shutil
    shutil.rmtree(directory, ignore_errors=True)
    for sub in ("Lib/Sources", "Clean/Sources", "Sources/Plain", "Tests/LibTests"):
        os.makedirs(os.path.join(directory, sub))
    with open(os.path.join(directory, "Sources/Plain/Code.swift"), "w") as handle:
        handle.write(plain_source)
    resources = ', resources: [.copy("PrivacyInfo.xcprivacy")]' if bundled else ""
    with open(os.path.join(directory, "Package.swift"), "w") as handle:
        handle.write(_PACKAGE % resources)
    if podspec is not None:
        with open(os.path.join(directory, "Lib.podspec"), "w") as handle:
            handle.write(podspec)
    if other_podspec is not None:
        with open(os.path.join(directory, "Other.podspec"), "w") as handle:
            handle.write(other_podspec)
    with open(os.path.join(directory, "Lib/Sources/Code.swift"), "w") as handle:
        handle.write(lib_source)
    with open(os.path.join(directory, "Clean/Sources/Code.swift"), "w") as handle:
        handle.write("struct S { let creationDate: Double; func f() { _ = s.creationDate } }\n")
    with open(os.path.join(directory, "Tests/LibTests/T.swift"), "w") as handle:
        handle.write("let d = UserDefaults.standard\n")
    if manifest is not None:
        with open(os.path.join(directory, "Lib/Sources", MANIFEST), "wb") as handle:
            handle.write(manifest)
    return check(directory)


def _check_patterns():
    hits = {
        "NSPrivacyAccessedAPICategoryFileTimestamp": [
            "let k: URLResourceKey = .contentModificationDateKey",
            "url.resourceValues(forKeys: keys).contentModificationDate",
            "FileManager.default.attributesOfItem(atPath: p)",
            "attrs[.modificationDate]",
            "var s = stat(); stat(path, &s)",
            "[[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil]",
            "NSURLCreationDateKey",
        ],
        "NSPrivacyAccessedAPICategorySystemBootTime": [
            "let t = mach_absolute_time()",
            "ProcessInfo.processInfo.systemUptime",
        ],
        "NSPrivacyAccessedAPICategoryDiskSpace": [
            "[.volumeAvailableCapacityForImportantUsageKey]",
            "attrs[.systemFreeSize]",
            "statvfs(path, &info)",
            "Darwin.statfs(path, &info)",
        ],
        "NSPrivacyAccessedAPICategoryActiveKeyboards": ["UITextInputMode.activeInputModes"],
        "NSPrivacyAccessedAPICategoryUserDefaults": ["UserDefaults.standard.set(1, forKey: k)",
                                                     "[NSUserDefaults standardUserDefaults]"],
    }
    for category, lines in hits.items():
        for line in lines:
            assert any(p.search(line) for p in COMPILED[category]), f"{category} missed: {line}"
    misses = [
        "let creationDate: TimeInterval",
        "session.creationDate",
        "init(sessionId: s, creationDate: d)",
        "let now = CACurrentMediaTime()",
        "DispatchTime.now().uptimeNanoseconds",
        "self.stat(x)",
        "UIFont.systemFontSize",
        "sysctl(&mib, 4, &info, &size, nil, 0)",
    ]
    for line in misses:
        for category, patterns in COMPILED.items():
            assert not any(p.search(line) for p in patterns), f"{category} false positive: {line}"


def _check_repository_rules(directory):
    boot = {"NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"]}
    uses_boot = "let t = mach_absolute_time()\n"

    errors, _ = _fixture(directory, uses_boot, _manifest(boot))
    assert errors == [], f"a declared, bundled use was rejected: {errors}"

    errors, _ = _fixture(directory, uses_boot)
    assert any("has no Lib/Sources/PrivacyInfo.xcprivacy" in e for e in errors), errors

    errors, _ = _fixture(directory, uses_boot + "let d = UserDefaults.standard\n", _manifest(boot))
    assert len(errors) == 1 and "does not declare NSPrivacyAccessedAPICategoryUserDefaults" in errors[0], errors
    assert "Code.swift:2" in errors[0], f"the use site is not reported: {errors}"

    errors, _ = _fixture(directory, "// mach_absolute_time() in a comment\n/* systemUptime */\n")
    assert errors == [], f"a comment counted as a use: {errors}"

    errors, _ = _fixture(directory, uses_boot, _manifest({"NSPrivacyAccessedAPICategorySystemBootTime": ["XXXX.1"]}))
    assert any("Apple does not define" in e for e in errors), errors

    errors, _ = _fixture(directory, uses_boot, _manifest(boot), bundled=False)
    assert any("does not list PrivacyInfo.xcprivacy in its resources" in e for e in errors), errors

    errors, _ = _fixture(directory, uses_boot, _manifest(boot), podspec=None)
    assert errors == [], f"a package with no podspecs still needs a pod to ship the manifest: {errors}"

    errors, _ = _fixture(directory, uses_boot, _manifest(boot), podspec="spec.source_files = 'Lib/**'\n")
    assert any("no podspec that compiles Lib/Sources ships" in e for e in errors), errors

    errors, _ = _fixture(directory, uses_boot, _manifest(boot),
                         podspec="spec.exclude_files = 'Lib/Sources/PrivacyInfo.xcprivacy'\n"
                                 "spec.resource_bundles = { 'X' => ['Other/*'] }\n")
    assert any("no podspec that compiles Lib/Sources ships" in e for e in errors), f"a path outside resource_bundles counted: {errors}"

    errors, _ = _fixture(directory, uses_boot, _manifest(boot), podspec="spec.source_files = 'Lib/Sources/**/*.swift'\n",
                         other_podspec="spec.source_files = 'Clean/Sources/**/*.swift'\n"
                                       "spec.resource_bundles = { 'X' => ['Lib/Sources/PrivacyInfo.xcprivacy'] }\n")
    assert any("no podspec that compiles Lib/Sources ships" in e for e in errors), \
        f"a manifest in another module's pod counted: {errors}"

    errors, _ = _fixture(directory, 'let u = URL(string: "https://x.io")!; let t = mach_absolute_time()\n')
    assert any("has no Lib/Sources/PrivacyInfo.xcprivacy" in e for e in errors), f"a URL hid a call: {errors}"

    errors, _ = _fixture(directory, uses_boot, _manifest(boot), plain_source="let d = UserDefaults.standard\n")
    assert any("Sources/Plain: calls NSPrivacyAccessedAPICategoryUserDefaults" in e for e in errors), \
        f"a target on SPM's default path was not scanned: {errors}"

    entry_not_dict = plistlib.dumps({"NSPrivacyTracking": False, "NSPrivacyTrackingDomains": [],
                                     "NSPrivacyCollectedDataTypes": [],
                                     "NSPrivacyAccessedAPITypes": ["NSPrivacyAccessedAPICategoryDiskSpace"]})
    errors, _ = _fixture(directory, uses_boot, entry_not_dict)
    assert any("is not a dictionary" in e for e in errors), errors

    errors, _ = _fixture(directory, uses_boot, plistlib.dumps([]))
    assert any("root is not a dictionary" in e for e in errors), errors

    errors, warnings = _fixture(directory, "let x = 1\n", _manifest(boot))
    assert errors == [] and len(warnings) == 1 and "SystemBootTime" in warnings[0], (errors, warnings)


def selftest():
    if not __debug__:
        raise SystemExit("selftest asserts; do not run it under python -O")
    import tempfile
    _check_patterns()
    with tempfile.TemporaryDirectory() as directory:
        _check_repository_rules(os.path.join(directory, "repo"))
    print("selftest ok")
    return EXIT_OK


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "lint"
    if mode == "selftest":
        sys.exit(selftest())
    if mode == "lint":
        sys.exit(lint(os.environ.get("GITHUB_WORKSPACE") or os.getcwd()))
    sys.exit(f"usage: {sys.argv[0]} [lint|selftest]")
