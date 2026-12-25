"""Helper to import kebab-case Python scripts under scripts/ for unit testing."""

from __future__ import annotations

import importlib
import importlib.util
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from types import ModuleType

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
_SCRIPTS_DIR_STR = str(SCRIPTS_DIR)
if _SCRIPTS_DIR_STR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR_STR)


def load_lib_module(module_name: str) -> ModuleType:
    """Import a shared helper module under scripts/lib/ via the canonical namespace."""
    return importlib.import_module(f"lib.{module_name}")


def load_script_module(module_name: str, filename: str) -> ModuleType:
    if module_name in sys.modules:
        return sys.modules[module_name]
    script_path = SCRIPTS_DIR / filename
    spec = importlib.util.spec_from_file_location(module_name, script_path)
    if spec is None or spec.loader is None:
        raise ImportError(f"Could not load module {module_name} from {script_path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module
