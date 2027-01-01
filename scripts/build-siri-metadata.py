#!/usr/bin/env python3
"""Extract and verify App Intents metadata for the manually assembled app."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import subprocess
import sys
import tempfile

BUNDLE_ID = "com.defai.akitty"
SKILLS_BUNDLE = Path(__file__).resolve().parents[1] / "macos/Siri/Skills.skillsbundle"
MAX_METADATA_BYTES = 1024 * 1024
# Keep the shipped phrases independent of both compiler outputs. Changing
# an existing voice trigger is a user-visible compatibility decision.
DEFAULT_PHRASES = {
    "NewTerminalIntent": ["Open a new terminal in ${applicationName}", "New ${applicationName} terminal"],
    "OpenFolderInTerminalIntent": ["Open a folder in ${applicationName}"],
    "NewTerminalTabIntent": ["New tab in ${applicationName}"],
    "SplitTerminalPaneIntent": ["Split the terminal in ${applicationName}"],
    "ShowQuickTerminalIntent": ["Show the quick terminal in ${applicationName}"],
    "ShowAgentOverviewIntent": ["Show agent overview in ${applicationName}", "Show agents in ${applicationName}"],
    "ListTerminalsIntent": ["List terminals in ${applicationName}", "List ${applicationName} terminals"],
    "GetTerminalStatusIntent": ["Get terminal status in ${applicationName}"],
    "FocusTerminalIntent": ["Focus a terminal in ${applicationName}"],
    "RequestCommandIntent": ["Request a command in ${applicationName}"],
}
SHORTCUTS = set(DEFAULT_PHRASES)
WORKSPACE_ACTIONS = {
    "AttachWorkspaceIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent", "FocusWorkspacePaneIntent",
}
# Listed in the Shortcuts action picker only: an app may declare at most ten App Shortcuts.
AUTOMATION_ACTIONS = {"ReclaimTerminalControlIntent", "WaitForTerminalIdleIntent"}
INTENTS = SHORTCUTS | WORKSPACE_ACTIONS | AUTOMATION_ACTIONS
ENTITIES = {"TerminalEntity", "WorkspacePaneEntity"}
# Typed copies of two TerminalEntity text properties, with the cases a saved shortcut compares against.
ENUMS = {
    "TerminalReadiness": ["idle", "busy", "edited", "exited", "unknown"],
    "TerminalInputOwner": ["human", "agent", "unknown"],
}
ENUM_PROPERTIES = {"readiness": "TerminalReadiness", "inputOwner": "TerminalInputOwner"}
# Siri tools are an Apple developer preview that distributed builds cannot use, and adding one makes the
# App Shortcuts above unavailable to Siri. Only an explicit preview build may register these actions.
# Workspace actions and reclaiming input, which revokes an agent's lease without confirmation, never do.
TOOL_PROTOCOL = "com.apple.link.systemProtocol.ToolIntent"
TOOL_INTENTS = SHORTCUTS | {"WaitForTerminalIdleIntent"}
SKILLS = {"inspect-terminal-activity", "request-terminal-command"}
LOCAL_DEVICE_AUTHENTICATION = 2
# Read-only actions read bounded metadata and never show a window or approval UI, so they may answer
# without activating the app. Reclaiming control only returns input to the person.
# Encodings verified from the stable SDK's extract.actionsdata.
BACKGROUND_INTENTS = {
    "ListTerminalsIntent", "GetTerminalStatusIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent",
} | AUTOMATION_ACTIONS
BACKGROUND, FOREGROUND_IMMEDIATE = 1, 2
# Encodings of @Parameter String, Int and IntentFile in the supported SDK.
STRING_TYPE, INT_TYPE, FILE_TYPE = 0, 2, 12
# The longest wait must end before the system stops a background action.
WAIT_SECONDS = {"LNValueTypeMetadataKeyNumberRangeType": {"int": {"wrapper": 0}},
                "LNValueTypeMetadataKeyNumberLowerBound": {"double": {"wrapper": 1}},
                "LNValueTypeMetadataKeyNumberUpperBound": {"double": {"wrapper": 25}},
                "LNValueTypeSpecificMetadataKeyDefaultValue": {"int": {"wrapper": 20}}}
TARGETS = {
    "RequestCommandIntent": ("terminal", "TerminalEntity", False),
    "FocusTerminalIntent": ("terminal", "TerminalEntity", False),
    "GetTerminalStatusIntent": ("terminal", "TerminalEntity", False),
    "NewTerminalTabIntent": ("terminal", "TerminalEntity", True),
    "SplitTerminalPaneIntent": ("terminal", "TerminalEntity", True),
    "FocusWorkspacePaneIntent": ("pane", "WorkspacePaneEntity", False),
    "GetWorkspacePaneStatusIntent": ("pane", "WorkspacePaneEntity", False),
    "ReclaimTerminalControlIntent": ("terminal", "TerminalEntity", False),
    "WaitForTerminalIdleIntent": ("terminal", "TerminalEntity", False),
}
VALUE_ACTIONS = {
    "AttachWorkspaceIntent", "ListTerminalsIntent", "ListWorkspacePanesIntent", "GetTerminalStatusIntent",
    "GetWorkspacePaneStatusIntent", "NewTerminalIntent", "NewTerminalTabIntent",
    "OpenFolderInTerminalIntent", "SplitTerminalPaneIntent",
} | AUTOMATION_ACTIONS


def validate_parameters(actions):
    for name, action in actions.items():
        expected = {TARGETS[name][0]} if name in TARGETS else set()
        if name == "RequestCommandIntent":
            expected.add("command")
        if name == "OpenFolderInTerminalIntent":
            expected.add("folder")
        if name == "WaitForTerminalIdleIntent":
            expected.add("timeout")
        parameters = action.get("parameters", [])
        if len(parameters) != len(expected) or {field.get("name") for field in parameters} != expected:
            raise ValueError(name + " has unexpected or missing parameters")
        fields = {field["name"]: field for field in parameters}
        if name in TARGETS:
            parameter, entity, optional = TARGETS[name]
            field = fields[parameter]
            if (field.get("isOptional") is not optional
                    or field.get("valueType", {}).get("entity", {}).get("wrapper", {}).get("typeName") != entity):
                raise ValueError(name + " has the wrong " + entity + " target")
        if "command" in fields:
            command = fields["command"]
            if (command.get("isOptional") is not False or
                    command.get("valueType", {}).get("primitive", {}).get("wrapper", {}).get("typeIdentifier") != STRING_TYPE):
                raise ValueError(name + " requires a text command")
        if "timeout" in fields:
            timeout = fields["timeout"]
            metadata = timeout.get("typeSpecificMetadata", [])
            limits = dict(zip(metadata[::2], metadata[1::2]))
            if (timeout.get("isOptional") is not False
                    or timeout.get("valueType", {}).get("primitive", {}).get("wrapper", {}).get("typeIdentifier") != INT_TYPE
                    or len(metadata) != 2 * len(WAIT_SECONDS) or limits != WAIT_SECONDS):
                raise ValueError(name + " requires a whole number of seconds from 1 to 25")
        if "folder" in fields:
            folder = fields["folder"]
            if (folder.get("isOptional") is not False or
                    folder.get("valueType", {}).get("intents", {}).get("wrapper", {}).get("typeIdentifier") != FILE_TYPE):
                raise ValueError(name + " requires an IntentFile")
            metadata = folder.get("typeSpecificMetadata", [])
            types = [value for key, value in zip(metadata[::2], metadata[1::2])
                     if key == "LNValueTypeMetadataKeyFileSupportedTypes"]
            if types != [{"array": {"elements": [{"string": {"wrapper": "public.folder"}}]}}]:
                raise ValueError(name + " must restrict selection to public.folder")


def metadata_bytes(path):
    path = Path(path)
    if path.is_symlink() or not path.is_file():
        raise ValueError("Missing or non-regular App Intents input: " + path.name)
    with path.open("rb") as stream:
        data = stream.read(MAX_METADATA_BYTES + 1)
    if len(data) > MAX_METADATA_BYTES:
        raise ValueError("App Intents input exceeds 1 MiB: " + path.name)
    return data


def validate_metadata(path, siri_preview=False):
    data = json.loads(metadata_bytes(path))
    actions = data.get("actions", {})
    # Exact match: an unlisted action would otherwise skip the foreground check below.
    if set(actions) != INTENTS:
        raise ValueError("Siri metadata actions must match the AkiTTY allowlist "
                         f"(expected {len(INTENTS)}, found {len(actions)})")
    shortcuts = data.get("autoShortcuts", [])
    if len(shortcuts) != len(SHORTCUTS) or {item.get("actionIdentifier") for item in shortcuts} != SHORTCUTS:
        raise ValueError("Siri metadata is missing default App Shortcuts")
    for item in shortcuts:
        phrases = item.get("phraseTemplates", [])
        if not phrases or any("${applicationName}" not in phrase.get("key", "") for phrase in phrases):
            raise ValueError("Each Siri phrase must include the application name")
        name = item["actionIdentifier"]
        if sorted(phrase["key"] for phrase in phrases) != sorted(DEFAULT_PHRASES[name]):
            raise ValueError(name + " has unexpected default phrases")
    entities = data.get("entities", {})
    if set(entities) != ENTITIES or set(data.get("queries", {})) != {name + "Query" for name in ENTITIES}:
        raise ValueError("Siri entities and queries must match the AkiTTY allowlist")
    for entity in ENTITIES:
        query = entity + "Query"
        details = data["queries"][query]
        if (details.get("identifier") != query or details.get("queryType") != query
                or details.get("entityType") != entity or details.get("defaultQueryForEntity") is not True
                or entities[entity].get("fullyQualifiedTypeName") != "AkittyKit." + entity
                or details.get("resultValueType", {}).get("entity", {}).get("wrapper", {}).get("typeName") != entity
                or details.get("fullyQualifiedIdentifier") != "AkittyKit." + query
                or entities[entity].get("defaultQueryIdentifier") != "AkittyKit." + query):
            raise ValueError("Siri metadata is missing terminal entities or their queries")
    properties = entities["TerminalEntity"].get("properties", [])
    if len(properties) != 7 or {field.get("identifier") for field in properties} != {
        "name", "paneLocation", "reportedStatus", "inputOwnership", "shellReadiness", *ENUM_PROPERTIES,
    }:
        raise ValueError("Unexpected TerminalEntity properties")
    enums = data.get("enums", [])
    if (len(enums) != len(ENUMS) or any(
            ENUMS.get(item.get("identifier")) != [case.get("identifier") for case in item.get("cases", [])]
            or item.get("fullyQualifiedTypeName") != "AkittyKit." + item["identifier"] for item in enums)
            or {item["identifier"] for item in enums} != set(ENUMS)):
        raise ValueError("Siri enumerations and their cases must match the AkiTTY allowlist")
    properties = entities["WorkspacePaneEntity"].get("properties", [])
    if len(properties) != 3 or {field.get("identifier") for field in properties} != {"name", "connection", "state"}:
        raise ValueError("Workspace shortcuts must expose only the name, connection kind and observed state")
    for name, entity in entities.items():
        for field in entity["properties"]:
            kind = ENUM_PROPERTIES.get(field.get("identifier")) if name == "TerminalEntity" else None
            if kind:
                if (field.get("isOptional") is not False
                        or field.get("valueType", {}).get("linkEnumeration", {}).get("wrapper", {}).get("identifier") != kind):
                    raise ValueError("TerminalEntity " + field["identifier"] + " must be a required " + kind)
            elif (field.get("isOptional") is not False
                    or field.get("valueType", {}).get("primitive", {}).get("wrapper", {}).get("typeIdentifier") != STRING_TYPE):
                raise ValueError("App Intents entity properties must be required text")
    # Every action that opens a window or needs approval must foreground before it runs; only the
    # status, wait and reclaim allowlist runs in the background.
    for name in sorted(BACKGROUND_INTENTS):
        if actions[name].get("supportedModes") != BACKGROUND:
            raise ValueError(name + " must run in the background")
    if any(actions[name].get("supportedModes") != FOREGROUND_IMMEDIATE for name in INTENTS - BACKGROUND_INTENTS):
        raise ValueError("Terminal actions must run in the foreground")
    for name, action in actions.items():
        if (action.get("identifier") != name or action.get("fullyQualifiedTypeName") != "AkittyKit." + name
                or ("mangledTypeNameV2" in action and action["mangledTypeNameV2"] != action.get("mangledTypeName"))):
            raise ValueError(name + " must preserve its App Intents identity")
        if (action.get("authenticationPolicy") != LOCAL_DEVICE_AUTHENTICATION
                or action.get("isAuthPolExplicit") is not True or action.get("isDiscoverable") is not True):
            raise ValueError(name + " must be discoverable and require local device authentication")
        # One tool is enough to take every App Shortcut phrase away from Siri.
        if action.get("systemProtocols", []) != ([TOOL_PROTOCOL] if siri_preview and name in TOOL_INTENTS else []):
            raise ValueError(name + " has the wrong Siri tool registration for this build")
    if actions["AttachWorkspaceIntent"].get("parameters"):
        raise ValueError("AttachWorkspaceIntent must require the interactive workspace picker")
    validate_parameters(actions)
    # Check the composition users build in Shortcuts. A string output would
    # still train phrases, but could not be passed to the typed next action.
    for name in INTENTS - VALUE_ACTIONS:
        if actions[name].get("outputType") is not None:
            raise ValueError(name + " must not export a value")
    for name in VALUE_ACTIONS:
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
    types = [("Akitty.AkittyShortcuts", data.get("autoShortcutProviderMangledName"))]
    for category in ["actions", "entities", "queries"]:
        types.extend(("AkittyKit." + name, item.get("mangledTypeName")) for name, item in data[category].items())
    types.extend(("AkittyKit." + item["identifier"], item.get("mangledTypeName")) for item in data["enums"])
    # Swift type context descriptors use the Mn suffix.
    for qualified, name in types:
        if not name or "_$s" + name + "Mn" not in symbols:
            raise ValueError(f"Missing linked App Intents type descriptor for {qualified}")
    return types


def validate_conformances(data, descriptors, siri_preview=False):
    # A linked type alone cannot serve a system request. Check the conformance
    # descriptors too, including the two ways Shortcuts can query each entity.
    def require(module, name, protocol):
        signature = f"{module}.{name} : AppIntents.{protocol} in {module}"
        if "protocol conformance descriptor for " + signature not in descriptors:
            raise ValueError("Missing linked Swift conformance for " + signature)

    require("Akitty", "AkittyShortcuts", "AppShortcutsProvider")
    for name in data["actions"]:
        require("AkittyKit", name, "AppIntent")
        if siri_preview and name in TOOL_INTENTS:
            require("AkittyKit", name, "ToolIntent")
    if not siri_preview and any(" : AppIntents.ToolIntent in " in item for item in descriptors):
        raise ValueError("Siri tools are only allowed in a preview build")
    for item in data["enums"]:
        require("AkittyKit", item["identifier"], "AppEnum")
    for name in data["entities"]:
        require("AkittyKit", name, "AppEntity")
    for name in data["queries"]:
        require("AkittyKit", name, "EntityStringQuery")
        require("AkittyKit", name, "EnumerableEntityQuery")


def validate_executable(data, binary, siri_preview=False):
    symbols = set(tool_output("xcrun", "nm", "-j", str(binary)).splitlines())
    types = validate_linked_types(data, symbols)
    # A pair of swapped action bindings still has every required descriptor
    # and conformance. Match the decoded type to each metadata key in order.
    inputs = ["_$s" + name + "Mn" for _, name in types]
    inputs.extend(symbol for symbol in symbols if "AppIntents" in symbol and symbol.endswith("Mc"))
    decoded = subprocess.check_output(["xcrun", "swift-demangle", "--compact"],
                                      text=True, input="\n".join(inputs) + "\n").splitlines()
    for index, (qualified, _) in enumerate(types):
        if index >= len(decoded) or decoded[index] != "nominal type descriptor for " + qualified:
            raise ValueError("Unexpected linked Swift type for " + qualified)
    validate_conformances(data, set(decoded[len(types):]), siri_preview)


def tool_output(*args):
    return subprocess.check_output(args, text=True).strip()


def validate_vocabulary(text):
    expected = {
        "+applicationName": ("expansion", "- AkiTTY"),
        "TerminalEntity": ("parameter", "- AkiTTY Terminal"),
        "+prefix": ("expansion", "$ref: ssu://Resources/prefix/en.yaml"),
        "+standardAppShortcutNegatives": ("expansion", "$ref: ssu://Resources/standardAppShortcutNegatives/en.yaml"),
    }
    for entry in re.split(r"(?m)^- name: ", text):
        if not entry.strip():
            continue
        name, *fields = [line.strip() for line in entry.splitlines() if line.strip()]
        if name not in expected:
            raise ValueError("Unexpected or duplicate Siri vocabulary entry")
        kind, value = expected.pop(name)
        # Xcode spells the synonyms key "synomyms" in the current SSU output.
        if (len(fields) != 5 or fields[:3] != ["type: ssu/" + kind, "definitions:", "- locale: en"]
                or fields[3] not in ("synomyms:", "synonyms:") or fields[4] != value):
            raise ValueError("Incorrect Siri vocabulary for " + name)
    if expected:
        raise ValueError("Missing Siri vocabulary entries")


def validate_training(data, path):
    # Check the SSU v1 format emitted by the supported Xcode. A file-wide
    # substring check would accept two actions with their phrases swapped.
    body, separator, variables = metadata_bytes(path).decode("utf-8").partition("\nvariables:\n")
    header, *entries = re.split(r"(?m)^ +- metadata:$", body)
    if not separator or [line.strip() for line in header.splitlines()] != [
            "apiVersion: ssu/v1", "nlu:", "shortcuts:", "bundleIdentifier: " + BUNDLE_ID, "intents:"]:
        raise ValueError("Unexpected Siri training format or bundle identifier")
    expected = {item["actionIdentifier"]: item["phraseTemplates"] for item in data["autoShortcuts"]}
    negative = False
    corpus = ["corpuses:", "training:", "- locale: en", "utterances:"]
    for entry in entries:
        lines = [line.strip() for line in entry.splitlines() if line.strip()]
        if lines and lines[0] == "name: +negative":
            if negative or lines[1:] != corpus + ["- '{${+prefix} }${+standardAppShortcutNegatives}'"]:
                raise ValueError("Unexpected Siri negative training")
            negative = True
            continue
        name = re.fullmatch(r"name: (\w+)_\d+", lines[0]) if lines else None
        if not name or name[1] not in expected:
            raise ValueError("Unexpected or duplicate Siri training action")
        action = name[1]
        title = data["actions"][action]["title"]["key"]
        phrases = ["- '{${+prefix} }" + item["key"].replace("${applicationName}", "${+applicationName}") + "'"
                   for item in expected.pop(action)]
        if (lines[1:6] != ["title: " + title, *corpus]
                or sorted(lines[6:]) != sorted(phrases)):
            raise ValueError(action + " has incorrect English spoken phrases or title")
    if expected:
        raise ValueError("Siri training is missing actions: " + ", ".join(sorted(expected)))
    if not negative:
        raise ValueError("Missing Siri negative training")
    validate_vocabulary(variables)


def compare_actions(packaged, fixture):
    """Compare two independently validated extractions before testing the packaged bytes."""
    shipped, extracted = metadata_bytes(packaged), metadata_bytes(fixture)
    if shipped == extracted:
        return

    def compact(value):
        return json.dumps(value, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()

    # Xcode 27.2 emits all six orders of these three command input types.
    # Require the exact records, including their cardinality and JSON types.
    text = {"primitive": {"wrapper": {"typeIdentifier": 0}}}
    other = {"primitive": {"wrapper": {"typeIdentifier": 2}}}
    array = {"array": {"wrapper": {"capabilities": 3, "memberValueType": other}}}
    expected = [{"kindValue": 0, "valueType": value} for value in (text, other, array)]

    def ordered(raw):
        data = json.loads(raw)
        # A lossless round trip rules out duplicate keys and changes in the
        # encoding. Preserve every other byte, including all other array orders.
        if compact(data) != raw:
            raise ValueError("unrecognized action encoding")
        if data["generator"] != {"name": "xcode-tools", "version": "27B52"}:
            raise ValueError("input order may differ only for Xcode build 27B52")
        if type(data["version"]) is not int or data["version"] != 1:
            raise ValueError("unexpected action format version")
        command = data["actions"]["RequestCommandIntent"]["parameters"][1]
        if command["name"] != "command":
            raise ValueError("unexpected command parameter position")
        types = command["resolvableInputTypes"]
        if (not isinstance(types, list) or len(types) != len(expected)
                or sorted(map(compact, types)) != sorted(map(compact, expected))):
            raise ValueError("unexpected command input types")
        command["resolvableInputTypes"] = expected
        return compact(data)

    try:
        if ordered(shipped) != ordered(extracted):
            raise ValueError("other action metadata differs")
    except (ValueError, KeyError, TypeError, IndexError, RecursionError) as error:
        raise ValueError(f"Optimized App Intents differ from the package: {error}") from error
    print("Only the Xcode 27.2 command input type order differs. Testing the packaged order.", file=sys.stderr)


def validate_version(path, generator, binary):
    version = json.loads(metadata_bytes(path))
    # Only the observed Xcode 27.2 header may omit platformFamily.
    legacy = {"toolsVersion": "27B52", "version": "3.0"}
    if (not isinstance(version, dict)
            or (version != legacy and version.get("platformFamily") != "macOS")
            or not isinstance(version.get("version"), str) or not version["version"].strip()):
        raise ValueError("Expected versioned macOS App Intents metadata")

    # An explicit platform does not establish that the files were built together.
    tools = version.get("toolsVersion")
    if (not isinstance(tools, str) or not tools.strip() or not isinstance(generator, dict)
            or generator.get("name") != "xcode-tools" or generator.get("version") != tools):
        raise ValueError("App Intents generator does not match toolsVersion in version.json")
    build = tool_output("xcrun", "vtool", "-show-build", str(binary))
    platforms = [fields for line in build.splitlines() if (fields := line.split()) and fields[0] == "platform"]
    if platforms != [["platform", "MACOS"]]:
        raise ValueError("Expected a single macOS platform in the App Intents executable")
    if tools == "27B52":
        print("Verified macOS target for Xcode 27.2 App Intents using the linked executable.", file=sys.stderr)


def validate_action_files(folder, binary, siri_preview=False):
    data = validate_metadata(folder / "extract.actionsdata", siri_preview)
    validate_version(folder / "version.json", data.get("generator"), binary)
    return data


def validate_skills(path):
    """Check that Apple's compiler kept both skills and the text that was reviewed in this checkout."""
    checker = runpy.run_path(str(Path(__file__).with_name("check-siri-skills.py")))
    compiled = plistlib.loads(metadata_bytes(path))
    skills = compiled.get("SKILLS") if isinstance(compiled, dict) else None
    if not isinstance(skills, dict) or set(skills) != SKILLS:
        raise ValueError("Compiled Siri skills must match the AkiTTY allowlist")
    for name, skill in skills.items():
        source = SKILLS_BUNDLE / "Skills" / name / "SKILL.md"
        description = checker["validate_skill"](source)["description"]
        body = source.read_text(encoding="utf-8").split("---\n", 2)[2]
        if (not isinstance(skill, dict) or set(skill) != {"content", "description"} or skill.get("description") != description
                or not isinstance(skill.get("content"), str) or skill["content"].strip() != body.strip()):
            raise ValueError("Compiled Siri skill differs from its source: " + name)


