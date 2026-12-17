import copy
import importlib.util
from pathlib import Path
import tempfile
import json
import os
import unittest

spec = importlib.util.spec_from_file_location("siri_metadata", Path(__file__).with_name("build-siri-metadata.py"))
metadata = importlib.util.module_from_spec(spec)
spec.loader.exec_module(metadata)


class SiriMetadataTests(unittest.TestCase):
    def fixture(self):
        actions = {name: {
            "supportedModes": metadata.BACKGROUND if name in metadata.BACKGROUND_INTENTS else metadata.FOREGROUND_IMMEDIATE,
            "authenticationPolicy": 2, "isAuthPolExplicit": True, "isDiscoverable": True, "mangledTypeName": name,
        } for name in metadata.INTENTS}
        for name, action in actions.items():
            workspace = name in metadata.WORKSPACE_ACTIONS
            entity = {"entity": {"wrapper": {"typeName": "WorkspacePaneEntity" if workspace else "TerminalEntity"}}}
            if name in {"RequestCommandIntent", "FocusTerminalIntent", "GetTerminalStatusIntent",
                        "NewTerminalTabIntent", "SplitTerminalPaneIntent", "FocusWorkspacePaneIntent",
                        "GetWorkspacePaneStatusIntent"}:
                action["parameters"] = [{
                    "name": "pane" if workspace else "terminal",
                    "isOptional": name in {"NewTerminalTabIntent", "SplitTerminalPaneIntent"},
                    "valueType": copy.deepcopy(entity),
                }]
            if name.startswith("List") or name == "AttachWorkspaceIntent":
                action["outputType"] = {"array": {"wrapper": {"memberValueType": entity}}}
            elif name.startswith(("Get", "New", "Open", "Split")):
                action["outputType"] = entity
        entities = {name: {"defaultQueryIdentifier": "AkittyKit." + name + "Query", "mangledTypeName": name}
                    for name in metadata.ENTITIES}
        actions["RequestCommandIntent"]["parameters"].append({
            "name": "command", "isOptional": False, "valueType": {"primitive": {"wrapper": {"typeIdentifier": 0}}},
        })
        actions["OpenFolderInTerminalIntent"]["parameters"] = [{
            "name": "folder", "isOptional": False, "valueType": {"intents": {"wrapper": {"typeIdentifier": 12}}},
            "typeSpecificMetadata": ["LNValueTypeMetadataKeyFileSupportedTypes",
                                     {"array": {"elements": [{"string": {"wrapper": "public.folder"}}]}}],
        }]
        entities["TerminalEntity"]["properties"] = [
            {"identifier": key} for key in ["name", "reportedStatus", "inputOwnership", "shellReadiness"]
        ]
        entities["WorkspacePaneEntity"]["properties"] = [{"identifier": key} for key in ["name", "connection", "state"]]
        return {
            "actions": actions,
            "autoShortcutProviderMangledName": "Provider",
            "autoShortcuts": [{"actionIdentifier": name, "phraseTemplates": [{"key": "Action in ${applicationName}"}]} for name in sorted(metadata.SHORTCUTS)],
            "entities": entities,
            "queries": {name + "Query": {"entityType": name, "mangledTypeName": name + "Query"} for name in metadata.ENTITIES},
        }

    def validate(self, value):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "extract.actionsdata"
            path.write_text(json.dumps(value))
            return metadata.validate_metadata(path)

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

    def test_only_read_only_actions_may_run_in_the_background(self):
        self.assertEqual(len(metadata.SHORTCUTS), 10)
        self.assertEqual(len(metadata.INTENTS), 14)
        self.assertEqual(metadata.BACKGROUND_INTENTS, {
            "ListTerminalsIntent", "GetTerminalStatusIntent", "ListWorkspacePanesIntent", "GetWorkspacePaneStatusIntent",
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

    def test_shortcuts_metadata_alone_cannot_stand_in_for_linked_implementations(self):
        data = self.fixture()
        symbols = {"_$sProviderMn"}
        for category in ["actions", "entities", "queries"]:
            symbols.update("_$s" + item["mangledTypeName"] + "Mn" for item in data[category].values())
        metadata.validate_linked_types(data, symbols)
        for missing in ["Provider", "ListWorkspacePanesIntent", "TerminalEntity", "WorkspacePaneEntityQuery"]:
            with self.subTest(missing=missing):
                with self.assertRaisesRegex(ValueError, "Missing linked"):
                    metadata.validate_linked_types(data, symbols - {"_$s" + missing + "Mn"})

    def test_unlisted_action_fails_packaging_even_without_a_shortcut(self):
        data = self.fixture(); data["actions"]["UnlistedIntent"] = {"supportedModes": metadata.BACKGROUND}
        with self.assertRaisesRegex(ValueError, "allowlist"):
            self.validate(data)

    def test_shortcuts_require_linked_swift_protocol_conformances(self):
        data = self.fixture()
        descriptors = {"protocol conformance descriptor for Akitty.AkittyShortcuts : AppIntents.AppShortcutsProvider in Akitty"}
        for category, protocol in [("actions", "AppIntent"), ("entities", "AppEntity"),
                                   ("queries", "EntityStringQuery"), ("queries", "EnumerableEntityQuery")]:
            for name in data[category]:
                descriptors.add(f"protocol conformance descriptor for AkittyKit.{name} : AppIntents.{protocol} in AkittyKit")
        metadata.validate_conformances(data, descriptors)
        for missing in descriptors:
            with self.subTest(missing=missing):
                with self.assertRaisesRegex(ValueError, "Missing linked Swift conformance"):
                    metadata.validate_conformances(data, descriptors - {missing})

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

    def test_empty_phrase_training_fails_even_when_actions_exist(self):
        data = self.fixture()
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "root.ssu.yaml"
            path.write_text("\n".join("name: " + name + "_0\ntraining: []" for name in sorted(metadata.INTENTS)))
            with self.assertRaisesRegex(ValueError, "spoken phrases"):
                metadata.validate_training(data, path)
            path.write_text(path.read_text() + "\nAction in ${+applicationName}")
            metadata.validate_training(data, path)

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


if __name__ == "__main__":
    unittest.main()
