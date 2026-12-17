"""Build scripts must select the pinned toolchain without changing user defaults."""
from pathlib import Path
import os
import subprocess
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]
PIN = tomllib.loads((ROOT / 'rust-toolchain.toml').read_text())['toolchain']['channel']


class ToolchainTests(unittest.TestCase):
    def test_pinned_macos_tools_find_their_own_llvm_and_preserve_existing_fallbacks(self):
        with tempfile.TemporaryDirectory(prefix='akitty-toolchain-') as directory:
            toolchain = Path(directory)
            (toolchain / 'bin').mkdir()
            (toolchain / 'lib').mkdir()
            (toolchain / 'lib/libLLVM.dylib').touch()
            compiler = toolchain / 'bin/rustc'
            compiler.write_text(f'#!/bin/bash\necho "rustc {PIN} (test)"\n')
            compiler.chmod(0o755)
            script = f'''
set -eu
OSTYPE=darwin
DYLD_FALLBACK_LIBRARY_PATH=/existing
rustup() {{ echo "$TEST_BIN/${{@: -1}}"; }}
cargo() {{ echo "cargo {PIN} (test)"; }}
source scripts/rust-toolchain.sh
source scripts/rust-toolchain.sh
echo "$DYLD_FALLBACK_LIBRARY_PATH"
'''
            result = subprocess.run(['/bin/bash', '-c', script], cwd=ROOT,
                                    env=dict(os.environ, TEST_BIN=str(compiler.parent)),
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), str(toolchain / 'lib') + ':/existing')

    def test_rustup_binaries_take_precedence_over_same_version_distribution_tools(self):
        with tempfile.TemporaryDirectory(prefix='akitty-toolchain-') as directory:
            root = Path(directory)
            for name in ['pinned', 'distribution']:
                folder = root / name
                folder.mkdir()
                commands = {
                    'rustc': f'echo "rustc {PIN} (test)"',
                    'rustdoc': ':',
                    'cargo': f'if [[ $1 == --version ]]; then echo "cargo {PIN} (test)"; else cargo-clippy; fi',
                    'cargo-clippy': f'echo "{name}-clippy"',
                }
                for command, body in commands.items():
                    binary = folder / command
                    binary.write_text('#!/bin/bash\n' + body + '\n')
                    binary.chmod(0o755)
            script = '''
set -eu
rustup() { echo "$PINNED_BIN/${@: -1}"; }
source scripts/rust-toolchain.sh
cargo clippy
'''
            environment = dict(os.environ, PINNED_BIN=str(root / 'pinned'),
                               PATH=str(root / 'distribution') + ':/usr/bin:/bin')
            result = subprocess.run(['/bin/bash', '-c', script], cwd=ROOT, env=environment,
                                    text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), 'pinned-clippy')

    def run_helper(self, compiler=PIN, distribution=False, wrong_cargo=False, missing_pin=False):
        with tempfile.TemporaryDirectory(prefix='akitty-toolchain-') as directory:
            binary = Path(directory) / 'rustc'
            binary.write_text(f'#!/bin/bash\necho "rustc {compiler} (test)"\n')
            binary.chmod(0o755)
            # Shell functions isolate discovery from the caller's installed tools.
            script = f'''
set -eu
unset RUSTUP_TOOLCHAIN
rustup() {{ {'return 1' if missing_pin else f"echo '{binary}'"}; }}
rustc() {{ echo 'rustc {compiler} (test)'; }}
rustdoc() {{ :; }}
cargo() {{
    if [[ ${{RUSTUP_TOOLCHAIN:-}} == {PIN} || {'true' if distribution or missing_pin else 'false'} == true ]]; then
        echo 'cargo {'1.98.0' if wrong_cargo else PIN} (test)'
    else
        echo 'cargo 1.98.0 (different default)'
    fi
}}
'''
            if distribution:
                script += '''
command() {
    if [[ ${1:-} == -v && ${2:-} == rustup ]]; then return 1; fi
    builtin command "$@"
}
'''
            script += '''
source scripts/rust-toolchain.sh
echo "selected:${AKITTY_RUST_DISTRIBUTION}:${RUSTUP_TOOLCHAIN:-none}"
'''
            return subprocess.run(['/bin/bash', '-c', script], cwd=ROOT, text=True, capture_output=True)

    def test_rustup_selects_pinned_cargo_even_when_default_differs(self):
        result = self.run_helper()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'selected:false:{PIN}', result.stdout)

    def test_exact_distribution_compiler_still_works_without_rustup(self):
        result = self.run_helper(distribution=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('selected:true:none', result.stdout)

    def test_exact_distribution_compiler_is_used_when_rustup_lacks_the_pin(self):
        result = self.run_helper(missing_pin=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('selected:true:none', result.stdout)

    def test_wrong_compiler_is_rejected(self):
        result = self.run_helper(compiler='1.98.0')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'Rust {PIN} is required', result.stderr)

    def test_wrong_cargo_is_rejected(self):
        result = self.run_helper(wrong_cargo=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f'Cargo {PIN} is required', result.stderr)


if __name__ == '__main__':
    unittest.main()
