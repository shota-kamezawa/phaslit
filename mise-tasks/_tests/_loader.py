"""Helper to import Python file tasks and shared libraries under mise-tasks/ for unit testing."""

from __future__ import annotations

import importlib
import importlib.util
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from types import ModuleType

TASKS_DIR = Path(__file__).resolve().parent.parent
_TASKS_DIR_STR = str(TASKS_DIR)
if _TASKS_DIR_STR not in sys.path:
    sys.path.insert(0, _TASKS_DIR_STR)


def load_lib_module(module_name: str) -> ModuleType:
    """Import a shared helper module under mise-tasks/_lib/ via the canonical namespace."""
    return importlib.import_module(f"_lib.{module_name}")


def load_task_module(module_name: str, rel_path: str) -> ModuleType:
    """Import a Python file task under mise-tasks/ by its relative path."""
    if module_name in sys.modules:
        return sys.modules[module_name]
    task_path = TASKS_DIR / rel_path
    spec = importlib.util.spec_from_file_location(module_name, task_path)
    if spec is None or spec.loader is None:
        raise ImportError(f"Could not load module {module_name} from {task_path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module