def validate_no_skills(folder):
    if os.path.lexists(folder / "Skills.skillsc"):
        raise ValueError("Siri app skills are only allowed in a preview build")


def compile_skills(folder):
    checker = Path(__file__).with_name("check-siri-skills.py")
    subprocess.run([sys.executable, str(checker), "--bundle", str(SKILLS_BUNDLE)], check=True)
    subprocess.run(["xcrun", "appintentsskillsprocessor", "--skillsbundle", str(SKILLS_BUNDLE), "--output", str(folder),
                    "--metadata-file", str(folder / "extract.actionsdata")], check=True)
    validate_skills(folder / "Skills.skillsc")


def validate_bundle(app):
    """Recheck a finished bundle without rebuilding, launching or registering it. Preview builds always fail."""
    contents = app / "Contents"
    info = plistlib.loads(metadata_bytes(contents / "Info.plist"))
    for key, value in [("CFBundleIdentifier", BUNDLE_ID), ("CFBundleExecutable", "Akitty"),
                       ("CFBundleDisplayName", "AkiTTY"), ("CFBundleDevelopmentRegion", "en")]:
        if info.get(key) != value:
            raise ValueError("Unexpected App Intents bundle field: " + key)
    folder = contents / "Resources/Metadata.appintents"
    binary = contents / "MacOS/Akitty"
    data = validate_action_files(folder, binary)
    validate_training(data, folder / "root.ssu.yaml")
    validate_no_skills(folder)
    validate_executable(data, binary)
    return data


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
        raise ValueError("Missing Swift intent constants. Build with Xcode 27.3+ and the Swift build engine before packaging.")
    # Prefer the complete whole-module file on an exact timestamp tie.
    return max(groups, key=lambda files: (max(p.stat().st_mtime_ns for p in files), files[0].name == primary))


