"""Pydantic configuration models and loader for foundry-local-winml-daemon."""

from __future__ import annotations

from pathlib import Path
from typing import Literal

from pydantic import BaseModel, Field


class ServerConfig(BaseModel):
    internal_host: str = Field(default="127.0.0.1", description="Internal bind host for the SDK web service.")
    internal_port: int = Field(default=8001, ge=1, le=65535, description="Internal port for the SDK web service.")
    public_port: int = Field(default=8000, ge=1, le=65535, description="Public port exposed via netsh portproxy.")


class RuntimeConfig(BaseModel):
    device: Literal["auto", "npu", "gpu", "cpu"] = Field(
        default="auto",
        description="Target execution hardware: auto, npu, gpu, or cpu.",
    )
    strict_device: bool = Field(
        default=False,
        description="Raise an error instead of falling back if no variant matches runtime.device.",
    )
    app_name: str = Field(default="foundry-local-winml-daemon", description="Application name passed to SDK Configuration.")
    model_cache_dir: str = Field(default="data/model_cache", description="Directory for cached models.")
    log_level: Literal["DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"] = Field(
        default="INFO",
        description="Logging level for both daemon and SDK.",
    )


class ModelConfig(BaseModel):
    alias: str = Field(default="phi-4-mini", description="Default catalog model alias.")
    device_aliases: dict[Literal["npu", "gpu", "cpu"], str] = Field(
        default_factory=dict,
        description="Optional per-device model alias mapping (e.g., {'npu': 'phi-4-mini', 'gpu': 'qwen2.5-7b-instruct'}).",
    )
    variant_id: str | None = Field(default=None, description="Optional explicit model variant ID override.")
    auto_download: bool = Field(default=True, description="Automatically download the model if not cached.")


class ParametersConfig(BaseModel):
    context_length: int | None = Field(default=None, ge=1, description="Override search.max_length in genai_config.json.")
    max_tokens: int | None = Field(default=None, ge=1, description="Default max_tokens / max_new_tokens.")
    temperature: float | None = Field(default=None, ge=0.0, description="Default sampling temperature.")
    top_p: float | None = Field(default=None, gt=0.0, le=1.0, description="Default nucleus sampling top_p.")
    top_k: int | None = Field(default=None, ge=1, description="Default top_k.")
    repetition_penalty: float | None = Field(default=None, gt=0.0, description="Default repetition_penalty.")
    seed: int | None = Field(default=None, description="Default random seed.")


class LoggingConfig(BaseModel):
    dir: str = Field(default="logs", description="Directory for rotating log files.")
    filename: str = Field(default="foundry_daemon.log", description="Log filename.")
    max_bytes: int = Field(default=10 * 1024 * 1024, ge=1024, description="Max bytes per log file before rotation.")
    backup_count: int = Field(default=5, ge=0, description="Number of rotated backup log files to keep.")


class DaemonConfig(BaseModel):
    server: ServerConfig = Field(default_factory=ServerConfig)
    runtime: RuntimeConfig = Field(default_factory=RuntimeConfig)
    model: ModelConfig = Field(default_factory=ModelConfig)
    parameters: ParametersConfig = Field(default_factory=ParametersConfig)
    logging: LoggingConfig = Field(default_factory=LoggingConfig)


def load_config(config_path: str | Path) -> DaemonConfig:
    """Load and validate a JSON configuration file into a DaemonConfig."""
    path = Path(config_path)
    if not path.is_file():
        raise FileNotFoundError(f"Configuration file not found: {path}")
    raw = path.read_text(encoding="utf-8")
    return DaemonConfig.model_validate_json(raw)
