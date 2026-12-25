"""Foundry Local WinML runtime engine: EP registration, device selection, model loading, and lifecycle."""

from __future__ import annotations

import json
import logging
import shutil
from pathlib import Path
from typing import Any

from foundry_local_sdk import Configuration, FoundryLocalManager
from foundry_local_sdk.logging_helper import LogLevel

from foundry_daemon.config import DaemonConfig, ParametersConfig

logger = logging.getLogger(__name__)

DEVICE_EP_PRIORITY: dict[str, tuple[str, ...]] = {
    "npu": ("openvino-npu", "qnn-npu", "npu"),
    "gpu": ("cuda", "dml", "openvino-gpu", "gpu"),
    "cpu": ("cpu",),
}

# The SDK uses its own level names, not the Python logging ones.
SDK_LOG_LEVELS: dict[str, LogLevel] = {
    "DEBUG": LogLevel.DEBUG,
    "INFO": LogLevel.INFORMATION,
    "WARNING": LogLevel.WARNING,
    "ERROR": LogLevel.ERROR,
    "CRITICAL": LogLevel.FATAL,
}


class DeviceSelectionError(RuntimeError):
    """Raised when strict_device is enabled and no matching hardware variant is found."""


def _get_catalog(manager: FoundryLocalManager) -> Any:
    """Return the model catalog from FoundryLocalManager."""
    get_cat = getattr(manager, "get_catalog", None)
    if callable(get_cat):
        return get_cat()
    return manager.catalog


def _detect_best_device(manager: FoundryLocalManager) -> str:
    """Inspect registered Execution Providers via discover_eps() and pick the best device."""
    eps = list(manager.discover_eps())
    registered_names: list[str] = []
    for ep in eps:
        name = str(getattr(ep, "name", "") or "")
        is_reg = bool(getattr(ep, "is_registered", False))
        logger.info("Discovered EP: %s (Registered: %s)", name, is_reg)
        if is_reg:
            registered_names.append(name.lower())

    ep_device_keywords: dict[str, tuple[str, ...]] = {
        "npu": ("openvino", "qnn", "npu"),
        "gpu": ("cuda", "dml", "webgpu", "tensorrt", "gpu"),
        "cpu": ("cpu",),
    }
    for device in ("npu", "gpu", "cpu"):
        keywords = ep_device_keywords[device]
        if any(kw in ep_name for ep_name in registered_names for kw in keywords):
            logger.info("Auto-detected target device from registered EPs: %s", device)
            return device

    logger.info("No hardware-specific EP detected; defaulting target device to 'cpu'.")
    return "cpu"


def _match_variant_for_device(model: Any, device: str) -> Any | None:
    """Find the best matching variant on `model` for the requested device."""
    keywords = DEVICE_EP_PRIORITY.get(device, ())
    variants = getattr(model, "variants", None) or []
    for kw in keywords:
        for variant in variants:
            ep = str(getattr(variant, "ep", "") or getattr(variant, "execution_provider", "") or "").lower()
            vid = str(getattr(variant, "id", "") or getattr(variant, "variant_id", "") or "").lower()
            if kw in ep or kw in vid:
                return variant
    return None


def _patch_genai_config(model: Any, params: ParametersConfig) -> None:
    """Apply context_length and default search parameters to genai_config.json.

    Values are always computed from the pristine backup (.bak), so lowering, raising, or
    removing an override in config.json takes effect on the next start.
    """
    if params.max_tokens is not None:
        logger.warning(
            "parameters.max_tokens is not applied: genai_config.json has no equivalent setting. "
            "Send max_tokens in each API request instead."
        )

    # Keys must be ones ONNX Runtime GenAI knows; an unknown search key makes model loading fail.
    overrides: dict[str, Any] = {
        "max_length": params.context_length,
        "temperature": params.temperature,
        "top_p": params.top_p,
        "top_k": params.top_k,
        "repetition_penalty": params.repetition_penalty,
        "random_seed": params.seed,
    }
    overrides = {key: value for key, value in overrides.items() if value is not None}

    try:
        genai_config_path = Path(model.get_path()) / "genai_config.json"
    except Exception:
        logger.warning("Model path is unavailable; skipping genai_config.json parameter overrides.", exc_info=True)
        return

    if not genai_config_path.is_file():
        logger.warning("genai_config.json not found at %s; skipping parameter overrides.", genai_config_path)
        return

    backup_path = genai_config_path.with_suffix(".json.bak")
    if not backup_path.exists():
        if not overrides:
            return
        shutil.copy2(genai_config_path, backup_path)
        logger.info("Backed up genai_config.json to %s", backup_path)

    data = json.loads(backup_path.read_text(encoding="utf-8"))
    search = data.setdefault("search", {})

    max_supported = search.get("max_length")
    requested = overrides.get("max_length")
    if requested is not None and isinstance(max_supported, int) and 0 < max_supported < requested:
        logger.warning(
            "Requested context_length (%d) exceeds model max_length (%d); clamping to %d.",
            requested,
            max_supported,
            max_supported,
        )
        overrides["max_length"] = max_supported

    search.update(overrides)

    genai_config_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    logger.info("Updated %s search parameters: %s", genai_config_path, overrides)
    logger.debug("Effective genai_config.json search section: %s", search)


