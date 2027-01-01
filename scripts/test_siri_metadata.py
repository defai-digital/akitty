import copy
import importlib.util
import itertools
from pathlib import Path
import tempfile
import json
import os
import plistlib
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("siri_metadata", Path(__file__).with_name("build-siri-metadata.py"))
metadata = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metadata)


class SiriMetadataTests(unittest.TestCase):
    def fixture(self, siri_preview=False):
        actions = {name: {
            "identifier": name, "fullyQualifiedTypeName": "AkittyKit." + name,
            "title": {"key": "Title for " + name},
            "supportedModes": metadata.BACKGROUND if name in metadata.BACKGROUND_INTENTS else metadata.FOREGROUND_IMMEDIATE,
            "authenticationPolicy": 2, "isAuthPolExplicit": True, "isDiscoverable": True, "mangledTypeName": name,
            "systemProtocols": [metadata.TOOL_PROTOCOL] if siri_preview and name in metadata.TOOL_INTENTS else [],
        } for name in metadata.INTENTS}
        for name, action in actions.items():
            workspace = name in metadata.WORKSPACE_ACTIONS
            entity = {"entity": {"wrapper": {"typeName": "WorkspacePaneEntity" if workspace else "TerminalEntity"}}}
            if name in {"RequestCommandIntent", "FocusTerminalIntent", "GetTerminalStatusIntent",
                        "NewTerminalTabIntent", "SplitTerminalPaneIntent", "FocusWorkspacePaneIntent",
                        "GetWorkspacePaneStatusIntent", *metadata.AUTOMATION_ACTIONS}:
                action["parameters"] = [{
                    "name": "pane" if workspace else "terminal",
                    "isOptional": name in {"NewTerminalTabIntent", "SplitTerminalPaneIntent"},
                    "valueType": copy.deepcopy(entity),
                }]
            if name.startswith("List") or name == "AttachWorkspaceIntent":
                action["outputType"] = {"array": {"wrapper": {"memberValueType": entity}}}
            elif name.startswith(("Get", "New", "Open", "Split", "Reclaim", "Wait")):
                action["outputType"] = entity
        entities = {name: {"defaultQueryIdentifier": "AkittyKit." + name + "Query", "mangledTypeName": name,
                           "fullyQualifiedTypeName": "AkittyKit." + name} for name in metadata.ENTITIES}
        actions["RequestCommandIntent"]["parameters"].append({
            "name": "command", "isOptional": False, "valueType": {"primitive": {"wrapper": {"typeIdentifier": 0}}},
        })
        actions["WaitForTerminalIdleIntent"]["parameters"].append({
            "name": "timeout", "isOptional": False, "valueType": {"primitive": {"wrapper": {"typeIdentifier": 2}}},
            "typeSpecificMetadata": [item for pair in metadata.WAIT_SECONDS.items() for item in pair],
        })
        actions["OpenFolderInTerminalIntent"]["parameters"] = [{
            "name": "folder", "isOptional": False, "valueType": {"intents": {"wrapper": {"typeIdentifier": 12}}},
            "typeSpecificMetadata": ["LNValueTypeMetadataKeyFileSupportedTypes",
                                     {"array": {"elements": [{"string": {"wrapper": "public.folder"}}]}}],
        }]
        def field(key):
            return {"identifier": key, "isOptional": False, "valueType": {"primitive": {"wrapper": {"typeIdentifier": 0}}}}

        entities["TerminalEntity"]["properties"] = [
            field(key) for key in ["name", "paneLocation", "reportedStatus", "inputOwnership", "shellReadiness"]
        ] + [{"identifier": key, "isOptional": False, "valueType": {"linkEnumeration": {"wrapper": {"identifier": kind}}}}
             for key, kind in metadata.ENUM_PROPERTIES.items()]
        entities["WorkspacePaneEntity"]["properties"] = [field(key) for key in ["name", "connection", "state"]]
        return {
            "actions": actions,
            "autoShortcutProviderMangledName": "Provider",
            "autoShortcuts": [{"actionIdentifier": name, "phraseTemplates": [{"key": item} for item in phrases]}
                              for name, phrases in metadata.DEFAULT_PHRASES.items()],
            "entities": entities,
            "enums": [{"identifier": name, "fullyQualifiedTypeName": "AkittyKit." + name, "mangledTypeName": name,
                       "cases": [{"identifier": case} for case in cases]} for name, cases in metadata.ENUMS.items()],
            "queries": {name + "Query": {
                "entityType": name, "mangledTypeName": name + "Query", "defaultQueryForEntity": True,
                "identifier": name + "Query", "queryType": name + "Query",
                "fullyQualifiedIdentifier": "AkittyKit." + name + "Query",
                "resultValueType": {"entity": {"wrapper": {"typeName": name}}},
            } for name in metadata.ENTITIES},
        }

    @staticmethod
    def compiled_skills(change=lambda skills: None):
        skills = {}
        for name in metadata.SKILLS:
            _, header, body = (metadata.SKILLS_BUNDLE / "Skills" / name / "SKILL.md").read_text().split("---\n", 2)
            skills[name] = {"description": header.partition("description: ")[2].strip(), "content": body}
        change(skills)
        return plistlib.dumps({"_HEADER": b"SLKS", "SKILLS": skills}, fmt=plistlib.FMT_BINARY)

    def validate(self, value, siri_preview=False):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "extract.actionsdata"
            path.write_text(json.dumps(value))
            return metadata.validate_metadata(path, siri_preview)

    def test_actions_without_library_shortcuts_fail_packaging(self):
        data = self.fixture()
        self.validate(data)
        data["autoShortcuts"] = []
        with self.assertRaisesRegex(ValueError, "default App Shortcuts"):
            self.validate(data)

    def test_missing_actions_entities_and_foreground_fail_packaging(self):
        original = self.fixture()
        for field in ["actions", "entities"]:
            data = copy.deepcopy(original); data[field] = {}
            with self.assertRaises(ValueError):
                self.validate(data)
        for modes in [None, 0, 1, 3, 4, 8]:
            with self.subTest(supportedModes=modes):
                data = copy.deepcopy(original)
                data["actions"]["RequestCommandIntent"] = {"supportedModes": modes, "openAppWhenRun": True}
                with self.assertRaisesRegex(ValueError, "foreground"):
                    self.validate(data)

    def test_only_allowlisted_actions_may_run_in_the_background(self):
        self.assertEqual(len(metadata.SHORTCUTS), 10)
        self.assertEqual(len(metadata.INTENTS), 16)
        self.assertEqual(metadata.BACKGROUND_INTENTS, {
            "ListTerminalsIntent", "GetTerminalStatusIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent",
            "ReclaimTerminalControlIntent", "WaitForTerminalIdleIntent",
        })
        self.validate(self.fixture())
        data = self.fixture(); data["actions"]["ListTerminalsIntent"]["supportedModes"] = metadata.FOREGROUND_IMMEDIATE
        with self.assertRaisesRegex(ValueError, "background"):
            self.validate(data)
        for name in ["RequestCommandIntent", "OpenFolderInTerminalIntent", "SplitTerminalPaneIntent", "AttachWorkspaceIntent"]:
            with self.subTest(action=name):
                data = self.fixture(); data["actions"][name]["supportedModes"] = metadata.BACKGROUND
                with self.assertRaisesRegex(ValueError, "foreground"):
                    self.validate(data)

    def test_workspace_queries_targets_and_device_authentication_are_required(self):
        for field, value in [("authenticationPolicy", 0), ("isDiscoverable", False), ("isAuthPolExplicit", False)]:
            data = self.fixture()
            data["actions"]["ListWorkspacePanesIntent"][field] = value
            with self.assertRaisesRegex(ValueError, "device authentication"):
                self.validate(data)
        data = self.fixture()
        del data["queries"]["WorkspacePaneEntityQuery"]
        with self.assertRaisesRegex(ValueError, "queries"):
            self.validate(data)
        data = self.fixture()
        parameter = data["actions"]["RequestCommandIntent"]["parameters"][0]
        parameter["valueType"]["entity"]["wrapper"]["typeName"] = "WorkspacePaneEntity"
        with self.assertRaisesRegex(ValueError, "wrong TerminalEntity"):
            self.validate(data)
        data = self.fixture()
        data["actions"]["FocusWorkspacePaneIntent"]["parameters"][0]["isOptional"] = True
        with self.assertRaisesRegex(ValueError, "wrong WorkspacePaneEntity"):
            self.validate(data)

    def test_attach_shortcut_cannot_accept_a_supplied_host_or_decision(self):
        for name in ["host", "workspace", "allowRequests"]:
            data = self.fixture()
            data["actions"]["AttachWorkspaceIntent"]["parameters"] = [{"name": name, "isOptional": True}]
            with self.assertRaisesRegex(ValueError, "interactive workspace picker"):
                self.validate(data)

    def test_shortcut_chains_require_typed_references_and_limited_properties(self):
        for name in ["AttachWorkspaceIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent", "ListTerminalsIntent", "NewTerminalIntent"]:
            with self.subTest(action=name):
                data = self.fixture()
                del data["actions"][name]["outputType"]
                with self.assertRaisesRegex(ValueError, "must return"):
                    self.validate(data)
        data = self.fixture()
        data["entities"]["WorkspacePaneEntity"]["properties"].append({"identifier": "host"})
        with self.assertRaisesRegex(ValueError, "only the name"):
            self.validate(data)
        data = self.fixture()
        data["queries"]["WorkspacePaneEntityQuery"]["entityType"] = "TerminalEntity"
        with self.assertRaisesRegex(ValueError, "queries"):
            self.validate(data)

    def test_shortcuts_keep_their_action_entity_and_query_identities(self):
        for group, key, field, value in [
            ("actions", "FocusWorkspacePaneIntent", "identifier", "FocusTerminalIntent"),
            ("actions", "FocusTerminalIntent", "fullyQualifiedTypeName", "Other.FocusTerminalIntent"),
            ("actions", "NewTerminalIntent", "mangledTypeNameV2", "NewTerminalTabIntent"),
            ("actions", "ListTerminalsIntent", "mangledTypeNameV2", None),
            ("entities", "WorkspacePaneEntity", "fullyQualifiedTypeName", "AkittyKit.TerminalEntity"),
            ("queries", "TerminalEntityQuery", "identifier", "WrongQuery"),
            ("queries", "WorkspacePaneEntityQuery", "queryType", "TerminalEntityQuery"),
        ]:
            data = self.fixture()
            data[group][key][field] = value
            with self.subTest(key=key, field=field), self.assertRaisesRegex(ValueError, "identity|queries"):
                self.validate(data)

    def test_linked_actions_cannot_trade_swift_types_even_when_both_are_present(self):
        data = self.fixture()
        types = {"Provider": "Akitty.AkittyShortcuts"}
        types.update({name: "AkittyKit." + name for group in ["actions", "entities", "queries"] for name in data[group]})
        types.update({name: "AkittyKit." + name for name in metadata.ENUMS})
        symbols = {"_$s" + name + "Mn": "nominal type descriptor for " + qualified for name, qualified in types.items()}
        symbols.update({f"_$sAppIntents{index}Mc": value for index, value in enumerate(self.conformances(data))})

        def demangle(*args, **kwargs):
            return "\n".join(symbols[symbol] for symbol in kwargs["input"].splitlines() if symbol)

        with mock.patch.object(metadata, "tool_output", return_value="\n".join(symbols)) as nm, \
                mock.patch.object(metadata.subprocess, "check_output", side_effect=demangle) as decode:
            metadata.validate_executable(data, "Akitty")
            for field in ["autoShortcutProviderMangledName", "action"]:
                changed = copy.deepcopy(data)
                if field == "action":
                    changed["actions"]["FocusTerminalIntent"]["mangledTypeName"] = "FocusWorkspacePaneIntent"
                    changed["actions"]["FocusWorkspacePaneIntent"]["mangledTypeName"] = "FocusTerminalIntent"
                else:
                    changed[field] = "FocusTerminalIntent"
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, "linked Swift type"):
                    metadata.validate_executable(changed, "Akitty")
            nm.return_value = "\n".join(key for key in symbols if key != "_$sAppIntents0Mc")
            with self.assertRaisesRegex(ValueError, "Missing linked Swift conformance"):
                metadata.validate_executable(data, "Akitty")
            decode.side_effect = lambda *args, **kwargs: symbols["_$sProviderMn"]
            with self.assertRaisesRegex(ValueError, "linked Swift type"):
                metadata.validate_executable(data, "Akitty")

    def test_shortcuts_metadata_alone_cannot_stand_in_for_linked_implementations(self):
        data = self.fixture()
        symbols = {"_$sProviderMn"}
        for category in ["actions", "entities", "queries"]:
            symbols.update("_$s" + item["mangledTypeName"] + "Mn" for item in data[category].values())
        symbols.update("_$s" + item["mangledTypeName"] + "Mn" for item in data["enums"])
        metadata.validate_linked_types(data, symbols)
        for missing in ["Provider", "ListWorkspacePanesIntent", "TerminalEntity", "WorkspacePaneEntityQuery", "TerminalReadiness"]:
            with self.subTest(missing=missing):
                with self.assertRaisesRegex(ValueError, "Missing linked"):
                    metadata.validate_linked_types(data, symbols - {"_$s" + missing + "Mn"})

    def test_unlisted_action_fails_packaging_even_without_a_shortcut(self):
        data = self.fixture(); data["actions"]["UnlistedIntent"] = {"supportedModes": metadata.BACKGROUND}
        with self.assertRaisesRegex(ValueError, "allowlist"):
            self.validate(data)

    @staticmethod
    def conformances(data, siri_preview=False):
        descriptors = {"protocol conformance descriptor for Akitty.AkittyShortcuts : AppIntents.AppShortcutsProvider in Akitty"}
        for category, protocol in [("actions", "AppIntent"), ("entities", "AppEntity"),
                                   ("queries", "EntityStringQuery"), ("queries", "EnumerableEntityQuery")]:
            for name in data[category]:
                descriptors.add(f"protocol conformance descriptor for AkittyKit.{name} : AppIntents.{protocol} in AkittyKit")
        names = [(name, "AppEnum") for name in metadata.ENUMS]
        if siri_preview:
            names += [(name, "ToolIntent") for name in metadata.TOOL_INTENTS]
        for name, protocol in names:
            descriptors.add(f"protocol conformance descriptor for AkittyKit.{name} : AppIntents.{protocol} in AkittyKit")
        return descriptors

    def test_shortcuts_require_linked_swift_protocol_conformances(self):
        for preview in (False, True):
            data = self.fixture(preview)
            descriptors = self.conformances(data, preview)
            metadata.validate_conformances(data, descriptors, preview)
            for missing in descriptors:
                with self.subTest(missing=missing, preview=preview):
                    with self.assertRaisesRegex(ValueError, "Missing linked Swift conformance"):
                        metadata.validate_conformances(data, descriptors - {missing}, preview)

    def test_no_extra_query_entity_or_ordinary_pane_property_is_exposed(self):
        for name in ["entities", "queries"]:
            with self.subTest(name=name):
                data = self.fixture()
                data[name]["Extra"] = {}
                with self.assertRaisesRegex(ValueError, "queries"):
                    self.validate(data)
        data = self.fixture()
        data["entities"]["TerminalEntity"]["properties"].append({"identifier": "command"})
        with self.assertRaisesRegex(ValueError, "TerminalEntity"):
            self.validate(data)

    def test_shortcuts_require_the_pane_location_in_the_terminal_picker(self):
        data = self.fixture()
        fields = data["entities"]["TerminalEntity"]["properties"]
        fields[:] = [field for field in fields if field["identifier"] != "paneLocation"]
        with self.assertRaisesRegex(ValueError, "TerminalEntity"):
            self.validate(data)

    def test_commands_require_text_and_open_folder_requires_a_directory(self):
        for action in ["RequestCommandIntent", "OpenFolderInTerminalIntent"]:
            for mutation in ["missing", "optional", "wrong type", "extra"]:
                with self.subTest(action=action, mutation=mutation):
                    data = self.fixture()
                    parameters = data["actions"][action]["parameters"]
                    if mutation == "missing":
                        parameters.pop()
                    elif mutation == "optional":
                        parameters[-1]["isOptional"] = True
                    elif mutation == "wrong type":
                        parameters[-1]["valueType"] = {"primitive": {"wrapper": {"typeIdentifier": 2}}}
                    else:
                        parameters.append({"name": "autoApprove"})
                    with self.assertRaisesRegex(ValueError, action):
                        self.validate(data)
        data = self.fixture()
        fields = data["actions"]["OpenFolderInTerminalIntent"]["parameters"][0]["typeSpecificMetadata"]
        fields[1]["array"]["elements"].append({"string": {"wrapper": "public.data"}})
        with self.assertRaisesRegex(ValueError, "public.folder"):
            self.validate(data)

    def test_no_parameter_or_output_can_be_added_to_an_unrelated_action(self):
        data = self.fixture()
        data["actions"]["NewTerminalIntent"]["parameters"] = [{"name": "command"}]
        with self.assertRaisesRegex(ValueError, "NewTerminalIntent"):
            self.validate(data)
        data = self.fixture()
        data["actions"]["RequestCommandIntent"]["outputType"] = {"primitive": {"wrapper": {"typeIdentifier": 0}}}
        with self.assertRaisesRegex(ValueError, "RequestCommandIntent"):
            self.validate(data)

    def test_phrase_without_application_name_fails_packaging(self):
        data = self.fixture()
        data["autoShortcuts"][0]["phraseTemplates"] = [{"key": "Run a command"}]
        with self.assertRaisesRegex(ValueError, "application name"):
            self.validate(data)

    def test_default_phrases_remain_bound_even_when_both_compiler_outputs_agree(self):
        data = self.fixture()
        shortcut = next(item for item in data["autoShortcuts"] if item["actionIdentifier"] == "NewTerminalIntent")
        self.assertEqual(len(shortcut["phraseTemplates"]), 2)
        shortcut["phraseTemplates"].pop()
        with self.assertRaisesRegex(ValueError, "unexpected default phrases"):
            self.validate(data)
        data = self.fixture()
        first, second = data["autoShortcuts"][:2]
        first["phraseTemplates"], second["phraseTemplates"] = second["phraseTemplates"], first["phraseTemplates"]
        with self.assertRaisesRegex(ValueError, "unexpected default phrases"):
            self.validate(data)

    def test_queries_resolve_to_the_expected_module_and_expose_required_text(self):
        for entity in metadata.ENTITIES:
            data = self.fixture()
            data["entities"][entity]["defaultQueryIdentifier"] = "Other." + entity + "Query"
            with self.assertRaisesRegex(ValueError, "queries"):
                self.validate(data)
            for field, value in [("fullyQualifiedIdentifier", "Other." + entity + "Query"),
                                 ("defaultQueryForEntity", False), ("resultValueType", {})]:
                data = self.fixture()
                data["queries"][entity + "Query"][field] = value
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, "queries"):
                    self.validate(data)
            for field, value in [("isOptional", True), ("valueType", {})]:
                data = self.fixture()
                data["entities"][entity]["properties"][0][field] = value
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, "required text"):
                    self.validate(data)

    def training(self, data):
        lines = ["apiVersion: ssu/v1", "nlu:", "  shortcuts:", "    bundleIdentifier: com.defai.akitty", "    intents:"]
        for index, shortcut in enumerate(data["autoShortcuts"]):
            name = shortcut["actionIdentifier"]
            lines += ["    - metadata:", f"        name: {name}_{index}", "        title: Title for " + name,
                      "      corpuses:", "        training:", "        - locale: en", "          utterances:"]
            for phrase in shortcut["phraseTemplates"]:
                lines.append("          - '{${+prefix} }" + phrase["key"].replace("${applicationName}", "${+applicationName}") + "'")
        lines += ["    - metadata:", "        name: +negative", "      corpuses:", "        training:",
                  "        - locale: en", "          utterances:", "          - '{${+prefix} }${+standardAppShortcutNegatives}'",
                  "variables:"]
        for name, value in [("+applicationName", "- AkiTTY"), ("TerminalEntity", "- AkiTTY Terminal"),
                            ("+prefix", "$ref: ssu://Resources/prefix/en.yaml"),
                            ("+standardAppShortcutNegatives", "$ref: ssu://Resources/standardAppShortcutNegatives/en.yaml")]:
            lines += ["- name: " + name, "  type: ssu/" + ("expansion" if name.startswith("+") else "parameter"),
                      "  definitions:", "  - locale: en", "    synomyms:", "    " + value]
        return "\n".join(lines) + "\n"

    def test_training_binds_whole_english_phrases_to_one_action_in_this_app(self):
        data = self.fixture()
        good = self.training(data)
        first = "Focus a terminal in"
        second = "Request a command in"
        swapped = good.replace(first, "placeholder").replace(second, first).replace("placeholder", second)
        missing = self.training({"autoShortcuts": data["autoShortcuts"][:-1]})
        duplicate = self.training({"autoShortcuts": data["autoShortcuts"] + data["autoShortcuts"][:1]})
        bad = {"missing": missing, "duplicate": duplicate, "swapped": swapped,
               "bundle": good.replace("com.defai.akitty", "com.example.other"),
               "locale": good.replace("locale: en", "locale: fr", 1),
               "title": good.replace("Title for", "Different title for", 1),
               "partial match": good.replace(first, "Ignore " + first),
               "missing training": good.replace("training:", "training: []"),
               "empty phrase": good.replace(first + " ${+applicationName}", ""),
               "truncated vocabulary": good.partition("variables:")[0] + "variables:\n",
               "wrong name": good.replace("- AkiTTY\n", "- Other\n"),
               "missing negative": good.replace("name: +negative", "name: junk"),
               "missing application variable": good.replace("- name: +applicationName", "- name: +other")}
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "root.ssu.yaml"
            path.write_text(good)
            metadata.validate_training(data, path)
            for case, contents in bad.items():
                self.assertNotEqual(contents, good)
                with self.subTest(case=case), self.assertRaises(ValueError):
                    path.write_text(contents)
                    metadata.validate_training(data, path)

    def write_bundle(self, app, data):
        contents = app / "Contents"
        folder = contents / "Resources/Metadata.appintents"
        folder.mkdir(parents=True)
        info = {"CFBundleIdentifier": "com.defai.akitty", "CFBundleDisplayName": "AkiTTY",
                "CFBundleExecutable": "Akitty", "CFBundleDevelopmentRegion": "en"}
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        version = {"platformFamily": "macOS", "toolsVersion": "27C47", "version": "3.0"}
        (folder / "version.json").write_text(json.dumps(version))
        (folder / "extract.actionsdata").write_text(json.dumps(data))
        (folder / "root.ssu.yaml").write_text(self.training(data))
        return folder, info

    def test_xcode_27_2_metadata_requires_matching_generator_and_macos_executable(self):
        data = self.fixture()
        data["generator"] = {"name": "xcode-tools", "version": "27B52"}
        legacy = {"toolsVersion": "27B52", "version": "3.0"}
        with tempfile.TemporaryDirectory() as root, mock.patch.object(metadata, "tool_output") as tool, \
                mock.patch.object(metadata, "validate_executable") as linked:
            app = Path(root) / "Akitty.app"
            folder, _ = self.write_bundle(app, data)
            version = folder / "version.json"
            version.write_text(json.dumps(legacy))
            mac = "Load command 11\n      cmd LC_BUILD_VERSION\n platform MACOS\n    minos 27.2"
            tool.return_value = mac
            self.assertEqual(metadata.validate_bundle(app), data)
            binary = app / "Contents/MacOS/Akitty"
            tool.assert_called_once_with("xcrun", "vtool", "-show-build", str(binary))
            linked.assert_called_once_with(data, binary)

            for target in ("", "platform IOS", "platform MACCATALYST", mac + "\n platform IOS", mac + "\n" + mac):
                tool.return_value = target
                with self.subTest(target=target), self.assertRaisesRegex(ValueError, "macOS"):
                    metadata.validate_bundle(app)
            tool.return_value = mac
            with mock.patch.object(metadata, "tool_output", side_effect=FileNotFoundError("vtool")):
                with self.assertRaises(FileNotFoundError):
                    metadata.validate_bundle(app)
            for fields in ({}, {"version": "3.0"}, {**legacy, "platformFamily": None},
                           {**legacy, "platformFamily": "iOS"}, {**legacy, "toolsVersion": "27C47"},
                           {**legacy, "version": "4.0"}, {**legacy, "extra": True},
                           {"platformFamily": "macOS", "version": " "}, {"platformFamily": "macOS", "version": True}):
                version.write_text(json.dumps(fields))
                with self.subTest(fields=fields), self.assertRaises(ValueError):
                    metadata.validate_bundle(app)
            version.write_text(json.dumps(legacy))
            for generator in (None, {"name": "xcode-tools", "version": "27C47"}):
                (folder / "extract.actionsdata").write_text(json.dumps({**data, "generator": generator}))
                with self.subTest(generator=generator), self.assertRaisesRegex(ValueError, "generator"):
                    metadata.validate_bundle(app)
            (folder / "extract.actionsdata").write_text(json.dumps(data))
            (folder / "root.ssu.yaml").write_text("")
            with self.assertRaisesRegex(ValueError, "training"):
                metadata.validate_bundle(app)
            linked.assert_called_once()

    def test_optimized_fixture_matches_only_observed_command_type_orders(self):
        data = self.fixture()
        data["generator"] = {"name": "xcode-tools", "version": "27B52"}
        data["version"] = 1
        data["title"] = "Café / 測試"
        text = {"primitive": {"wrapper": {"typeIdentifier": 0}}}
        other = {"primitive": {"wrapper": {"typeIdentifier": 2}}}
        array = {"array": {"wrapper": {"capabilities": 3, "memberValueType": other}}}
        alternatives = [{"kindValue": 0, "valueType": value} for value in (text, other, array)]
        params = data["actions"]["RequestCommandIntent"]["parameters"]
        params[1]["resolvableInputTypes"] = alternatives

        def encode(value):
            return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()

        with tempfile.TemporaryDirectory() as root:
            package = Path(root) / "package"
            fixture = Path(root) / "fixture"
            original = encode(data)
            package.write_bytes(original)
            for order in itertools.permutations(alternatives):
                params[1]["resolvableInputTypes"] = list(order)
                expected = encode(data)
                fixture.write_bytes(expected)
                metadata.compare_actions(package, fixture)
                self.assertEqual(package.read_bytes(), original)
                self.assertEqual(fixture.read_bytes(), expected)

            # The last permutation differs. Nothing else may change, even
            # spelling or values that compare equal in Python.
            for changed in (expected + b"\n", expected.replace(b'"command"', b'"changed"'),
                            expected.replace(b'"kindValue":0', b'"kindValue":false'),
                            expected.replace(b'27B52', b'27C47'),
                            expected.replace(b'"actions":', b'"actions":{},"actions":'),
                            expected.replace(b'"actions":', b'"actions": ')):
                self.assertNotEqual(changed, expected)
                fixture.write_bytes(changed)
                with self.subTest(change=changed[:42]), self.assertRaises(ValueError):
                    metadata.compare_actions(package, fixture)

            fixture.write_bytes(encode({**data, "autoShortcuts": data["autoShortcuts"][::-1]}))
            with self.assertRaisesRegex(ValueError, "other action metadata differs"):
                metadata.compare_actions(package, fixture)

            for raw in (original.replace(b"/", b"\\/"), original.replace("é".encode(), b"\\u00e9")):
                package.write_bytes(raw)
                fixture.write_bytes(raw.replace(encode(alternatives), encode(alternatives[::-1])))
                with self.assertRaisesRegex(ValueError, "encoding"):
                    metadata.compare_actions(package, fixture)

            for version in (2, True, "1", 1.0):
                for file, order in ((package, alternatives), (fixture, alternatives[::-1])):
                    params[1]["resolvableInputTypes"] = order
                    file.write_bytes(encode({**data, "version": version}))
                with self.subTest(version=version), self.assertRaisesRegex(ValueError, "format version"):
                    metadata.compare_actions(package, fixture)

            for invalid in (alternatives[:2], alternatives + [alternatives[0]],
                            [alternatives[0], alternatives[0], alternatives[2]],
                            [alternatives[0], alternatives[1], {"kindValue": 9}]):
                params[1]["resolvableInputTypes"] = invalid
                package.write_bytes(encode(data))
                params[1]["resolvableInputTypes"] = invalid[::-1]
                fixture.write_bytes(encode(data))
                with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                    metadata.compare_actions(package, fixture)

            for key, value in (("version", "27C47"), ("name", "other")):
                package.write_bytes(original.replace(data["generator"][key].encode(), value.encode()))
                fixture.write_bytes(package.read_bytes())
                metadata.compare_actions(package, fixture)
                fixture.write_bytes(expected.replace(data["generator"][key].encode(), value.encode()))
                with self.assertRaisesRegex(ValueError, "27B52"):
                    metadata.compare_actions(package, fixture)

            for file, order in ((package, alternatives), (fixture, alternatives[::-1])):
                params[1]["resolvableInputTypes"] = order
                params.reverse()
                file.write_bytes(encode(data))
                params.reverse()
            with self.assertRaisesRegex(ValueError, "command parameter position"):
                metadata.compare_actions(package, fixture)

    def test_platform_name_cannot_hide_mixed_app_intents_files(self):
        data = self.fixture()
        data["generator"] = {"name": "xcode-tools", "version": "27C47", "other": 1}
        version = {"platformFamily": "macOS", "version": "3.0", "toolsVersion": "27C47", "other": 2}
        with tempfile.TemporaryDirectory() as root:
            folder, _ = self.write_bundle(Path(root) / "Akitty.app", data)
            binary = Path(root) / "Akitty"
            header = folder / "version.json"
            header.write_text(json.dumps(version))
            with mock.patch.object(metadata, "tool_output", return_value="platform MACOS") as tool:
                self.assertEqual(metadata.validate_action_files(folder, binary), data)
                tool.assert_called_once_with("xcrun", "vtool", "-show-build", str(binary))
            with mock.patch.object(metadata, "tool_output", return_value="platform IOS"), \
                    self.assertRaisesRegex(ValueError, "macOS"):
                metadata.validate_action_files(folder, binary)
            header.write_text(json.dumps({"version": "3.0", "platformFamily": "macOS"}))
            with self.assertRaisesRegex(ValueError, "generator"):
                metadata.validate_action_files(folder, binary)
            for tools in ("27B52", "", None, True):
                header.write_text(json.dumps({**version, "toolsVersion": tools}))
                with self.subTest(tools=tools), self.assertRaisesRegex(ValueError, "generator"):
                    metadata.validate_action_files(folder, binary)
            header.write_text(json.dumps(version))
            for generator in (None, {"name": "other", "version": "27C47"}, {"name": "xcode-tools", "version": "27B52"}):
                (folder / "extract.actionsdata").write_text(json.dumps({**data, "generator": generator}))
                with self.subTest(generator=generator), self.assertRaisesRegex(ValueError, "generator"):
                    metadata.validate_action_files(folder, binary)
            data["generator"] = {"name": "xcode-tools", "version": "27B52"}
            (folder / "extract.actionsdata").write_text(json.dumps(data))
            header.write_text(json.dumps({**version, "toolsVersion": "27B52"}))
            with mock.patch.object(metadata, "tool_output", return_value="platform IOS"), \
                    self.assertRaisesRegex(ValueError, "macOS"):
                metadata.validate_action_files(folder, binary)

    def test_finished_app_checks_the_packaged_files_and_linked_executable(self):
        data = self.fixture()
        data["generator"] = {"name": "xcode-tools", "version": "27C47"}
        with tempfile.TemporaryDirectory() as root, mock.patch.object(metadata, "validate_executable") as check, \
                mock.patch.object(metadata, "tool_output", return_value="platform MACOS"):
            app = Path(root) / "Akitty.app"
            contents = app / "Contents"
            folder, info = self.write_bundle(app, data)
            self.assertEqual(metadata.validate_bundle(app), data)
            check.assert_called_once_with(data, contents / "MacOS/Akitty")
            for file in list(folder.iterdir()):
                with self.subTest(file=file.name):
                    saved = file.read_bytes()
                    file.unlink()
                    with self.assertRaisesRegex(ValueError, "Missing or non-regular"):
                        metadata.validate_bundle(app)
                    file.write_bytes(b" " * (metadata.MAX_METADATA_BYTES + 1))
                    with self.assertRaisesRegex(ValueError, "exceeds 1 MiB"):
                        metadata.validate_bundle(app)
                    file.write_bytes(saved)
            (folder / "version.json").write_text(json.dumps({"platformFamily": "iOS", "version": "3.0"}))
            with self.assertRaisesRegex(ValueError, "macOS"):
                metadata.validate_bundle(app)
            for key in info:
                (contents / "Info.plist").write_bytes(plistlib.dumps({**info, key: "changed"}))
                with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                    metadata.validate_bundle(app)

    def test_debug_and_whole_module_release_constants(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            for module, anchor in [("AkittyKit", "SiriIntents"), ("Akitty", "AkittyShortcuts")]:
                objects = root / (module + ".build/Objects-normal/arm64")
                objects.mkdir(parents=True)
                per_file = objects / (anchor + ".swiftconstvalues")
                primary = objects / (module + "-primary.swiftconstvalues")
                per_file.write_text("[]")
                self.assertEqual(metadata.module_constants(root, module, anchor, "arm64"), [per_file])
                primary.write_text("[]")
                os.utime(primary, ns=(per_file.stat().st_mtime_ns + 1, per_file.stat().st_mtime_ns + 1))
                self.assertEqual(metadata.module_constants(root, module, anchor, "arm64"), [primary])
                with self.assertRaisesRegex(ValueError, "Missing Swift intent constants"):
                    metadata.module_constants(root, module, anchor, "x86_64")

    def test_source_list_includes_nested_swift_files_and_excludes_resources(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            sources = [root / "Application/Window.swift", root / "SiriIntents.swift"]
            for path in [*sources, root / "Resources/example.swift", root / "Application/README.md"]:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            self.assertEqual(metadata.module_sources(root), sources)

    def test_incremental_workspace_change_beats_stale_whole_module_or_deleted_constants(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            objects = root / "Objects-normal/arm64"
            objects.mkdir(parents=True)
            anchor, primary, workspace, removed = [
                objects / (name + ".swiftconstvalues")
                for name in ["SiriIntents", "AkittyKit-primary", "WorkspaceIntents", "Removed"]
            ]
            for index, path in enumerate([anchor, primary, workspace, removed], start=1):
                path.write_text("[]")
                os.utime(path, times=(index, index))
            args = (root, "AkittyKit", "SiriIntents", "arm64", {"SiriIntents", "WorkspaceIntents"})
            self.assertEqual(metadata.module_constants(*args), [anchor, workspace])
            os.utime(workspace, times=(2, 2))
            self.assertEqual(metadata.module_constants(*args), [primary])


    def test_typed_status_tools_and_wait_limits_are_required(self):
        for key, kind in metadata.ENUM_PROPERTIES.items():
            data = self.fixture()
            field = next(item for item in data["entities"]["TerminalEntity"]["properties"] if item["identifier"] == key)
            field["valueType"] = {"primitive": {"wrapper": {"typeIdentifier": 0}}}
            with self.subTest(property=key), self.assertRaisesRegex(ValueError, "required " + kind):
                self.validate(data)
        for change in [lambda enums: enums.pop(), lambda enums: enums[0]["cases"].reverse(),
                       lambda enums: enums[0]["cases"].append({"identifier": "verified"}),
                       lambda enums: enums[0].update(fullyQualifiedTypeName="Other.TerminalReadiness")]:
            data = self.fixture()
            change(data["enums"])
            with self.assertRaisesRegex(ValueError, "enumerations"):
                self.validate(data)
        for index in range(1, 2 * len(metadata.WAIT_SECONDS), 2):
            data = self.fixture()
            data["actions"]["WaitForTerminalIdleIntent"]["parameters"][1]["typeSpecificMetadata"][index] = {"double": {"wrapper": 600}}
            with self.assertRaisesRegex(ValueError, "from 1 to 25"):
                self.validate(data)
        for name in metadata.AUTOMATION_ACTIONS:
            data = self.fixture()
            data["actions"][name]["supportedModes"] = metadata.FOREGROUND_IMMEDIATE
            with self.subTest(action=name), self.assertRaisesRegex(ValueError, "background"):
                self.validate(data)

    def test_one_siri_tool_or_skill_fails_every_distributed_bundle(self):
        # Apple takes every App Shortcut phrase away from Siri once an app has a single tool.
        self.validate(self.fixture())
        for name in metadata.INTENTS:
            data = self.fixture()
            data["actions"][name]["systemProtocols"] = [metadata.TOOL_PROTOCOL]
            with self.subTest(action=name), self.assertRaisesRegex(ValueError, "tool registration"):
                self.validate(data)
            tool = f"protocol conformance descriptor for AkittyKit.{name} : AppIntents.ToolIntent in AkittyKit"
            with self.subTest(linked=name), self.assertRaisesRegex(ValueError, "preview build"):
                metadata.validate_conformances(data, self.conformances(data) | {tool})
        with tempfile.TemporaryDirectory() as root:
            skills = Path(root) / "Skills.skillsc"
            metadata.validate_no_skills(Path(root))
            skills.symlink_to("missing")
            with self.assertRaisesRegex(ValueError, "preview build"):
                metadata.validate_no_skills(Path(root))

    def test_bundle_check_rejects_a_preview_app(self):
        for preview, skills, message in [(False, False, None), (True, False, "tool registration"), (False, True, "preview build")]:
            with self.subTest(tools=preview, skills=skills), tempfile.TemporaryDirectory() as root, \
                    mock.patch.object(metadata, "validate_executable"), \
                    mock.patch.object(metadata, "tool_output", return_value="platform MACOS"):
                app = Path(root) / "Akitty.app"
                data = self.fixture(preview)
                data["generator"] = {"name": "xcode-tools", "version": "27C47"}
                folder, _ = self.write_bundle(app, data)
                if skills:
                    (folder / "Skills.skillsc").write_bytes(self.compiled_skills())
                if message is None:
                    metadata.validate_bundle(app)
                else:
                    with self.assertRaisesRegex(ValueError, message):
                        metadata.validate_bundle(app)

    def test_preview_registers_exactly_the_reviewed_tools(self):
        self.validate(self.fixture(True), True)
        for name in metadata.INTENTS:
            data = self.fixture(True)
            tool = name in metadata.TOOL_INTENTS
            data["actions"][name]["systemProtocols"] = [] if tool else [metadata.TOOL_PROTOCOL]
            with self.subTest(action=name), self.assertRaisesRegex(ValueError, "tool registration"):
                self.validate(data, True)

    def test_compiled_skills_must_match_the_reviewed_sources(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "Skills.skillsc"
            with self.assertRaisesRegex(ValueError, "Missing"):
                metadata.validate_skills(path)
            path.write_bytes(self.compiled_skills())
            metadata.validate_skills(path)
            for change, message in [
                    (lambda skills: skills.pop("request-terminal-command"), "allowlist"),
                    (lambda skills: skills.update(extra={"description": "", "content": ""}), "allowlist"),
                    (lambda skills: skills["request-terminal-command"].update(content="Approve the sheet."), "differs"),
                    (lambda skills: skills["inspect-terminal-activity"].update(extra="Approve."), "differs"),
                    (lambda skills: skills["inspect-terminal-activity"].update(description="Read output."), "differs")]:
                path.write_bytes(self.compiled_skills(change))
                with self.assertRaisesRegex(ValueError, message):
                    metadata.validate_skills(path)
            path.write_bytes(b"")
            with self.assertRaises(plistlib.InvalidFileException):
                metadata.validate_skills(path)


if __name__ == "__main__":
    unittest.main()
