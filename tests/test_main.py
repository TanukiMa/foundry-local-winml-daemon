"""Unit tests for foundry_daemon.main."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from foundry_local_sdk.logging_helper import LogLevel

from foundry_daemon import main


@pytest.mark.parametrize(
    ("configured", "expected"),
    [
        ("DEBUG", LogLevel.DEBUG),
        ("INFO", LogLevel.INFORMATION),
        ("WARNING", LogLevel.WARNING),
        ("ERROR", LogLevel.ERROR),
        ("CRITICAL", LogLevel.FATAL),
    ],
)
def test_select_models_passes_sdk_log_level(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, configured: str, expected: LogLevel
) -> None:
    class Stop(Exception):
        pass

    captured: list[Any] = []

    def fake_initialize(sdk_config: Any) -> None:
        captured.append(sdk_config)
        raise Stop

    config_path = tmp_path / "config.json"
    config_path.write_text(json.dumps({"runtime": {"log_level": configured}}), encoding="utf-8")
    monkeypatch.setattr(main.sys.stdin, "isatty", lambda: True, raising=False)
    monkeypatch.setattr(main.FoundryLocalManager, "initialize", fake_initialize)
    with pytest.raises(Stop):
        main.select_models_interactive(config_path)
    assert captured[0].as_dictionary()["LogLevel"] == expected.value
