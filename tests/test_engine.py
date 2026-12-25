"""Unit tests for foundry_daemon.engine."""

from __future__ import annotations

import json
import logging
from pathlib import Path
from typing import Any

import pytest
from foundry_local_sdk.detail.model import Model
from foundry_local_sdk.logging_helper import LogLevel

from foundry_daemon import engine
from foundry_daemon.config import DaemonConfig, ParametersConfig

ORIGINAL = {"model": {"type": "phi3"}, "search": {"max_length": 8192, "temperature": 1.0, "top_k": 50}}


class FakeModel:
    """Exposes only get_path(), like the SDK's Model."""

    def __init__(self, path: Path) -> None:
        self._path = path

    def get_path(self) -> str:
        return str(self._path)


@pytest.fixture
def model(tmp_path: Path) -> FakeModel:
    (tmp_path / "genai_config.json").write_text(json.dumps(ORIGINAL), encoding="utf-8")
    return FakeModel(tmp_path)


def _read(model: FakeModel, name: str = "genai_config.json") -> dict[str, Any]:
    return json.loads((Path(model.get_path()) / name).read_text(encoding="utf-8"))


def test_sdk_model_exposes_get_path() -> None:
    assert callable(getattr(Model, "get_path", None))


def test_patch_applies_parameters_and_keeps_backup(model: FakeModel) -> None:
    engine._patch_genai_config(
        model, ParametersConfig(context_length=4096, temperature=0.7, top_p=0.9, top_k=40, repetition_penalty=1.1)
    )
    assert _read(model)["search"] == {
        "max_length": 4096,
        "temperature": 0.7,
        "top_p": 0.9,
        "top_k": 40,
        "repetition_penalty": 1.1,
    }
    assert _read(model, "genai_config.json.bak") == ORIGINAL


def test_seed_is_written_as_random_seed(model: FakeModel) -> None:
    engine._patch_genai_config(model, ParametersConfig(seed=42))
    search = _read(model)["search"]
    assert search["random_seed"] == 42
    assert "seed" not in search


def test_max_tokens_is_not_written_and_warns(model: FakeModel, caplog: pytest.LogCaptureFixture) -> None:
    with caplog.at_level(logging.WARNING):
        engine._patch_genai_config(model, ParametersConfig(max_tokens=1024))
    assert _read(model) == ORIGINAL
    assert "max_tokens" in caplog.text


def test_context_length_can_be_raised_again_after_lowering(model: FakeModel) -> None:
    engine._patch_genai_config(model, ParametersConfig(context_length=2048))
    engine._patch_genai_config(model, ParametersConfig(context_length=6000))
    assert _read(model)["search"]["max_length"] == 6000


def test_context_length_is_clamped_to_original_maximum(model: FakeModel) -> None:
    engine._patch_genai_config(model, ParametersConfig(context_length=2048))
    engine._patch_genai_config(model, ParametersConfig(context_length=99999))
    assert _read(model)["search"]["max_length"] == 8192


def test_removing_overrides_restores_original_values(model: FakeModel) -> None:
    engine._patch_genai_config(model, ParametersConfig(context_length=2048, temperature=0.1))
    engine._patch_genai_config(model, ParametersConfig())
    assert _read(model) == ORIGINAL


def test_no_overrides_leaves_files_untouched(model: FakeModel) -> None:
    engine._patch_genai_config(model, ParametersConfig())
    assert _read(model) == ORIGINAL
    assert not (Path(model.get_path()) / "genai_config.json.bak").exists()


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
def test_start_passes_sdk_log_level(monkeypatch: pytest.MonkeyPatch, configured: str, expected: LogLevel) -> None:
    class Stop(Exception):
        pass

    captured: list[Any] = []

    def fake_initialize(sdk_config: Any) -> None:
        captured.append(sdk_config)
        raise Stop

    monkeypatch.setattr(engine.FoundryLocalManager, "initialize", fake_initialize)
    config = DaemonConfig.model_validate({"runtime": {"log_level": configured}})
    with pytest.raises(Stop):
        engine.FoundryDaemonEngine(config).start()
    assert captured[0].as_dictionary()["LogLevel"] == expected.value


def test_start_writes_sdk_logs_to_daemon_log_dir(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    class Stop(Exception):
        pass

    captured: list[Any] = []

    def fake_initialize(sdk_config: Any) -> None:
        captured.append(sdk_config)
        raise Stop

    monkeypatch.setattr(engine.FoundryLocalManager, "initialize", fake_initialize)
    monkeypatch.chdir(tmp_path)
    with pytest.raises(Stop):
        engine.FoundryDaemonEngine(DaemonConfig()).start()
    assert captured[0].as_dictionary()["LogsDir"] == str((tmp_path / "logs").resolve())


def test_patch_logs_effective_search_settings_at_debug(model: FakeModel, caplog: pytest.LogCaptureFixture) -> None:
    with caplog.at_level(logging.DEBUG):
        engine._patch_genai_config(model, ParametersConfig(context_length=4096))
    assert any(r.levelno == logging.DEBUG and "'max_length': 4096" in r.getMessage() for r in caplog.records)
