#!/usr/bin/env python3
"""Extract and verify App Intents metadata for the manually assembled app."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

SHORTCUTS = {
    "NewTerminalIntent", "OpenFolderInTerminalIntent", "NewTerminalTabIntent", "SplitTerminalPaneIntent",
    "ShowQuickTerminalIntent", "ShowAgentOverviewIntent", "ListTerminalsIntent", "GetTerminalStatusIntent",
    "FocusTerminalIntent", "RequestCommandIntent",
}
WORKSPACE_ACTIONS = {
    "AttachWorkspaceIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent", "FocusWorkspacePaneIntent",
}
INTENTS = SHORTCUTS | WORKSPACE_ACTIONS
ENTITIES = {"TerminalEntity", "WorkspacePaneEntity"}
LOCAL_DEVICE_AUTHENTICATION = 2
# Read-only actions read bounded metadata and never show a window or approval UI, so they may answer
# without activating the app. Encodings verified from the stable SDK's extract.actionsdata.
BACKGROUND_INTENTS = {
    "ListTerminalsIntent", "GetTerminalStatusIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent",
}
BACKGROUND, FOREGROUND_IMMEDIATE = 1, 2


def validate_metadata(path):
    data = json.loads(Path(path).read_text())
    actions = data.get("actions", {})
    # Exact match: an unlisted action would otherwise skip the foreground check below.
    if set(actions) != INTENTS:
        raise ValueError("Siri metadata actions must match the AkiTTY allowlist")
    shortcuts = data.get("autoShortcuts", [])
    if len(shortcuts) != len(SHORTCUTS) or {item.get("actionIdentifier") for item in shortcuts} != SHORTCUTS:
        raise ValueError("Siri metadata is missing default App Shortcuts")
    for item in shortcuts:
        phrases = item.get("phraseTemplates", [])
        if not phrases or any("${applicationName}" not in phrase.get("key", "") for phrase in phrases):
            raise ValueError("Each Siri phrase must include the application name")
    entities = data.get("entities", {})
    for entity in ENTITIES:
        query = entity + "Query"
        if (data.get("queries", {}).get(query, {}).get("entityType") != entity
                or entities.get(entity, {}).get("defaultQueryIdentifier", "").split(".")[-1] != query):
            raise ValueError("Siri metadata is missing terminal entities or their queries")
    properties = entities["WorkspacePaneEntity"].get("properties", [])
    if {field.get("identifier") for field in properties} != {"name", "connection", "state"}:
        raise ValueError("Workspace shortcuts must expose only the name, connection kind and observed state")
    # Every action that opens a window or needs approval must foreground before it runs; only the
    # read-only allowlist runs in the background.
    for name in sorted(BACKGROUND_INTENTS):
        if actions[name].get("supportedModes") != BACKGROUND:
            raise ValueError(name + " must run in the background")
    if any(actions[name].get("supportedModes") != FOREGROUND_IMMEDIATE for name in INTENTS - BACKGROUND_INTENTS):
        raise ValueError("Terminal actions must run in the foreground")
    for name, action in actions.items():
        if (action.get("authenticationPolicy") != LOCAL_DEVICE_AUTHENTICATION
                or action.get("isAuthPolExplicit") is not True or action.get("isDiscoverable") is not True):
            raise ValueError(name + " must be discoverable and require local device authentication")
    if actions["AttachWorkspaceIntent"].get("parameters"):
        raise ValueError("AttachWorkspaceIntent must require the interactive workspace picker")
    for name, parameter, entity, optional in [
        ("RequestCommandIntent", "terminal", "TerminalEntity", False),
        ("FocusTerminalIntent", "terminal", "TerminalEntity", False),
        ("GetTerminalStatusIntent", "terminal", "TerminalEntity", False),
        ("NewTerminalTabIntent", "terminal", "TerminalEntity", True),
        ("SplitTerminalPaneIntent", "terminal", "TerminalEntity", True),
        ("FocusWorkspacePaneIntent", "pane", "WorkspacePaneEntity", False),
        ("GetWorkspacePaneStatusIntent", "pane", "WorkspacePaneEntity", False),
    ]:
        matches = [field for field in actions[name].get("parameters", []) if field.get("name") == parameter]
        if (len(matches) != 1 or matches[0].get("isOptional") is not optional
                or matches[0].get("valueType", {}).get("entity", {}).get("wrapper", {}).get("typeName") != entity):
            raise ValueError(name + " has the wrong " + entity + " target")
    # Check the composition users build in Shortcuts. A string output would
    # still train phrases, but could not be passed to the typed next action.
    for name in ["AttachWorkspaceIntent", "ListTerminalsIntent", "ListWorkspacePanesIntent", "GetTerminalStatusIntent",
                 "GetWorkspacePaneStatusIntent", "NewTerminalIntent", "NewTerminalTabIntent",
                 "OpenFolderInTerminalIntent", "SplitTerminalPaneIntent"]:
        output = actions[name].get("outputType", {})
        if name.startswith("List") or name == "AttachWorkspaceIntent":
            output = output.get("array", {}).get("wrapper", {}).get("memberValueType", {})
        entity = "WorkspacePaneEntity" if name in WORKSPACE_ACTIONS else "TerminalEntity"
        if output.get("entity", {}).get("wrapper", {}).get("typeName") != entity:
            raise ValueError(name + " must return the expected " + entity + " reference")
    return data


def validate_linked_types(data, symbols):
    # The metadata compiler consumes source constants independently of the
    # linker. Check the actual bundle executable after stripping, including
    # actions that are not referenced by the default shortcuts provider.
    types = [data.get("autoShortcutProviderMangledName")]
    for category in ["actions", "entities", "queries"]:
        types.extend(item.get("mangledTypeName") for item in data[category].values())
    # Swift type context descriptors use the Mn suffix.
    for name in types:
        if not name or "_$s" + name + "Mn" not in symbols:
            raise ValueError(f"Missing linked App Intents type descriptor for {name}")


def tool_output(*args):
    return subprocess.check_output(args, text=True).strip()


def validate_training(data, path):
    training = Path(path).read_text()
    for shortcut in data["autoShortcuts"]:
        if "name: " + shortcut["actionIdentifier"] + "_" not in training:
            raise ValueError("Siri training is missing an action")
        for phrase in shortcut["phraseTemplates"]:
            if phrase["key"].replace("${applicationName}", "${+applicationName}") not in training:
                raise ValueError("Siri training is missing spoken phrases; check CFBundleDevelopmentRegion")


def module_constants(intermediates, module, anchor, architecture, source_stems=None):
    # Whole-module optimization emits one *-primary file instead of a file for
    # each source. In a reused build directory, an incremental edit may only
    # update one non-anchor source. Ignore constants for deleted sources.
    primary = module + "-primary.swiftconstvalues"
    directories = {p.parent for name in [anchor + ".swiftconstvalues", primary]
                   for p in intermediates.rglob(name) if p.parent.name == architecture}
    groups = []
    for directory in sorted(directories):
        if (directory / primary).is_file():
            groups.append([directory / primary])
        if (directory / (anchor + ".swiftconstvalues")).is_file():
            files = sorted(p for p in directory.glob("*.swiftconstvalues")
                           if not p.name.endswith("-primary.swiftconstvalues")
                           and (source_stems is None or p.stem in source_stems))
            if files:
                groups.append(files)
    if not groups:
        raise ValueError("Missing Swift intent constants. Build with Xcode 27.2+ and the Swift build engine before packaging.")
    # Prefer the complete whole-module file on an exact timestamp tie.
    return max(groups, key=lambda files: (max(p.stat().st_mtime_ns for p in files), files[0].name == primary))


def module_sources(directory):
    return sorted(
        path for path in directory.rglob("*.swift")
        if path.is_file() and path.relative_to(directory).parts[0] != "Resources"
    )


def extract(build_dir, configuration, resources, binary):
    root = Path(__file__).resolve().parents[1]
    # Swift's build engine emits constants as a supplemental compile output.
    # Restrict discovery to the selected configuration, never another build's
    # debug/release or index-only output. Missing metadata fails the bundle build.
    intermediates = build_dir / "out/Intermediates.noindex/Akitty.build" / configuration.capitalize()
    sdk = tool_output("xcrun", "--show-sdk-path")
    toolchain = str(Path(tool_output("xcrun", "--find", "swiftc")).parents[2])
    xcode_version = tool_output("xcodebuild", "-version").split("Build version ")[-1]
    architectures = tool_output("lipo", "-archs", str(binary)).split()
    if len(architectures) != 1:
        raise ValueError("Extract Siri metadata before assembling a universal app")
    deployment = "27.2"
    with tempfile.TemporaryDirectory(prefix="akitty-intents-") as temporary:
        work = Path(temporary)
        outputs = []
        for module, anchor in [("AkittyKit", "SiriIntents"), ("Akitty", "AkittyShortcuts")]:
            sources = work / (module + ".sources")
            constants = work / (module + ".constants")
            files = module_sources(root / "macos/Sources" / module)
            module_values = module_constants(intermediates, module, anchor, architectures[0], {p.stem for p in files})
            sources.write_text("".join(f"{path}\n" for path in files))
            constants.write_text("".join(str(p) + "\n" for p in module_values))
            output = work / module if module == "AkittyKit" else resources
            command = [
                "xcrun", "appintentsmetadataprocessor", "--module-name", module,
                "--output", str(output), "--toolchain-dir", toolchain,
                "--sdk-root", sdk, "--xcode-version", xcode_version,
                "--platform-family", "macOS", "--deployment-target", deployment,
                "--target-triple", architectures[0] + "-apple-macos" + deployment,
                "--source-file-list", str(sources), "--swift-const-vals-list", str(constants),
            ]
            if outputs:
                dependencies = work / "static-metadata"
                dependencies.write_text("".join(str(p) + "\n" for p in outputs))
                command += ["--static-metadata-file-list", str(dependencies)]
            subprocess.run(command, check=True)
            outputs.append(output / "Metadata.appintents/extract.actionsdata")
        data = validate_metadata(outputs[-1])
        validate_linked_types(data, set(tool_output("xcrun", "nm", "-j", str(binary)).splitlines()))
        # Train/validate Siri phrases against the real bundle identity, just as
        # Xcode does for an app target. Failure must stop packaging before signing.
        subprocess.run([
            "xcrun", "appintentsnltrainingprocessor", "--extracted-metadata-path", str(resources / "Metadata.appintents"),
            "--infoplist-path", str(resources.parent / "Info.plist"), "--bundle-id", "com.defai.akitty",
            "--product-path", str(resources), "--temp-dir-path", str(work / "training"),
        ], check=True)
        validate_training(data, resources / "Metadata.appintents/root.ssu.yaml")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--configuration", choices=["debug", "release"], required=True)
    parser.add_argument("--resources", type=Path, required=True)
    parser.add_argument("--binary", type=Path, required=True)
    args = parser.parse_args()
    extract(args.build_dir, args.configuration, args.resources, args.binary)
