"""Run CLI locking and draft-recipient regressions without any live app access.

Compile unchanged CLI declarations and AX prepare logic with mocked UI. Only
the CLI's process arguments, default database path, and ledger home directory
are replaced by explicit synthetic fixtures. No UI framework is imported.
"""
from pathlib import Path
import argparse
import shlex
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--source', type=Path, default=Path(__file__).resolve().parents[2])
parser.add_argument('--build', type=Path, required=True)
parser.add_argument('--swiftc', default='swiftc')
args = parser.parse_args()
source, build = args.source.resolve(), args.build.resolve()
here = Path(__file__).resolve().parent
build.mkdir(parents=True, exist_ok=True)
cli = (source / 'Sources/WAUI/main.swift').read_text()
cli = cli[cli.index('func output<'):cli.index('\ndo { exit(try run()) }')]
cli = cli.replace('FileManager.default.homeDirectoryForCurrentUser', 'fixtureHome')
cli = cli.replace('Array(CommandLine.arguments.dropFirst())', 'fixtureArgs')
cli = cli.replace('Store.defaultPath', 'fixtureDatabase')
ax = (source / 'Sources/WAUI/AXAdapter.swift').read_text()
prepare = ax[ax.index('  func prepare('):ax.index('  func assertReady(')]
adapter = (here / 'DraftAdapter.swift').read_text() + prepare + '\n}\n'
with tempfile.TemporaryDirectory(prefix='wa-ui-regression-', dir=build) as scratch:
    scratch = Path(scratch)
    (scratch / 'CLI.swift').write_text('import Foundation\nimport CryptoKit\nimport Darwin\nimport WAUICore\n' + cli)
    (scratch / 'DraftAdapter.swift').write_text(adapter)
    command = shlex.split(args.swiftc) + [
        '-swift-version', '5', '-I', str(source / 'Sources/CSQLite'),
        '-I', str(build), '-L', str(build), '-lWAUICore', '-lsqlite3',
        str(scratch / 'CLI.swift'), str(scratch / 'DraftAdapter.swift'),
        str(here / 'main.swift'), '-o', str(scratch / 'regression-tests')]
    subprocess.run(command, check=True)
    subprocess.run([str(scratch / 'regression-tests'), str(scratch / 'fixtures')], check=True)
