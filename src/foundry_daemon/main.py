"""Daemon entry point, CLI argument parsing, rotating logging, and signal handling."""

from __future__ import annotations

import argparse
import logging
import signal
import sys
import threading
from logging.handlers import RotatingFileHandler
from pathlib import Path

from foundry_local_sdk import Configuration, FoundryLocalManager

from foundry_daemon.config import DaemonConfig, load_config
from foundry_daemon.engine import SDK_LOG_LEVELS, FoundryDaemonEngine, _get_catalog


def _setup_logging(config: DaemonConfig) -> None:
    log_dir = Path(config.logging.dir)
    log_dir.mkdir(parents=True, exist_ok=True)
    log_file = log_dir / config.logging.filename

    level = getattr(logging, config.runtime.log_level, logging.INFO)
    formatter = logging.Formatter(
        fmt="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    file_handler = RotatingFileHandler(
        log_file,
        maxBytes=config.logging.max_bytes,
        backupCount=config.logging.backup_count,
        encoding="utf-8",
    )
    file_handler.setFormatter(formatter)

    stream_handler = logging.StreamHandler(sys.stdout)
    stream_handler.setFormatter(formatter)

    root_logger = logging.getLogger()
    root_logger.setLevel(level)
    root_logger.handlers.clear()
    root_logger.addHandler(file_handler)
    root_logger.addHandler(stream_handler)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="foundry_daemon",
        description="Foundry Local WinML OpenAI-compatible background daemon.",
    )
    parser.add_argument(
        "--config",
        type=Path,
        default=Path("config/config.json"),
        help="Path to config.json (default: config/config.json).",
    )
    parser.add_argument(
        "--select-models",
        action="store_true",
        help="Interactively select per-device models in a TTY and save to config.json.",
    )
    return parser.parse_args(argv)


def _detect_model_devices(model: Any) -> set[str]:
    """Return supported device types ('npu', 'gpu', 'cpu') for a catalog model."""
    devices: set[str] = set()
    variants = getattr(model, "variants", None) or [model]
    for v in variants:
        info = getattr(v, "info", None)
        runtime = getattr(info, "runtime", None) if info is not None else None
        dt = getattr(runtime, "device_type", None) if runtime is not None else None
        if dt is not None:
            dt_str = str(dt).lower()
            for dev in ("npu", "gpu", "cpu"):
                if dev in dt_str:
                    devices.add(dev)
                    continue
        vid = str(getattr(v, "id", "")).lower()
        if any(k in vid for k in ("npu", "qnn")):
            devices.add("npu")
        if any(k in vid for k in ("gpu", "cuda", "dml")):
            devices.add("gpu")
        if "cpu" in vid:
            devices.add("cpu")
    return devices


def _prompt_model_for_device(
    device: str,
    aliases: list[str],
    device_map: dict[str, set[str]],
    current: str | None,
) -> str | None:
    """Prompt the user on TTY to pick a model alias for the given device."""
    print(f"\nSelect model for [{device.upper()}] (current: {current or 'none'}, Enter to keep):")
    for idx, alias in enumerate(aliases, start=1):
        marker = " *" if alias == current else ""
        devs = [d.upper() for d in ("npu", "gpu", "cpu") if d in device_map.get(alias, set())]
        dev_tag = f"  [{', '.join(devs)}]" if devs else ""
        warn = "" if device in device_map.get(alias, set()) else f" (no {device.upper()})"
        print(f"  {idx}) {alias}{dev_tag}{warn}{marker}")
    while True:
        raw = input(f"Choice [1-{len(aliases)}] or Enter: ").strip()
        if raw == "":
            return current
        if raw.isdigit():
            choice = int(raw)
            if 1 <= choice <= len(aliases):
                return aliases[choice - 1]
        print(f"Invalid selection. Please enter a number between 1 and {len(aliases)}, or press Enter.")


def select_models_interactive(config_path: Path) -> int:
    """Discover EPs and catalog models, let the user select per-device models on TTY, and save config."""
    if not sys.stdin.isatty():
        print("Error: --select-models requires an interactive TTY.", file=sys.stderr)
        return 1

    config = load_config(config_path) if config_path.is_file() else DaemonConfig()

    sdk_config = Configuration(
        app_name=config.runtime.app_name,
        model_cache_dir=str(Path(config.runtime.model_cache_dir).resolve()),
        log_level=SDK_LOG_LEVELS[config.runtime.log_level],
    )
    FoundryLocalManager.initialize(sdk_config)
    manager = FoundryLocalManager.instance

    try:
        import threading
        import time

        stop_event = threading.Event()
        start_time = time.monotonic()

        def _show_progress() -> None:
            while not stop_event.wait(0.5):
                elapsed = time.monotonic() - start_time
                print(f"\rRegistering Execution Providers... {elapsed:.1f}s", end="", flush=True)

        print("Registering Execution Providers...", end="", flush=True)
        progress_thread = threading.Thread(target=_show_progress, daemon=True)
        progress_thread.start()
        try:
            manager.download_and_register_eps()
        finally:
            stop_event.set()
            progress_thread.join(timeout=1.0)
        elapsed = time.monotonic() - start_time
        print(f"\rRegistering Execution Providers... done ({elapsed:.1f}s)")

        print("\n=== Available Execution Providers ===")
        for ep in manager.discover_eps():
            print(f"- {getattr(ep, 'name', '')} (Registered: {getattr(ep, 'is_registered', False)})")

        catalog = _get_catalog(manager)
        models = list(catalog.list_models())
        device_map: dict[str, set[str]] = {}
        for m in models:
            alias = getattr(m, "alias", None)
            if alias:
                device_map.setdefault(str(alias), set()).update(_detect_model_devices(m))
        aliases = sorted(device_map.keys())
        if not aliases:
            print("No models found in catalog.", file=sys.stderr)
            return 1

        for device in ("npu", "gpu", "cpu"):
            current = config.model.device_aliases.get(device)  # type: ignore[arg-type]
            selected = _prompt_model_for_device(device, aliases, device_map, current)
            if selected is not None:
                config.model.device_aliases[device] = selected  # type: ignore[index]

        config_path.parent.mkdir(parents=True, exist_ok=True)
        config_path.write_text(config.model_dump_json(indent=2) + "\n", encoding="utf-8")
        print(f"\nSaved per-device model selection to {config_path}")
        return 0
    finally:
        close_fn = getattr(manager, "close", None)
        if callable(close_fn):
            close_fn()


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.select_models:
        return select_models_interactive(args.config)

    try:
        config = load_config(args.config)
    except Exception as exc:
        print(f"Failed to load configuration from {args.config}: {exc}", file=sys.stderr)
        return 1

    _setup_logging(config)
    logger = logging.getLogger(__name__)

    stop_event = threading.Event()

    def _handle_signal(signum: int, _frame: object) -> None:
        logger.info("Received signal %s; initiating graceful shutdown...", signum)
        stop_event.set()

    for sig_name in ("SIGINT", "SIGTERM", "SIGBREAK"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            signal.signal(sig, _handle_signal)

    engine = FoundryDaemonEngine(config)
    try:
        engine.start()
        while not stop_event.is_set():
            stop_event.wait(timeout=1.0)
    except KeyboardInterrupt:
        logger.info("KeyboardInterrupt received; shutting down...")
    except Exception:
        logger.exception("Fatal error in daemon.")
        return 1
    finally:
        engine.stop()

    return 0


if __name__ == "__main__":
    sys.exit(main())
