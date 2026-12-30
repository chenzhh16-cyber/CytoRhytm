"""PyInstaller entry point."""
from multiprocessing import freeze_support

if __name__ == "__main__":
    # Handle frozen multiprocessing helpers before starting the JSON protocol.
    freeze_support()
    import os
    import sys

    if getattr(sys, "frozen", False):
        os.environ["NUMBA_CACHE_LOCATOR_CLASSES"] = "engine.umap_locator.EngineCacheLocator"
        if sys.argv[1:] in (["--check-umap"], ["--prepare-umap"]):
            from engine.umap_setup import main as setup
            sys.exit(setup(sys.argv[1]))
    from engine.desktop import main

    main()