class FoundryDaemonEngine:
    """Manages the FoundryLocalManager, loaded model, and OpenAI-compatible web service."""

    def __init__(self, config: DaemonConfig) -> None:
        self.config = config
        self.manager: FoundryLocalManager | None = None
        self.model: Any | None = None
        self._web_started = False

    def start(self) -> None:
        """Initialize SDK, register EPs, resolve & load model, and start web service."""
        web_url = f"http://{self.config.server.internal_host}:{self.config.server.internal_port}"
        sdk_config = Configuration(
            app_name=self.config.runtime.app_name,
            model_cache_dir=str(Path(self.config.runtime.model_cache_dir).resolve()),
            logs_dir=str(Path(self.config.logging.dir).resolve()),
            log_level=SDK_LOG_LEVELS[self.config.runtime.log_level],
            web=Configuration.WebService(urls=web_url),
        )
        logger.debug("Effective daemon configuration: %s", self.config.model_dump_json())
        logger.info("Initializing FoundryLocalManager (web=%s)...", web_url)
        FoundryLocalManager.initialize(sdk_config)
        self.manager = FoundryLocalManager.instance

        logger.info("Downloading and registering Execution Providers...")
        self.manager.download_and_register_eps()

        target_device = self.config.runtime.device
        if target_device == "auto":
            target_device = _detect_best_device(self.manager)
        else:
            # Still log discovered EPs for diagnostics
            for ep in self.manager.discover_eps():
                logger.info("Discovered EP: %s (Registered: %s)", getattr(ep, "name", ""), getattr(ep, "is_registered", False))

        catalog = _get_catalog(self.manager)
        if self.config.model.variant_id:
            logger.info("Selecting explicit model variant: %s", self.config.model.variant_id)
            self.model = catalog.get_model_variant(self.config.model.variant_id)
            if self.model is None:
                raise RuntimeError(
                    f"Model variant '{self.config.model.variant_id}' was not found in the catalog."
                )
        else:
            selected_alias = self.config.model.device_aliases.get(target_device, self.config.model.alias)  # type: ignore[arg-type]
            logger.info("Selected model alias '%s' for device '%s'.", selected_alias, target_device)
            self.model = catalog.get_model(selected_alias)
            if self.model is None:
                raise RuntimeError(
                    f"Model alias '{selected_alias}' (for device '{target_device}') was not found in the catalog."
                )

            logger.debug("Available variants: %s", [getattr(v, "id", v) for v in self.model.variants])
            variant = _match_variant_for_device(self.model, target_device)
            if variant is not None:
                logger.info("Selecting %s variant: %s", target_device.upper(), getattr(variant, "id", variant))
                self.model.select_variant(variant)
            elif self.config.runtime.strict_device:
                raise DeviceSelectionError(
                    f"No model variant matching device '{target_device}' found for alias '{selected_alias}'."
                )
            else:
                logger.warning(
                    "No variant matching device '%s' found; falling back to SDK default.",
                    target_device,
                )

        if not getattr(self.model, "is_cached", True):
            if self.config.model.auto_download:
                logger.info("Model not cached; downloading...")
                self.model.download()
            else:
                raise RuntimeError("Model is not cached and model.auto_download is false.")

        _patch_genai_config(self.model, self.config.parameters)

        logger.info("Loading model into memory...")
        self.model.load()

        logger.info("Starting OpenAI-compatible web service on %s...", web_url)
        self.manager.start_web_service()
        self._web_started = True
        logger.info("Foundry Local WinML daemon is ready.")
        logger.info(
            "Verify endpoint: curl.exe http://%s:%d/v1/models",
            self.config.server.internal_host,
            self.config.server.internal_port,
        )

    def stop(self) -> None:
        """Gracefully stop web service, unload model, and close manager in strict order."""
        logger.info("Shutting down FoundryDaemonEngine...")
        if self.manager is not None and self._web_started:
            try:
                self.manager.stop_web_service()
                logger.info("Web service stopped.")
            except Exception:
                logger.exception("Error stopping web service.")
            finally:
                self._web_started = False

        if self.model is not None:
            try:
                self.model.unload()
                logger.info("Model unloaded.")
            except Exception:
                logger.exception("Error unloading model.")
            finally:
                self.model = None

        if self.manager is not None:
            close_fn = getattr(self.manager, "close", None)
            if callable(close_fn):
                try:
                    close_fn()
                    logger.info("FoundryLocalManager closed.")
                except Exception:
                    logger.exception("Error closing FoundryLocalManager.")
            self.manager = None