def module_sources(directory):
    return sorted(
        path for path in directory.rglob("*.swift")
        if path.is_file() and path.relative_to(directory).parts[0] != "Resources"
    )


def extract(build_dir, configuration, resources, binary, siri_preview=False):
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
    deployment = "27.3"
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
        data = validate_action_files(outputs[-1].parent, binary, siri_preview)
        validate_executable(data, binary, siri_preview)
        # Train/validate Siri phrases against the real bundle identity, just as
        # Xcode does for an app target. Failure must stop packaging before signing.
        subprocess.run([
            "xcrun", "appintentsnltrainingprocessor", "--extracted-metadata-path", str(resources / "Metadata.appintents"),
            "--infoplist-path", str(resources.parent / "Info.plist"), "--bundle-id", BUNDLE_ID,
            "--product-path", str(resources), "--temp-dir-path", str(work / "training"),
        ], check=True)
        validate_training(data, resources / "Metadata.appintents/root.ssu.yaml")
        if siri_preview:
            compile_skills(resources / "Metadata.appintents")
        else:
            validate_no_skills(resources / "Metadata.appintents")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-bundle", type=Path, help="Check an existing Akitty.app against this checkout")
    parser.add_argument("--build-dir", type=Path)
    parser.add_argument("--configuration", choices=["debug", "release"])
    parser.add_argument("--resources", type=Path)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--siri-preview", action="store_true",
                        help="Require the Siri tools and app skills of a debug build made with AKITTY_SIRI_PREVIEW=1")
    args = parser.parse_args()
    inputs = (args.build_dir, args.configuration, args.resources, args.binary)
    if args.siri_preview and args.configuration != "debug":
        parser.error("--siri-preview is only for debug builds")
    if args.check_bundle:
        if any(inputs):
            parser.error("--check-bundle cannot be combined with build options")
        try:
            result = validate_bundle(args.check_bundle)
        except (OSError, ValueError, KeyError, TypeError, AttributeError,
                plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
            parser.error(f"App Intents check failed for this checkout: {error}")
        defaults = result["autoShortcuts"]
        count = sum(len(item["phraseTemplates"]) for item in defaults)
        print(f'Validated {len(result["actions"])} App Intents, {len(result["queries"])} entity queries, '
              f'{len(defaults)} default shortcuts and {count} English phrases.')
    elif not all(inputs):
        parser.error("Supply --check-bundle or all four build options")
    else:
        extract(*inputs, siri_preview=args.siri_preview)
