"""Unit tests for foundry_daemon.config."""

from __future__ import annotations

from pathlib import Path

import pytest
from pydantic import ValidationError

from foundry_daemon.config import DaemonConfig, load_config


def test_load_example_config() -> None:
    example_path = Path(__file__).resolve().parent.parent / "config" / "config.example.json"
    cfg = load_config(example_path)
    assert isinstance(cfg, DaemonConfig)
    assert cfg.server.internal_host == "127.0.0.1"
    assert cfg.server.internal_port == 8001
    assert cfg.server.public_port == 8000
    assert cfg.runtime.device == "auto"
    assert cfg.model.alias == "phi-4-mini"
    assert cfg.model.device_aliases["npu"] == "phi-4-mini"
    assert cfg.model.device_aliases["gpu"] == "qwen2.5-7b-instruct"


def test_invalid_device_raises_validation_error(tmp_path: Path) -> None:
    bad_cfg = tmp_path / "bad.json"
    bad_cfg.write_text('{"runtime": {"device": "tpu"}}', encoding="utf-8")
    with pytest.raises(ValidationError):
        load_config(bad_cfg)


def test_missing_config_raises_file_not_found(tmp_path: Path) -> None:
    with pytest.raises(FileNotFoundError):
        load_config(tmp_path / "nonexistent.json")
