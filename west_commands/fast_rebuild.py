"""West extension: fast rebuild after a Kconfig value-only change."""

import subprocess
import sys
from pathlib import Path

from west.commands import WestCommand

SCRIPT = Path(__file__).resolve().parents[1] / "fast_kconfig_rebuild.sh"


class FastRebuild(WestCommand):
    def __init__(self):
        super().__init__(
            "fast-rebuild",
            "rebuild only what a Kconfig value change affects",
            "Patch the generated config files in place and rebuild only the "
            "objects that consume the changed symbols. Falls back to a normal "
            "'west build' when the change is not value-only.",
        )

    def do_add_parser(self, parser_adder):
        parser = parser_adder.add_parser(
            self.name, help=self.help, description=self.description
        )
        parser.add_argument(
            "build_dir",
            nargs="?",
            default="build",
            help="build directory (default: build)",
        )
        return parser

    def do_run(self, args, unknown_args):
        sys.exit(subprocess.call(["bash", str(SCRIPT), args.build_dir]))
